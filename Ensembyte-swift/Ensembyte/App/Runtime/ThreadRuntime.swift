/**
 * [INPUT]: Uses provider sessions, account-scoped failures on dispatch, completion and exit, EffortScale, lifecycle gates, DiskWriter, and workspace services.
 * [OUTPUT]: Binds provider sessions, saves interruption evidence, versions timeline data, holds a streaming flush for the rest of a scroll interval, flushes buffered deltas on teardown or session retirement, retains checkpoint controls, scopes account visits to one request and commits only fully merged queued work on automatic failover, dispatches project-scoped manual handoffs with attachments, forwards auto-merge verification requirements into Hydra head report turns, and scopes Mission Control actions to the displayed goal.
 * [POS]: Routes manual Send from the failed turn's account and scoped selection. Holds drafts and queued work on a workspace denial until a verified recovery or explicit handoff. Checks credentials before reuse and dispatch. Binds native effort and delegates event admission to lifecycle gates.
 * [PROTOCOL]: Update this header on change, then check AGENTS.md
 */
import AppKit
import Foundation
import SwiftUI

/// One timeline row. A class, so a streaming row redraws without re-diffing the whole thread.
@MainActor
@Observable
final class TimelineEntry: Identifiable {
    enum Kind {
        case user
        case assistant
        case reasoning
        case tool
        case plan
        case todos
        case artifact
        case notice
        case turnEnd
    }

    let id: String
    /// Fixed for the row's lifetime, so grouping never observes streaming content.
    let kind: Kind
    let turnID: UUID?
    var item: TimelineItem {
        didSet { if oldValue != item { onChange?() } }
    }
    @ObservationIgnored var onChange: (() -> Void)?

    init(_ item: TimelineItem) {
        id = item.id
        turnID = item.turnID
        kind = switch item.content {
        case .user: .user
        case .assistant: .assistant
        case .reasoning: .reasoning
        case .tool: .tool
        case .plan: .plan
        case .todos: .todos
        case .artifact: .artifact
        case .notice: .notice
        case .turnEnd: .turnEnd
        }
        self.item = item
    }
}

/// Entries compare by identity: a row observes its entry's content itself, so the same
/// object always means the same row, and a rebuilt timeline can skip the rows whose
/// entries it already shows.
extension TimelineEntry: Equatable {
    nonisolated static func == (lhs: TimelineEntry, rhs: TimelineEntry) -> Bool {
        lhs === rhs
    }
}

/// A message from earlier in the chat that the next message talks about: shown as a
/// chip in the chat box, sent ahead of the typed words as a quote.
struct ReplyQuote: Identifiable, Equatable, Sendable {
    var id = UUID()
    var text: String

    var excerpt: String {
        guard let line = text.split(separator: "\n", omittingEmptySubsequences: false).map({ $0.trimmingCharacters(in: .whitespaces) }).first(where: { !$0.isEmpty }) else { return "" }
        let collapsed = line.split(omittingEmptySubsequences: true, whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        guard collapsed.count > 72 else { return collapsed }
        return String(collapsed.prefix(72)) + "…"
    }
}

extension ReplyQuote {
    /// A sent message read back into the quotes it led with and the words after them,
    /// the reverse of `ComposerDraft.outgoingText`: each `> ` block up to a blank line
    /// that no further `>` line follows. A leading slash command stays with the words.
    /// A message with no leading quote comes back whole.
    nonisolated static func peel(_ text: String) -> (quotes: [ReplyQuote], body: String) {
        var lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        var command: String?
        if let first = lines.first, first.hasPrefix("/"), lines.count > 2, lines[1].isEmpty, lines[2].hasPrefix(">") {
            command = first
            lines.removeFirst(2)
        }
        var quotes: [ReplyQuote] = []
        var index = 0
        while index < lines.count, lines[index].hasPrefix(">") {
            var block: [String] = []
            while index < lines.count, lines[index].hasPrefix(">") {
                var line = lines[index].dropFirst()
                if line.hasPrefix(" ") { line = line.dropFirst() }
                block.append(String(line))
                index += 1
            }
            quotes.append(ReplyQuote(text: block.joined(separator: "\n")))
            // One blank line separates a block from the next; a blank line before the words stays for the trim below.
            if index + 1 < lines.count, lines[index].isEmpty, lines[index + 1].hasPrefix(">") {
                index += 1
            }
        }
        guard !quotes.isEmpty else { return ([], text) }
        var body = lines[index...].joined(separator: "\n")
        while body.hasPrefix("\n") { body.removeFirst() }
        if let command { body = body.isEmpty ? command : command + " " + body }
        return (quotes, body)
    }
}

/// The slash command or skill the message leads with, picked from the suggestions:
/// a chip in the chat box, the first word of what goes out.
struct DraftCommand: Equatable, Sendable {
    var name: String
    var detail: String
    var isBuiltIn: Bool
}

struct ComposerDraft: Equatable {
    /// A submitted/replaced draft gets a new identity; asynchronous dictation cannot
    /// append to a different message even when its text happens to be the same.
    var id = UUID()
    var text = ""
    var attachments: [Attachment] = []
    var quotes: [ReplyQuote] = []
    var command: DraftCommand? = nil

    var isEmpty: Bool {
        attachments.isEmpty && command == nil && !text.contains { !$0.isWhitespace }
    }

    /// What actually goes out: every quote as a markdown blockquote, a blank line, then
    /// the typed words.
    var outgoingText: String {
        let body: String = {
            guard !quotes.isEmpty else { return text }
            let blocks = quotes.map { quote in
                quote.text.split(separator: "\n", omittingEmptySubsequences: false).map { $0.isEmpty ? ">" : "> " + $0 }.joined(separator: "\n")
            }
            return blocks.joined(separator: "\n\n") + "\n\n" + text
        }()
        guard let command else { return body }
        let head = "/\(command.name)"
        if body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return head }
        if quotes.isEmpty { return head + " " + body }
        return head + "\n\n" + body
    }
}

/// A prompt mid-edit (a queued follow-up, or a message already sent): which one, and its
/// text and files as edited so far. A class, so the rows watching which prompt is open
/// never re-render on keystrokes.
@MainActor
@Observable
final class PromptEdit {
    let id: UUID
    var text: String
    var attachments: [Attachment]

    init(id: UUID, text: String, attachments: [Attachment]) {
        self.id = id
        self.text = text
        self.attachments = attachments
    }

    var isEmpty: Bool {
        attachments.isEmpty && !text.contains { !$0.isWhitespace }
    }
}

enum RuntimePhase: Equatable {
    case idle
    case starting
    case running
}

struct TimelineEntriesVersion: Equatable {
    let runtimeID: UUID
    let revision: UInt64
    let summaryRevision: UInt64
}

/// Owns a thread's live state: its timeline, its provider session and its pending requests.
@MainActor
@Observable
final class ThreadRuntime {
    let threadID: UUID
    private let timelineRuntimeID = UUID()
    @ObservationIgnored private var timelineRevision: UInt64 = 0
    private var summaryRevision: UInt64 = 0

    var timelineEntriesVersion: TimelineEntriesVersion {
        .init(runtimeID: timelineRuntimeID, revision: timelineRevision, summaryRevision: summaryRevision)
    }

    private(set) var entries: [TimelineEntry] = [] {
        didSet {
            timelineRevision &+= 1
            let previous = Set(oldValue.map(\.id))
            let current = Set(entries.map(\.id))
            for entry in oldValue where !current.contains(entry.id) { markTurnDirty(entry.turnID) }
            for entry in entries where !previous.contains(entry.id) || entry.onChange == nil {
                entry.onChange = { [weak self, weak entry] in
                    guard let self, let entry else { return }
                    self.markTurnDirty(entry.turnID)
                    if entry.kind == .turnEnd {
                        self.summaryRevision &+= 1
                    }
                }
                markTurnDirty(entry.turnID)
            }
            if hasEntries == entries.isEmpty { hasEntries = !entries.isEmpty }
        }
    }
    /// Whether the timeline holds anything yet. Written only when it flips, so the chat
    /// column can place its box for a new thread without observing every entry landing.
    private(set) var hasEntries = false
    private(set) var turns: [TurnRecord] = [] {
        // A turn leaving the thread (reverted) takes any edit of its message, and its
        // cached diff, with it.
        didSet {
            let previous = Dictionary(oldValue.map { ($0.id, $0) }, uniquingKeysWith: { _, new in new })
            for turn in turns where previous[turn.id] != turn { markTurnDirty(turn.id) }
            if let edit = messageEdit, !turns.contains(where: { $0.id == edit.id }) { messageEdit = nil }
            if turns.count < oldValue.count {
                let kept = Set(turns.map(\.id))
                for turn in oldValue where !kept.contains(turn.id) { turnDiffs.removeValue(for: turn.id) }
            }
        }
    }
    private(set) var usage: ContextUsage?
    /// Forwarded context from another thread, kept with the thread's history rather than
    /// as a message: the source's prompt goes out ahead of the first ordinary message
    /// (see `startTurn`), and never becomes part of the user's own message or draft.
    private(set) var continuation: ThreadContinuation?
    private(set) var continuationCheckpoint: ContinuationCheckpoint?
    private(set) var handoffVisitedAccountIDs: [UUID] = []
    private var persistedHandoffDraft: ContinuationHandoffIntent?
    @ObservationIgnored private var stagedHandoffDraft: ComposerDraft?
    private(set) var handoffRequiresManualSend = false
    @ObservationIgnored private var turnSelectionBaseline: (turnID: UUID, generation: UInt64)?
    private(set) var isContinuingStoppedThread = false
    @ObservationIgnored private var dispatchingHandoff: ContinuationHandoffIntent?
    @ObservationIgnored private var writingContinuation = false
    @ObservationIgnored private var continuationWriteUnconfirmed = false
    private(set) var phase: RuntimePhase = .idle
    private(set) var isReverting = false
    private var requests = RuntimeRequests()
    var approvals: [ApprovalRequest] { requests.approvals }
    var questions: [QuestionRequest] { requests.questions }
    private(set) var backgroundTasks: [String] = []
    private(set) var turnStartedAt: Date?
    /// Bumped whenever the thread's files may differ from what the last diff saw. The diff
    /// cache and the change stats are keyed by it, so the entries of an old revision are
    /// unreachable and go with it rather than lingering until 64 newer ones push them out.
    private(set) var diffRevision = 0 {
        didSet {
            revisionDiffs = RecentCache(limit: 4)
            changeStatsRevision = nil
        }
    }
    /// Queued steering prompts. Enqueued while a turn runs, each one is sent as a
    /// direct user chat message once the running turn finishes, in order.
    /// True from init until a history that was not prefetched has been decoded and installed.
    private(set) var isLoadingHistory = false
        private(set) var followUps: [FollowUpPrompt] = [] {
        // A follow-up leaving the queue (sent, deleted) takes any edit of it with it.
        didSet {
            if let edit = followUpEdit, !followUps.contains(where: { $0.id == edit.id }) { followUpEdit = nil }
        }
    }
    private(set) var hydraMerges: [HydraMergeRecord] = []
    /// The queued follow-up being edited, with the edit so far. Lives on the thread rather
    /// than in the editor, so leaving the thread mid-edit and coming back finds the editor
    /// open where it was left.
    var followUpEdit: PromptEdit?
    /// Whether the queue tab's rows are folded away under its title. Lives on the thread
    /// like `followUpEdit` does: the tab leaves the screen whenever the queue empties, and
    /// a fold the reader set must not spring back open on the next queued prompt.
    var followUpsCollapsed = false

    /// Counts the turns that start on their own — a queued follow-up, a head's report, the
    /// budget note — rather than on a message the reader just sent. The timeline compares it
    /// with the value it last saw, so an unattended turn never drags a reader who scrolled up
    /// down to the end. Never observed: the timeline reads it directly.
    @ObservationIgnored private(set) var autoStartedTurnToken = 0
    /// The sent message being edited (by its turn), the same way.
    var messageEdit: PromptEdit?

    var draft = ComposerDraft() {
        didSet {
            let isEmpty = draft.isEmpty
            if isEmpty != draftIsEmpty { draftIsEmpty = isEmpty }
            if let stagedHandoffDraft, draft != stagedHandoffDraft { holdEditedHandoff() }
        }
    }
    /// `draft.isEmpty`, flipped only when it changes: the menu bar's commands read this
    /// rather than the draft, so a keystroke never re-evaluates the command tree.
    private(set) var draftIsEmpty = true
    /// Recording/transcribing locks every send route, including menu shortcuts.
    var isDictating = false
    var isTerminalVisible = false {
        // Opened, the terminal takes the keyboard (see `TerminalHost`); a thread switched to
        // with its terminal already open leaves the keyboard where it is.
        didSet { if isTerminalVisible, !oldValue { terminalWantsFocus = true } }
    }
    @ObservationIgnored var terminalWantsFocus = false
    /// True while the terminal's divider is held: the pane's height follows the pointer, and the chat's panels follow it with no spring until it is let go.
    var isTerminalResizing = false
    var isDiffVisible = false
    /// Which corner of the chat pane the helper panel this thread spawned sits in.
    var subagentPanelDock: PanelDockCorner = .bottomTrailing
    /// The same for the Hydra panel.
    var hydraPanelDock: PanelDockCorner = .bottomTrailing
    /// Whether this thread's floating Artifacts panel is open: the panel takes over
    /// the files the agent edits. Session-only.
    var isArtifactPanelVisible = false
    /// The corner the Artifacts panel docks to.
    var artifactPanelDock: PanelDockCorner = .topTrailing
    /// The thread's to-do list: the items, when the last rewrite landed, and whether the
    /// turn settled them. Rewritten in place as the agent works; `revision` climbs with
    /// every rewrite so a row animation keyed to it settles on the flip itself, not a
    /// whole-list churn.
    var todos: TodoList = .init()
    /// Whether the browser section is open for this thread. Session-only: switching to
    /// another thread or project does not carry it over, so each thread starts with it off.
    var isBrowserSectionVisible = false
    /// Whether the IDE section is open for this thread. Session-only, like the browser
    /// section: switching threads or projects does not carry it over.
    var isIDESectionVisible = false
    /// The head whose timeline the Hydra panel shows.
    var hydraSelectedHeadID: UUID?
    /// The head popped out of the Hydra panel into a second panel of its own, if any, and
    /// the corner that panel sits in.
    var hydraPoppedHeadID: UUID?
    var hydraPoppedPanelDock: PanelDockCorner = .bottomLeading
    /// Heads whose automatic panel the user closed, so they stay in the team panel while
    /// the others fill the room.
    var hydraAutoPopHeld: Set<UUID> = []
    /// Whether the team Hydra panel is in full screen mode.
    var isHydraPanelFullScreen = false
    /// Whether the popped-out Hydra panel is in full screen mode.
    var isHydraPoppedFullScreen = false
    /// The order the user gave the panels inside their corners by dragging; a panel not
    /// listed comes after the listed ones, in the built-in order: helper, team, popped
    /// head, usage, heads popped out automatically.
    var panelStackOrder: [FloatingPanelID] = []
    /// Heads whose automatic panel the user dragged: they keep that corner and count
    /// against its room.
    var hydraAutoPanelDocks: [UUID: PanelDockCorner] = [:]
    /// The Hydra panel was dismissed; the next head to start brings it back.
    var isHydraPanelHidden = false
    /// Heads by the tool row that stands for them in this timeline, so the row can show
    /// who was sent out.
    private(set) var hydraToolHeads: [String: UUID] = [:]
    /// Reports from Ensembyte-run heads waiting for the lead to be idle.
    @ObservationIgnored private var hydraPendingReports: [HydraReport] = []
    /// The reports' turn is on its way (see `flushHydraReports`): a head finishing in the
    /// meantime joins it rather than starting a turn of its own.
    @ObservationIgnored private var hydraFlushScheduled = false
    /// The landing under way in this lead's checkout (see `AppModel.landHydraHead`); the
    /// next head's waits behind it, so two never write the same files at once.
    @ObservationIgnored var hydraLanding: Task<Void, Never>?
    /// Delegations still in flight: the heads of each batch report together.
    @ObservationIgnored private var hydraBatches: [UUID: HydraBatch] = [:]
    /// Delegated tasks past the pair's limit, sent out as heads finish.
    @ObservationIgnored private var hydraWaiting: [(delegation: HydraDelegation, batchID: UUID, queuedAt: Date)] = []
    @ObservationIgnored private var hydraGraphs: [HydraGraphBatch] = []
    @ObservationIgnored private var hydraGraphRetry: Task<Void, Never>?
    @ObservationIgnored private var hydraGraphDispatch: Task<Void, Never>?
    @ObservationIgnored private var hydraGraphDispatchRequested = false
    @ObservationIgnored private var hydraGraphDispatchOwnership = HydraGraphDispatchOwnership()
    @ObservationIgnored private var hydraGraphFollowUpPolicy = HydraGraphFollowUpPolicy()
    @ObservationIgnored private var hydraGraphAdmission: UUID?
    @ObservationIgnored private var hydraGraphStopRequested = false
    private let hydraGoalJournal: HydraRuntimeGoalJournal
    @ObservationIgnored private(set) var hydraPublicationLaunchGate: HydraPublicationLaunchGate?
    /// How many delegated tasks wait for a head to finish before they go out, for the
    /// heads popover to say so: a team held to the cap is not a team that lost its tail.
    private(set) var hydraWaitingCount = 0
    /// The per-request budgets behind a lead's delegation blocks: rounds of heads gone
    /// out, refusals given a turn of their own, and a dropped block's notice waiting to
    /// ride on the lead's next turn. A message of the user's own starts the count over;
    /// a turn carrying head reports or a refusal notice continues the same request.
    @ObservationIgnored private var hydraBudget = HydraDelegationBudget()
    @ObservationIgnored private var legacyDelegationStream: (turnID: UUID, entryID: String, batchID: UUID, sent: Int)?
    @ObservationIgnored private var delegationParser: HydraDelegationStreamParser?
    /// A Ensembyte-run head's time for one turn (see `HydraBudget`): past it, the head is
    /// stopped and its next turn is its report.
    @ObservationIgnored private var headBudget: Task<Void, Never>?
    @ObservationIgnored private var headBudgetSpent = false
    @ObservationIgnored private var headReportsNext = false
    @ObservationIgnored var hydraGraphHeadLifecycle = HydraGraphHeadLifecycle()
    var hydraGraphStopReason: HydraGoalCheckpoint.StopReason? { hydraGraphHeadLifecycle.stopReason }
    /// The team's finished work is on its way to the remote (see `AppModel.autoMergeHydraWork`).
    var isHydraMerging = false
    /// This chat's finished work is waiting for another chat's merge to finish, and goes
    /// right after it (see `AppModel.autoMergeHydraWork`).
    var isHydraMergeQueued = false
    /// A quiet retry of a merge that failed in a way that clears by itself is scheduled.
    var hasHydraMergeRetryPending = false
    /// What the merge is doing right now, in words, for the timeline: gathering the
    /// team's files, writing the commit, pushing, opening the merge request, merging.
    var hydraMergeStage: String?
    /// The stage under way, for the pill's track of dots (see `HydraMergeStage`); nil
    /// while no merge runs.
    var hydraMergeStep: HydraMergeStage?
    /// When the merge under way began, so the timeline can show how long it has been at it.
    var hydraMergeStartedAt: Date?
    /// The id the merge's outcome note will land under, chosen when the merge starts. The
    /// timeline draws its merging pill as the block with this id, so the note takes the
    /// pill's place under the same identity and the pill morphs into the merged report
    /// rather than being replaced (see `DisplayBlock.merging`).
    var hydraMergeNoteID: String?
    /// A head's progress while it runs (its last tool, its tool count, its spend), kept
    /// here rather than on the thread record: the provider reports it many
    /// times a second, and a write to a thread re-renders everything that lists threads.
    /// Only the panel row that shows this head follows these; they land on the record
    /// once the head finishes (see `AppModel.finishHydraHead`).
    var hydraActivity: String?
    /// Which clock last stopped this head — the app's watchdog (stall) or its own turn
    /// budget — written by that clock when it stops the head, so the finished record and
    /// the row show the actual stop cause rather than the other clock's stale "Thinking
    /// for N min…" label. Cleared when the head is sent on for another turn, and once
    /// `AppModel.finishHydraHead` has landed it on the head's record.
    @ObservationIgnored var hydraLastStopReason: String?
    var hydraToolCalls = 0
    var hydraTokens = 0
    /// When the head last did anything (a tool, a word of its reply or its reasoning),
    /// and how many file edits its tools have made: what the watchdog reads to tell a
    /// head that is thinking from one that has stalled (see `AppModel.startHydraWatchdog`).
    /// Not observed: it moves with every flush of every head, and the one view that
    /// reads it (the lead's working pill) is redrawn by the watchdog's label instead.
    @ObservationIgnored var hydraLastEventAt: Date?
    var hydraEditCount = 0
    /// How long the head has been quiet, in seconds; zero before it has done anything.
    var hydraIdleSeconds: TimeInterval { hydraLastEventAt.map { Date.now.timeIntervalSince($0) } ?? 0 }

    private struct HydraBatch {
        var pending: Set<UUID>
        var reports: [HydraReport] = []
    }
    private struct HydraGraphBatch {
        let id: UUID
        let queuedAt: Date
        let tasks: [HydraDelegation]
        let byID: [String: HydraDelegation]
        var graph: HydraRuntimeGraph

        init(goal: HydraGoalCheckpoint) throws {
            id = goal.id
            queuedAt = goal.createdAt
            tasks = goal.tasks.map(\.delegation)
            byID = Dictionary(uniqueKeysWithValues: goal.tasks.map { ($0.id, $0.delegation) })
            graph = HydraRuntimeGraph(scheduler: try goal.makeScheduler())
        }
    }

    var diffSelection: UUID?
    /// The view the changes popover should open on: a tool row's label, a turn's Review
    /// button, or nil for the changes tab. Held weakly so a row that leaves the screen
    /// never keeps a view alive.
    @ObservationIgnored var diffAnchor: WeakView?
    /// The side of `diffAnchor` the popover hangs from. Anchors are plain, unflipped
    /// views, so `.minY` is below (a tool row, as its chevron promises) and `.maxY` is
    /// above (a Review button, at the foot of its turn).
    @ObservationIgnored var diffAnchorEdge: NSRectEdge = .maxY
    /// Bumped by `showDiff(on:edge:turn:focusEdits:)`, so the popover moves to the new
    /// anchor even when it is already open somewhere else.
    private(set) var diffOpenRequest = 0
    /// The edits a tapped tool row asked to see, patches included. The popover leaves
    /// their cards expanded and scrolls to the first of them, and falls back to a patch
    /// when the turn's diff has nothing for it; empty for the tab and the Review button,
    /// which open the whole selection.
    private(set) var diffFocusEdits: [FileEdit] = []
    /// Bumped whenever `diffFocusEdits` changes, so the popover reloads its file list
    /// even when a second row names the same file with a different patch.
    private(set) var diffFocusRevision = 0

    /// Opens the changes popover on `anchor` (a tool row or a Review button), hanging
    /// from its `edge`, showing `turn`'s changes, or the whole thread's for nil.
    /// `focusEdits` are the tapped row's own edits, so the file it reports is what the
    /// popover opens on even when the turn's diff cannot show it yet.
    func showDiff(on anchor: NSView, edge: NSRectEdge = .maxY, turn: UUID?, focusEdits: [FileEdit] = []) {
        diffAnchor = WeakView(anchor)
        diffAnchorEdge = edge
        if diffSelection != turn { diffSelection = turn }
        setDiffFocus(focusEdits)
        if !isDiffVisible { isDiffVisible = true }
        diffOpenRequest += 1
    }

    /// Drops the edits a tapped tool row focused, so the openers that show a whole
    /// selection (the changes tab, ⌘D) never open on some earlier row's file.
    func clearDiffFocus() {
        setDiffFocus([])
    }

    private func setDiffFocus(_ edits: [FileEdit]) {
        let focus = edits.filter { !$0.path.isEmpty }
        guard focus != diffFocusEdits else { return }
        diffFocusEdits = focus
        diffFocusRevision += 1
    }

    func showThreadDiff() {
        clearDiffFocus()
        diffAnchor = nil
        if diffSelection != nil { diffSelection = nil }
        if !isDiffVisible { isDiffVisible = true }
    }

    /// The changes tab, the toolbar button, ⌘D and the palette: they show the whole
    /// selection, so any file a tapped tool row focused is dropped first and the
    /// popover opens at the top of the list rather than on some earlier row's file.
    func toggleDiff() {
        clearDiffFocus()
        if !isDiffVisible { diffAnchor = nil }
        isDiffVisible.toggle()
    }

    @ObservationIgnored private weak var app: AppModel?
    private var session: (any ProviderSession)? {
        get { sessionCoordinator.session }
        set { sessionCoordinator.session = newValue }
    }
    private var crashInterruptedTurnIDs: Set<UUID> = []
    private(set) var isRecoveringProviderTurn = false
    private(set) var isResumingPausedTurn = false
    private(set) var providerRecoveryMessage: String?
    @ObservationIgnored private var providerHistoryOperation: Task<Void, Never>?
    /// A session being started ahead of the first message (`warmSession`).
    @ObservationIgnored private var warmup: Task<Void, Never>?
    /// Set while a voice call runs in this chat: the turns the call hands to Codex open
    /// without the background-task notice, and the transcript lands in the timeline.
    @ObservationIgnored var isVoiceOrchestrator = false
    /// The session's ID while no message has gone through it. The provider has nothing
    /// to resume under such an ID: a session warmed while the first message was typed and
    /// replaced before it went (a setting changed the launch) was resumed as "no
    /// conversation found", and the chat was told its agent had lost a conversation that
    /// never was. So the ID reaches the thread with the first message, and a session
    /// replaced before then is followed by one that starts fresh.
    @ObservationIgnored private var unsentSessionID: String?
    @ObservationIgnored private var lastFlushAt = ContinuousClock.now - .seconds(1)
    @ObservationIgnored private var sessionSignature: SessionSignature?
    @ObservationIgnored private var sessionIdentity: String?
    @ObservationIgnored private var requiredSessionID: String?
    /// Whether the anti-slop policy has already gone out as a fallback prefix on this
    /// session. The providers that cannot keep it in a system prompt get it once, with
    /// the first turn that carries text; a restarted, retried or explicitly compacted
    /// session takes it again (see `releaseSession`, `compact`).
    @ObservationIgnored private var antiSlopFallbackSent = false
    /// Whether the forwarded continuation has already gone out as a prefix on this
    /// session. Delivered once, with the first ordinary message that goes through the
    /// session; a restarted, retried or explicitly compacted session takes it again
    /// (see `releaseSession`, `compact`).
    @ObservationIgnored private var continuationDelivery = RuntimeContinuationDelivery()
    /// Which session the runtime is listening to. Every session made carries the count it
    /// was made under, and its events are dropped once the count has moved on: a CLI that
    /// closes long after it was let go used to end the turn that replaced it, take down
    /// the live session with it and leave its process running with nothing holding it.
    @ObservationIgnored private let sessionCoordinator = RuntimeSessionCoordinator()
    private var sessionEpoch: Int { sessionCoordinator.epoch }
    /// Whether `ensureSession` is waiting on a session's `start()`. A session that exits
    /// then is reported by that throwing, and `ensureSession` starts over where it can,
    /// so its exit event neither lets the session go nor fails the turn.
    private var isStartingSession: Bool { sessionCoordinator.isStarting }
    /// Claude started a turn of its own (a background task it launched finished) while the
    /// previous turn was still being finalized: its events wait here and are replayed into
    /// a turn of their own once `finishTurn` is done with the old one.
    @ObservationIgnored private var opensTurnAfterFinish = false
    @ObservationIgnored private var deferredBackgroundTurnEvents: [ProviderEvent] = []
    /// The turn being finalized, claimed before the first suspension: a completion and an
    /// exit can both arrive for one turn, and the second must not finalize it again.
    @ObservationIgnored private var terminalGate = RuntimeTerminalGate()
    private var finishingTurnID: UUID? { terminalGate.turnID }
    @ObservationIgnored private var entryIndex: [String: TimelineEntry] = [:]
    @ObservationIgnored private var streamBuffer = RuntimeStreamBuffer()
    @ObservationIgnored private var flushTask: Task<Void, Never>?
    @ObservationIgnored private var reasoningStartTimes: [String: Date] = [:]
    /// Bumped by anything that changes what `saveNow` writes, so the periodic save
    /// during a quiet stretch finds nothing new and does no work.
    @ObservationIgnored private var saveRevision = 0
    @ObservationIgnored private let saveWriterID = UUID()
    @ObservationIgnored private var baseSaveRevision: ThreadSaveRevision?
    @ObservationIgnored private var lastSavedRevision = 0
    @ObservationIgnored private var turnRevisions: [UUID: UInt64] = [:]
    @ObservationIgnored private var savedTurnRevisions: [UUID: UInt64] = [:]
    @ObservationIgnored private var nextTurnRevision: UInt64 = 0
    @ObservationIgnored private var itemPositions: [String: Double] = [:]
    @ObservationIgnored private var installingHistory = false

    private func markTurnDirty(_ id: UUID?) {
        guard !installingHistory else { return }
        saveRevision += 1
        guard let id else { return }
        nextTurnRevision &+= 1
        turnRevisions[id] = nextTurnRevision
    }

    @ObservationIgnored private var saveRetryTask: Task<Void, Never>?
    @ObservationIgnored private var saveFailures = 0
    @ObservationIgnored private var saveNoticeID: String?
    @ObservationIgnored private var saveTask: Task<Void, Never>?
    @ObservationIgnored private var historyLoad: Task<Void, Never>?
    private var historyWriteBlocked = false
    @ObservationIgnored private var persistenceEnabled = true
    @ObservationIgnored private var currentTurnID: UUID? {
        didSet {
            // টার্ন চলাকালে বাছা অ্যাকাউন্টটি ব্যর্থতার পরে পরের Send-এ কাজে লাগে।
            if let currentTurnID, currentTurnID != oldValue {
                turnSelectionBaseline = (currentTurnID, app?.providers.accountSelectionGeneration ?? 0)
            }
        }
    }
    /// The turn being closed (see `finishTurn`): its id is taken out of `currentTurnID`
    /// first, and its diffs are then waited for. An event landing in that wait (a late
    /// tool result, a notice, a Hydra note) still belongs to the turn; filed under no turn
    /// it split the turn's rows into two blocks with one id, and the second, the running
    /// tail, stopped drawing.
    @ObservationIgnored private var closingTurnID: UUID?
    /// The pair whose heads-provider fallback was already noted in this timeline.
    @ObservationIgnored private var hydraFallbackNoted: UUID?
    /// The turn a new row is filed under.
    private var turnIDForNewRows: UUID? { currentTurnID ?? closingTurnID }
    /// The provider's latest diff and resume anchor for the running turn. Codex re-sends its
    /// whole turn diff on every file change and Claude names an anchor per message; both land
    /// on the turn record once, as the turn finishes, since every write to `turns` re-runs
    /// the whole timeline body.
    @ObservationIgnored private var currentProviderDiff: String?
    @ObservationIgnored private var currentProviderAnchor: String?
    @ObservationIgnored private var interruptWatchdog: Task<Void, Never>?
    /// The CLI version a message was last sent again at after the CLI said it was too old
    /// for the model, per provider: one resend per version, so a CLI that is still too old
    /// after its update says so rather than trying again forever.
    @ObservationIgnored private var cliResendVersions: [ProviderKind: String] = [:]
    /// The tree each running command tool is diffed from, by tool id, and
    /// the diffs being settled as they finish (see `watchCommand`).
    @ObservationIgnored private var commandTrees: [String: Task<String?, Never>] = [:]
    @ObservationIgnored private var commandStarts: [String: Date] = [:]
    @ObservationIgnored private var commandSettles: [String: Task<Void, Never>] = [:]
    /// Commands that `cd` into another checkout first (an agent's own worktree under
    /// ~/.ensembyte-code/worktrees, a sibling repository): what each is diffed from, by tool
    /// id (see `watchForeignCommand`).
    @ObservationIgnored private var foreignCommandBases: [String: Task<ForeignBase?, Never>] = [:]
    /// The last tree captured in each such checkout this turn, by repository root, and
    /// every root this thread's commands have worked in, so a new turn snapshots them
    /// before its first command can write there.
    @ObservationIgnored private var foreignTrees: [String: Task<String?, Never>] = [:]
    @ObservationIgnored private var foreignRoots: Set<String> = []
    /// Snapshots run one after another: each is several git processes over the whole
    /// checkout, and a turn can have many commands in flight at once.
    @ObservationIgnored private var treeCaptures: Task<String?, Never>?
    /// The tree a command left behind, with the count below as it stood when it was taken.
    /// While that count has not moved, nothing can have changed the working tree since, so
    /// the next command takes it as its own "before" and snapshots nothing.
    @ObservationIgnored private var settledTree: (tree: String, epoch: Int)?
    /// The last tree any command of this turn finished capturing, whatever ran since: a
    /// command starting later than that is diffed from it when no settled tree stands,
    /// rather than from a snapshot started alongside it that the command could outrun.
    @ObservationIgnored private var latestTree: String?
    /// Bumped by anything that could write a file: a command starting, a tool that edits.
    @ObservationIgnored private var treeEpoch = 0
    /// The turn `todos` and its remembered row were last written for, so a rewrite
    /// carrying an older turn's list is dropped instead of clobbering the running one.
    @ObservationIgnored private var todosTurnID: UUID?
    /// Tracks the turn for which a plan-approval request already chimed mid-turn, so turn
    /// completion does not chime `.approval` a second time for the same proposed plan.
    @ObservationIgnored private var planApprovalAnnouncedTurnID: UUID?
    /// The row a turn's todo list lives on, so each update finds it without scanning the
    /// timeline.
    @ObservationIgnored private var todosEntryID: String?
    /// The row a turn's newest artifact lives on, so each update rewrites that one card
    /// rather than stacking a new row.
    @ObservationIgnored private var artifactEntryID: String?
    /// Paths this turn has touched so far, kept current as the turn's edits land, so a head
    /// that asks what the turn has already changed is answered from the turn rather than by
    /// walking the timeline. Reset with the turn (see `startTurn`, `install`, `revert`) and
    /// left holding the turn's finished set once it ends (`finishTurn`).
    @ObservationIgnored private(set) var hydraCurrentTurnTouchedPaths: Set<String> = []

    private struct SessionSignature: Equatable {
        var provider: ProviderKind
        var directory: String
        var launchRuntimeMode: RuntimeMode?
        var launchEffort: String?
        var launchFast: Bool?
        /// Antigravity pins model, effort, mode and plan state at launch
        /// (`--model`, `--effort`, `--mode`), so any of them restarts it.
        var launchModel: String?
        var launchInteraction: InteractionMode?
        /// Claude, Codex, Copilot and the API providers define the lead's Hydra policy at
        /// launch, so the team restarts the session when Hydra is switched or its pair
        /// changes.
        var hydra: HydraLaunch?
        /// The anti-slop policy travels with the session, so flipping the setting
        /// restarts it and the policy in force is the one the session was made with.
        var antiSlopEnabled: Bool
        var accountID: UUID?
        var credentialRevision: UUID?
    }

    init(threadID: UUID, app: AppModel) {
        self.threadID = threadID
        self.app = app
        hydraGoalJournal = HydraRuntimeGoalJournal(leadThreadID: threadID, store: app.hydraGoalStore)
        isLoadingHistory = true
        let prefetched = DocumentPrefetch.shared.take(threadID)
        if let prefetched { install(prefetched, prepared: true) }
        historyLoad = Task.detached(priority: .userInitiated) { [threadID] in
            // Writes are atomic and a read waits for queued ones, so a file that still will
            // not read after a few tries is damaged. Waiting on it for good left the chat
            // blank and a send hanging; it is set aside instead, never saved over.
            var decoded = prefetched
            if decoded == nil {
                // The read is queued behind in-flight writes, so a file that still will not
                // read after a few tries is damaged. Waiting on it for good left the chat
                // blank and a send hanging; it is set aside instead, never saved over.
                decoded = (await Storage.readRecentDocument(threadID))?.document
            }
            var tries = 0
            while decoded == nil && tries < 3 && FileManager.default.fileExists(atPath: Storage.threadURL(threadID).path) && !Task.isCancelled {
                tries += 1
                try? await Task.sleep(for: .seconds(2))
                decoded = (await Storage.readRecentDocument(threadID))?.document
            }
            guard !Task.isCancelled else { return }
            let hadStoredHistory = FileManager.default.fileExists(atPath: Storage.threadURL(threadID).path)
                || FileManager.default.fileExists(atPath: Storage.turnsURL(threadID).path)
            var keptAt: URL?
            if decoded == nil, hadStoredHistory { keptAt = await Storage.setAside(threadID) }
            let custodyFailed = decoded == nil && hadStoredHistory && keptAt == nil
            let recent = decoded ?? ThreadDocument(threadID: threadID)
            if prefetched == nil { await self.install(recent, prepared: true) }
            let loaded = Set(recent.turns.map(\.id))
            let remaining = (recent.turnIndex ?? []).filter { !loaded.contains($0.id) }
            if !remaining.isEmpty {
                for attempt in 0..<3 where !Task.isCancelled {
                    if let older = (await Storage.readTurns(threadID, references: remaining))?.document {
                        let recovered = Set(older.turns.map(\.id))
                        if remaining.allSatisfy({ recovered.contains($0.id) }) {
                            await self.finishLoad(older)
                            return
                        }
                        if attempt == 2 {
                            let backup = await Storage.setAside(threadID)
                            await self.finishLoad(older, unreadable: backup, partly: true, custodyFailed: backup == nil)
                            return
                        }
                    }
                    if attempt < 2 { try? await Task.sleep(for: .seconds(2)) }
                }
                guard !Task.isCancelled else { return }
                // The newer turns carry on; the next save prunes the turns its head no longer
                // lists, so the whole thread is copied aside first.
                keptAt = await Storage.setAside(threadID)
                await self.completeHistoryLoad(unreadable: keptAt, partly: true, custodyFailed: keptAt == nil)
            } else {
                await self.completeHistoryLoad(unreadable: keptAt, partly: false, custodyFailed: custodyFailed)
            }
        }
    }

    private func install(_ document: ThreadDocument, prepared: Bool = false) {
        installingHistory = true
        if let revision = document.saveRevision { baseSaveRevision = revision }
        itemPositions.merge(document.itemPositions ?? [:]) { _, new in new }
        for reference in document.turnIndex ?? [] {
            savedTurnRevisions[reference.id] = reference.revision
            turnRevisions[reference.id] = turnRevisions[reference.id] ?? reference.revision
            nextTurnRevision = max(nextTurnRevision, reference.revision)
        }
        var recovered = false
        let wasDirty = saveRevision != lastSavedRevision
        turns = document.turns + turns
        if thread?.hydra?.kind == .ensembyte {
            hydraTokens = turns.flatMap { $0.tokenSpends ?? [] }.reduce(0) { $0 + $1.totalTokens }
        }
        usage = usage ?? document.usage
        continuation = document.continuation ?? continuation
        continuationCheckpoint = document.continuationCheckpoint ?? continuationCheckpoint
        if let visited = document.handoffVisitedAccountIDs {
            handoffVisitedAccountIDs = visited
        }
        if let handoff = document.handoffDraft, handoff.destinationThreadID == threadID,
           thread?.providerAccountID == handoff.destinationAccountID, thread?.provider == handoff.destinationProvider {
            stageHandoffDraft(handoff, requiresManualSend: document.handoffRequiresManualSend == true)
            if !handoff.visitedAccountIDs.isEmpty {
                handoffVisitedAccountIDs = handoff.visitedAccountIDs
            }
        }
        followUps = document.followUps.filter { !$0.isEmpty } + followUps
        hydraMerges = document.hydraMerges + hydraMerges
        // Thinking with no text is nothing to show or keep: Claude Code redacts its
        // reasoning and streams only empty deltas, which older builds stored as blank
        // entries. They are dropped here and never created below. Threads stored before
        // the app flattened model prose on the way in are cleaned as they are read, so
        // no reply from any earlier build can put an em dash back on screen.
        let items = prepared ? document.items : document.items.filter { !$0.isEmptyReasoning }.map(\.cleanedOfEmDashes)
        recovered = items != document.items || document.followUps.contains(where: \.isEmpty)
        let loaded = items.map { TimelineEntry($0) }
        for entry in loaded {
            entryIndex[entry.id] = entry
            switch entry.item.content {
            case .assistant(let message): recovered = recovered || message.isStreaming
            case .reasoning(let block): recovered = recovered || block.isStreaming
            case .plan(let plan): recovered = recovered || plan.state == .drafting
            default: break
            }
            endStreaming(entry)
            if case .tool(var call) = entry.item.content, call.status == .running {
                recovered = true
                call.finish(.failed)
                entry.item.content = .tool(call)
            }
        }
        entries = loaded + entries
        // The panel reads `todos` (maintained live by `upsertTodos`), but a
        // restored thread's list came back as entries, not events: seed it from the
        // freshest non-empty list so the panel matches the timeline's todo rows. A row
        // stored by an earlier build is a bare array, not a `TodoList`; the entry keeps
        // that shape, and the seed wraps it.
        for entry in entries.reversed() {
            guard case .todos(let list) = entry.item.content, !list.items.isEmpty else { continue }
            todos = list
            break
        }
        // A card left in its sent state by a quit mid-hold goes now: its heads went out long ago.
        for entry in loaded {
            guard case .assistant(var message) = entry.item.content, HydraPrompts.hasSentDelegationBlock(in: message.text) else { continue }
            recovered = true
            message.text = HydraPrompts.withoutDelegationBlock(message.text)
            if message.text.isEmpty { message.text = "Sent out heads." }
            entry.item.content = .assistant(message)
        }
        let interrupted = Set(document.turns.filter { $0.status == .running }.map(\.id))
        for index in turns.indices where interrupted.contains(turns[index].id) {
            recovered = true
            crashInterruptedTurnIDs.insert(turns[index].id)
            let id = turns[index].id
            turns[index].status = .interrupted
            if turns[index].providerInterruption != nil || thread?.providerInterruptions?[id] == nil {
                turns[index].providerInterruption = turns[index].providerInterruption ?? ProviderInterruption()
                turns[index].providerInterruption?.isCrashRecovery = true
            }
        }
        if !interrupted.isEmpty {
            let latest = turns.last?.id
            app?.updateThread(threadID) {
                for id in interrupted { $0.providerInterruptions?[id]?.isCrashRecovery = true }
                if let latest, interrupted.contains(latest) { $0.lastStatus = .interrupted }
            }
        }
        // A turn the app quit under has no end marker, so it showed every step inline
        // for good; one is written for it here from the turn record, and the block
        // folds like any finished turn.
        var marked = Set<UUID>()
        for entry in entries where entry.kind == .turnEnd {
            if let turnID = entry.turnID {
                marked.insert(turnID)
            }
        }
        for turn in document.turns.reversed() {
            guard let index = turns.firstIndex(where: { $0.id == turn.id }),
                  !marked.contains(turn.id),
                  let lastIndex = entries.lastIndex(where: { $0.turnID == turn.id })
            else { continue }
            recovered = true
            let endedAt = turns[index].completedAt ?? entries[lastIndex].item.date
            if turns[index].completedAt == nil {
                turns[index].completedAt = endedAt
            }
            let summary = TurnSummary(turnID: turn.id, status: turns[index].status, duration: max(0, endedAt.timeIntervalSince(turns[index].startedAt)), filesChanged: turns[index].touchedPaths?.count ?? 0, additions: 0, deletions: 0, changes: nil)
            let entry = TimelineEntry(TimelineItem(turnID: turn.id, date: endedAt, content: .turnEnd(summary)))
            if let previous = itemPositions[entries[lastIndex].id] {
                let next = itemPositions.values.filter { $0 > previous }.min()
                itemPositions[entry.id] = next.map { previous + ($0 - previous) / 2 } ?? (previous + 1)
            }
            entries.insert(entry, at: lastIndex + 1)
            entryIndex[entry.id] = entry
        }
        installingHistory = false
        if recovered {
            for turn in document.turns { markTurnDirty(turn.id) }
            saveRevision += 1
        }
        if !recovered && !wasDirty { lastSavedRevision = saveRevision }
        if document.turnIndex == nil { saveRevision += 1 }
        if currentTurnID == nil {
            hydraCurrentTurnTouchedPaths = []
        } else {
            // A turn's events can arrive while its history is loading.
            for entry in entries where entry.turnID == currentTurnID {
                if case .tool(let call) = entry.item.content { recordCurrentTurnEdits(call.edits) }
            }
        }
    }

    private func finishLoad(
        _ document: ThreadDocument, unreadable backup: URL? = nil, partly: Bool = false, custodyFailed: Bool = false
    ) {
        guard isLoadingHistory else { return }
        install(document, prepared: true)
        // Head-only rows can sit between finished turns; restore their exact positions
        // after the older rows have gone through the same prepend/recovery path.
        entries.sort { (itemPositions[$0.id] ?? .greatestFiniteMagnitude) < (itemPositions[$1.id] ?? .greatestFiniteMagnitude) }
        completeHistoryLoad(unreadable: backup, partly: partly, custodyFailed: custodyFailed)
    }

    private func completeHistoryLoad(unreadable keptAt: URL? = nil, partly: Bool = false, custodyFailed: Bool = false) {
        isLoadingHistory = false
        historyLoad = nil
        historyWriteBlocked = custodyFailed
        if custodyFailed {
            append(TimelineItem(turnID: nil, content: .notice(Notice(
                level: .warning,
                message: "Ensembyte could not make a recovery copy. This chat stays read-only to protect its saved history."
            ))))
            return
        }
        if let keptAt {
            let what = partly ? "Older parts of this chat couldn't be read" : "This chat's history couldn't be read"
            append(TimelineItem(turnID: nil, content: .notice(Notice(level: .warning, message: "\(what). Ensembyte kept the files in \(keptAt.path)."))))
            saveRevision += 1
        }
        if saveRevision != lastSavedRevision { scheduleSave() }
        // Transcript and library writes commit separately. Hold a restored queue if
        // either document indicates an interruption.
        if case .claimed = continuationCheckpoint?.state { return }
        guard turns.last?.status != .interrupted,
              continuationCheckpoint?.approvedHandoff?.continuesInSourceThread != true else { return }
        flushFollowUpsIfIdle()
    }

    /// Anything that continues the history (a new turn) waits for it first.
    func ensureLoaded() async {
        if let historyLoad { await historyLoad.value }
    }

    /// Installs context only while the destination has no conversation of its own.
    func installContinuation(_ value: ThreadContinuation) async -> Bool {
        await ensureLoaded()
        return installForkContinuation(value)
    }

    /// Synchronously installs context when the thread has no conversation of its own yet.
    @discardableResult
    func installForkContinuation(_ value: ThreadContinuation) -> Bool {
        guard let thread, turns.isEmpty, entries.isEmpty, thread.providerSessionID == nil else { return false }
        if isLoadingHistory {
            historyLoad?.cancel()
            historyLoad = nil
            isLoadingHistory = false
        }
        // Selecting the new row can warm a session before the snapshot is installed.
        releaseSession(stop: true)
        continuation = value
        saveRevision += 1
        saveNow()
        return true
    }

    var isRunning: Bool { phase != .idle }

    var thread: ChatThread? { app?.thread(threadID) }

    /// Whether any head of this lead is still at work. A turn with heads at work is never
    /// interrupted on the user's behalf by a new message: only the Stop button and
    /// Escape stop it, and those are the user stopping the lead on purpose.
    var hasWorkingHeads: Bool {
        hydraWaitingCount > 0 || (app?.runningHydraHeads(of: threadID) ?? 0) > 0
    }

    /// Whether any helper of this lead — a head or a plain helper — is at work: the same
    /// question the folded-helpers line asks about the same helpers, so a lead's own row,
    /// its badge and the line under it never disagree.
    var hasWorkingHelpers: Bool {
        guard let app else { return false }
        for helper in app.children(of: threadID) {
            if let runtime = app.existingRuntime(for: helper.id), runtime.isRunning || runtime.isHydraMerging {
                return true
            }
        }
        return false
    }

    /// Escape on a running turn: the turn is stopped and taken back. The conversation
    /// rewinds to before it, the provider's context too (`revert`, the way editing a message
    /// rewinds it: Claude resumes at the kept turn's last message, Codex rolls the turn
    /// back), so the aborted exchange costs nothing next turn, and its message goes back
    /// in the composer to be changed and sent again. Files stay as the turn left them. With
    /// something already typed in the box, heads out on the turn (their reports belong
    /// to it), or a rewind the provider refuses, the turn is only stopped and stays in
    /// the thread.
    func takeBackRunningTurn() {
        guard draft.isEmpty, !hasWorkingHeads, let turnID = currentTurnID, let turn = turns.first(where: { $0.id == turnID }),
              let itemID = turn.userItemID, let entry = entryIndex[itemID],
              case .user(let message) = entry.item.content, !message.isFromHydra else {
            interrupt()
            return
        }
        interrupt()
        Task {
            // The interrupt lands asynchronously, and a rewind needs the turn finished; the
            // watchdog ends a session that ignores it within eight seconds. Words typed
            // into the box while the stop landed are the reader's, not the message's to
            // overwrite: the stopped turn then stays in the thread.
            for _ in 0..<200 where phase != .idle { try? await Task.sleep(for: .milliseconds(50)) }
            guard phase == .idle, draft.isEmpty, turns.contains(where: { $0.id == turnID }) else { return }
            do {
                try await revert(to: turnID, restoreFiles: false)
            } catch {
                appendNotice(.error, "The stopped message was kept: \(error.localizedDescription)")
                return
            }
            draft.text = message.text
            draft.attachments = message.attachments
        }
    }

    var sentPrompts: [String] {
        entries.compactMap { entry in
            if case .user(let message) = entry.item.content, !message.isFromHydra, !message.isHydraBrief, message.isPausedResume != true { return message.text }
            return nil
        }
    }

    var autoSwitchSourcePrompt: String? {
        if let turnID = turns.last?.id,
           let turnEntry = entries.last(where: { entry in
               guard entry.turnID == turnID, case .user(let message) = entry.item.content else { return false }
               return !message.isFromHydra && !message.isHydraBrief && message.isPausedResume != true
           }),
           case .user(let message) = turnEntry.item.content {
            let trimmed = message.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { return trimmed }
        }
        for entry in entries.reversed() {
            guard case .user(let message) = entry.item.content,
                  !message.isFromHydra, !message.isHydraBrief, message.isPausedResume != true else { continue }
            let trimmed = message.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { return trimmed }
        }
        return nil
    }

    var autoSwitchEarlierPrompt: String? {
        for entry in entries {
            guard case .user(let message) = entry.item.content,
                  !message.isFromHydra, !message.isHydraBrief, message.isPausedResume != true else { continue }
            let trimmed = message.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { return trimmed }
        }
        return nil
    }

    var autoSwitchAssistantSummary: String? {
        for entry in entries.reversed() {
            guard case .assistant(let message) = entry.item.content else { continue }
            let trimmed = message.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { return trimmed }
        }
        return nil
    }

    var autoSwitchFollowUpsText: String? {
        let texts = followUps.compactMap { prompt -> String? in
            let trimmed = prompt.text.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        guard !texts.isEmpty else { return nil }
        return texts.joined(separator: " | ")
    }

    var hasSentPrompts: Bool {
        entries.contains { entry in
            if case .user(let message) = entry.item.content { return !message.isFromHydra }
            return false
        }
    }

    var pendingPlanApproval: ApprovalRequest? {
        approvals.first { $0.kind == .plan }
    }

    // MARK: - Sending

    func send() {
        guard !isDictating else { return }
        guard !isRecoveringProviderTurn, !isReverting, !isContinuingStoppedThread, !draft.isEmpty, phase == .idle else { return }
        let previousDraft = draft
        if isLoadingHistory, let thread, thread.provider.supportsAccounts, thread.providerAccountID != nil {
            // শেষ ব্যর্থতার বার্তা ডিস্কে থাকলে সেটি পড়েই অ্যাকাউন্ট বাছি।
            Task { [weak self] in
                guard let self else { return }
                await ensureLoaded()
                guard !isLoadingHistory, !historyWriteBlocked, persistenceEnabled, draft == previousDraft else { return }
                send()
            }
            return
        }
        let attachments = draft.attachments
        let outgoing = draft.outgoingText.trimmingCharacters(in: .whitespacesAndNewlines)
        if handleLocalCommand(outgoing) {
            draft = ComposerDraft()
            return
        }
        switch limitSendRoute {
        case .hold(let reason):
            app?.showToast(reason)
            return
        case .handoff(let accountID):
            isContinuingStoppedThread = true
            Task { [weak self] in
                guard let self else { return }
                defer { self.isContinuingStoppedThread = false }
                let handedOff = await self.app?.autoContinue.continueStoppedThread(
                    self.threadID, on: accountID, submitting: previousDraft
                )
                if handedOff == nil {
                    self.app?.showToast("Could not switch this chat to the selected account. Check account status or start a new chat.")
                }
            }
            return
        case .direct:
            break
        }
        draft = ComposerDraft()
        // With every message going to a head, the lead stays idle for the reports.
        if dispatchSentHead(text: outgoing, attachments: attachments) { return }
        let completedTurn = !hasHandoffDraft && turns.last?.status == .completed ? turns.last?.id : nil
        let submittedHandoff = persistedHandoffDraft.flatMap { $0.autoStart ? $0 : nil }
        Task {
            await startTurn(text: outgoing, attachments: attachments, explicitGraphFollowUp: true,
                            manualHandoff: submittedHandoff, newRequestAfter: completedTurn)
        }
    }

    var hasWarmSession: Bool {
        session?.isRunning == true && turns.isEmpty && thread?.providerSessionID == nil
    }

    private struct LimitNotices {
        var hasLimitNotice = false
        var workspaceDepleted = false
        var latestActionableEntryID: String?
        var latestItemDate: Date?
    }

    private var lastTurnLimitNoticeMatch: LimitNotices {
        guard phase == .idle, let lastTurn = turns.last, lastTurn.status == .failed else { return LimitNotices() }
        return limitNotices(for: lastTurn)
    }

    private func limitNotices(for lastTurn: TurnRecord) -> LimitNotices {
        var latestDate: Date?
        var latestActionableID: String?
        var hasCheckpointNotice = false
        var workspaceDepleted = false
        var foundLimitNotice = (continuationCheckpoint?.state == .waiting)
        var seenLastTurn = false
        for entry in entries.reversed() {
            if entry.turnID == lastTurn.id {
                seenLastTurn = true
                if latestDate == nil { latestDate = entry.item.date }
                if case .notice(let notice) = entry.item.content {
                    if notice.level != .info, UsageLimitSignal.workspaceDepleted(notice.message) {
                        workspaceDepleted = true
                        foundLimitNotice = true
                    }
                    if notice.limit?.checkpointID != nil {
                        hasCheckpointNotice = true
                        foundLimitNotice = true
                    } else if (notice.level == .error || notice.level == .warning),
                              UsageLimitSignal.matches(notice.message) {
                        foundLimitNotice = true
                        if latestActionableID == nil {
                            latestActionableID = entry.id
                        }
                    }
                }
            } else if seenLastTurn, entry.turnID != nil {
                break
            } else if entry.turnID != nil, entry.item.date < lastTurn.startedAt {
                break
            }
        }
        return LimitNotices(hasLimitNotice: foundLimitNotice, workspaceDepleted: workspaceDepleted,
                            latestActionableEntryID: hasCheckpointNotice ? nil : latestActionableID, latestItemDate: latestDate)
    }

    var lastTurnHitLimit: Bool {
        lastTurnLimitNoticeMatch.hasLimitNotice
    }

    var lastTurnHitWorkspaceLimit: Bool {
        lastTurnLimitNoticeMatch.workspaceDepleted
    }

    var hasPendingProposedPlanInLastTurn: Bool {
        guard let lastTurn = turns.last else { return false }
        if planApprovalAnnouncedTurnID == lastTurn.id { return false }
        if approvals.contains(where: { $0.kind == .plan }) { return true }
        var seenLastTurn = false
        for entry in entries.reversed() {
            if entry.turnID == lastTurn.id {
                seenLastTurn = true
                if case .plan(let plan) = entry.item.content, plan.state == .proposed {
                    return true
                }
            } else if seenLastTurn, entry.turnID != nil {
                break
            } else if entry.turnID != nil, entry.item.date < lastTurn.startedAt {
                break
            }
        }
        return false
    }

    func isLatestLimitNoticeEntry(_ entryID: String) -> Bool {
        lastTurnLimitNoticeMatch.latestActionableEntryID == entryID
    }

    var lastLimitFailureDate: Date? {
        guard lastTurnHitLimit else { return nil }
        if let completed = turns.last?.completedAt { return completed }
        return lastTurnLimitNoticeMatch.latestItemDate ?? turns.last?.startedAt
    }

    func manualSwitchTargetAfterLimit() -> UUID? {
        guard case .handoff(let id) = limitSendRoute else { return nil }
        return id
    }

    private enum LimitSendRoute {
        case direct, handoff(UUID), hold(String)
    }

    private var limitSendRoute: LimitSendRoute {
        guard let app, let thread, !thread.isHydraHead, !thread.isArchived, !hasHandoffDraft,
              thread.provider.supportsAccounts, let source = thread.providerAccountID, lastTurnHitLimit else { return .direct }
        let workspaceDenied = thread.provider == .codex && lastTurnHitWorkspaceLimit
        guard let selected = scopedSelection(in: app, thread: thread), selected != source else {
            if workspaceDenied && !canRetryWorkspace(app.providers.accountState(source)) {
                return .hold("This workspace is out of credits. Choose another account or refresh usage after a refill.")
            }
            return .direct
        }
        // ভুল বা অচল গন্তব্য মানে পুরোনো অ্যাকাউন্টে আবার পাঠানোর অনুমতি নেই।
        let state = app.providers.accountState(selected)
        // Workspace refusals recheck usage and workspace after a forced refresh.
        guard !isContinuingStoppedThread, continuationCheckpoint?.approvedHandoff == nil,
              !app.autoContinue.hasActiveHydraTeam(threadID), !app.autoContinue.isHandoffInFlight(for: threadID),
              let active = app.providers.accounts.activeAccount(for: thread.provider), active.id == selected,
            !app.providers.sharesIdentity(active, with: source), !state.needsSignIn, !state.isWaitingForSignIn,
            (workspaceDenied || (!state.isExhausted && !state.checkFailed &&
                !app.autoContinue.isAccountLimited(selected) &&
                !app.autoContinue.sharesDepletedWorkspace(selected, with: threadID))),
              !handoffVisitedAccountIDs.contains(selected), handoffVisitedAccountIDs.count < AutoSwitchPolicy.maxHopCount else {
            return .hold("The selected account cannot continue this chat. Check usage or choose a different account.")
        }
        return .handoff(selected)
    }

    private func scopedSelection(in app: AppModel, thread: ChatThread) -> UUID? {
        guard let selection = app.providers.lastManualSelection[thread.provider], let turn = turns.last else { return nil }
        if let baseline = turnSelectionBaseline, baseline.turnID == turn.id {
            guard selection.generation > baseline.generation else { return nil }
        } else {
            guard let changed = app.providers.accountSelectionChangedAt[thread.provider], changed >= turn.startedAt else { return nil }
        }
        if let id = selection.scopedThreadID, id != threadID { return nil }
        if let id = selection.scopedProjectID, id != thread.projectID { return nil }
        if selection.scopedThreadID == nil, selection.scopedProjectID == nil, app.selectedThreadID != threadID { return nil }
        return selection.accountID
    }

    private func canRetryWorkspace(_ state: ProviderAccountState) -> Bool {
        guard case .signedIn = state.auth, !state.checkFailed, !state.needsSignIn, !state.isExhausted,
              state.limits?.ordinaryUsageAllowed == true, state.limits?.workspaceCreditsDepleted != true,
              let observed = state.usageObservedAt, let failed = lastLimitFailureDate, observed >= failed else { return false }
        return Date.now.timeIntervalSince(observed) <= AutoSwitchPolicy.maxUsageAge
    }

    var hasHandoffDraft: Bool { persistedHandoffDraft != nil }

    func discardHandoffDraft() async {
        let previous = draft
        let handoff = persistedHandoffDraft
        let clearsComposer = handoff?.continuesInSourceThread != true
            || previous.text == handoff?.draftText && previous.attachments.isEmpty
        guard await clearPersistedHandoffDraft() else {
            app?.showToast("The recovered draft could not be discarded.")
            return
        }
        if draft == previous, clearsComposer { draft = ComposerDraft() }
    }

    private func clearPersistedHandoffDraft() async -> Bool {
        guard let intent = persistedHandoffDraft else { return true }
        guard await DiskWriter.shared.clearHandoffDraft(intent) else { return false }
        if persistedHandoffDraft == intent {
            persistedHandoffDraft = nil
            stagedHandoffDraft = nil
            handoffRequiresManualSend = false
            if intent.continuesInSourceThread, continuationCheckpoint?.approvedHandoff == intent {
                continuationCheckpoint = nil
            }
        }
        return true
    }

    func sendHydraBrief(_ text: String, attachments: [Attachment]) {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !attachments.isEmpty,
              phase == .idle else {
            finishUnstartedGraphHead(hydraBrief: true, reason: "The head could not accept its brief.")
            return
        }
        draft = ComposerDraft()
        // The head's clock starts with its brief, so one that never answers counts as quiet.
        hydraLastEventAt = .now
        Task { await ensureLoaded(); await startTurn(text: text, attachments: attachments, hydraBrief: true) }
    }

    @discardableResult
    private func finishUnstartedGraphHead(hydraBrief: Bool, hydraTimeoutReport: Bool = false, reason: String) -> Bool {
        guard let head = thread?.hydra, head.graphTaskID != nil, head.status == .running,
              hydraBrief || hydraTimeoutReport && hydraGraphHeadLifecycle.isReportingInterruptedWork else { return false }
        let status = hydraGraphHeadLifecycle.workOutcome(reportStatus: .failed)
        app?.finishHydraHead(threadID, status: status, summary: reason)
        return true
    }

    // MARK: - Follow-up queue

    /// Whether the chat box can queue a message: while a turn runs, and while heads are
    /// out with the lead waiting on them. Return sends to the idle lead at once; the
    /// queue is for what should wait until the heads have reported.
    var canQueue: Bool {
        isRunning || hasWorkingHeads
    }

    /// Instantly queues the composer's draft as a follow-up while a turn runs or heads are
    /// at work. The prompt, pics and other attachments included, is sent as a direct user
    /// chat message once the running turn (or the heads' report) finishes. Stacks up:
    /// every queued prompt runs in order. With nothing to queue behind, the draft simply
    /// goes out: the queue chord is never a dead key.
    func queueDraftAsFollowUp() {
        guard !isDictating else { return }
        guard !isReverting, !draft.isEmpty else { return }
        guard canQueue else {
            send()
            return
        }
        enqueueFollowUp(text: draft.outgoingText, attachments: draft.attachments)
        draft = ComposerDraft()
    }

    /// সরাসরি পাঠানোর অনুরোধ আটকে গেলে একই আইডি আর ফাইলসহ কিউতে ফেরাই।
    @ObservationIgnored private var pendingSend: FollowUpPrompt?
    /// A queued follow-up's turn is on its way to an idle lead (see
    /// `flushFollowUpsIfIdle`): a second prompt queued in the meantime waits its
    /// turn rather than starting one of its own, so two never double-send.
    @ObservationIgnored private var followUpFlushScheduled = false

    /// While the lead's turn runs, Return queues the draft as a follow-up instead of
    /// stopping the turn: the lead keeps working and the prompt waits for it. With heads
    /// at work the native ones run inside the lead's session, so nothing is interrupted
    /// either way; the prompt queues and runs in order. Stopping a turn is the Stop
    /// button / Esc's job, not Return's. With every message going to a head (the opt-in
    /// setting), Return instead sends the draft straight to a head.
    func queueDraftWhileRunning() {
        guard !isDictating else { return }
        guard !isReverting, !draft.isEmpty, phase != .idle else { return }
        if dispatchSentHead(text: draft.outgoingText, attachments: draft.attachments) {
            draft = ComposerDraft()
            return
        }
        enqueueFollowUp(text: draft.outgoingText, attachments: draft.attachments)
        draft = ComposerDraft()
    }

    /// Pairs the dragged follow-up onto another so they go out as one message: both
    /// carry the target's bundle (or a fresh one), and the dragged prompt moves to sit
    /// right after the bundle's last prompt.
    func bundleFollowUp(_ id: UUID, onto target: UUID) {
        guard id != target,
              let targetIndex = followUps.firstIndex(where: { $0.id == target }),
              followUps.firstIndex(where: { $0.id == id }) != nil else { return }
        let bundle = followUps[targetIndex].bundleID ?? UUID()
        followUps[targetIndex].bundleID = bundle
        var dragged = followUps.remove(at: followUps.firstIndex(where: { $0.id == id })!)
        dragged.bundleID = bundle
        // The target still carries the bundle, so this always finds at least it.
        let insertAt = (followUps.lastIndex(where: { $0.bundleID == bundle }) ?? (followUps.count - 1)) + 1
        followUps.insert(dragged, at: min(insertAt, followUps.count))
        saveRevision += 1
        scheduleSave()
    }

    /// Takes a prompt out of its bundle on purpose (the link tapped, or the row dragged
    /// out): it goes as its own message again, and a bundle left with one prompt dissolves.
    func unbundleFollowUp(_ id: UUID) {
        guard let index = followUps.firstIndex(where: { $0.id == id }), followUps[index].bundleID != nil else { return }
        followUps[index].bundleID = nil
        tidyBundles()
        saveRevision += 1
        scheduleSave()
    }

    /// Drops a prompt from its bundle when neither neighbour shares it, and dissolves
    /// a bundle left with a single prompt.
    private func unbundleIfSeparated(_ id: UUID) {
        guard let index = followUps.firstIndex(where: { $0.id == id }),
              let bundle = followUps[index].bundleID else { return }
        let prevShares = index > 0 && followUps[index - 1].bundleID == bundle
        let nextShares = index + 1 < followUps.count && followUps[index + 1].bundleID == bundle
        guard !prevShares && !nextShares else { return }
        followUps[index].bundleID = nil
        let remaining = followUps.filter { $0.bundleID == bundle }
        if remaining.count == 1, let lone = followUps.firstIndex(where: { $0.id == remaining[0].id }) {
            followUps[lone].bundleID = nil
        }
    }

    /// Clears any bundle held by only one prompt.
    private func tidyBundles() {
        var counts: [UUID: Int] = [:]
        for prompt in followUps {
            if let bundle = prompt.bundleID { counts[bundle, default: 0] += 1 }
        }
        for index in followUps.indices {
            if let bundle = followUps[index].bundleID, counts[bundle] == 1 {
                followUps[index].bundleID = nil
            }
        }
    }

    /// The merged prompt for the bundle starting at `index`, without removing it.
    private func mergedBundle(startingAt index: Int) -> FollowUpPrompt {
        let first = followUps[index]
        guard let bundle = first.bundleID else { return first }
        var end = index
        while end + 1 < followUps.count, followUps[end + 1].bundleID == bundle { end += 1 }
        let members = Array(followUps[index...end])
        var merged = first
        merged.text = Self.bundleText(members)
        merged.attachments = members.flatMap { $0.attachments }
        merged.bundleID = nil
        return merged
    }

    /// The text of a bundle going out as one message. With no attachment among the
    /// members, their texts one after the other; otherwise each message is numbered and
    /// names its own pictures (by their order among the images sent, which is the order
    /// the merged attachments keep) and files (by path) under it, so the model never has
    /// to guess which picture or file came with which of the messages.
    static func bundleText(_ members: [FollowUpPrompt]) -> String {
        let texts = members.map { $0.text.trimmingCharacters(in: .whitespacesAndNewlines) }
        guard members.count > 1, members.contains(where: { !$0.attachments.isEmpty }) else {
            return texts.filter { !$0.isEmpty }.joined(separator: "\n\n")
        }
        var imageNumber = 0
        var sections: [String] = []
        for (offset, member) in members.enumerated() {
            let number = offset + 1
            var lines = ["Message \(number):"]
            if !texts[offset].isEmpty { lines.append(texts[offset]) }
            let named = member.attachments.map { attachment -> String in
                guard attachment.isImage else { return "file \(attachment.path)" }
                imageNumber += 1
                return "image \(imageNumber) (\(attachment.name))"
            }
            if !named.isEmpty {
                lines.append("Attached to message \(number): " + named.joined(separator: ", ") + ".")
            }
            sections.append(lines.joined(separator: "\n"))
        }
        let header = "\(members.count) messages sent together. The pictures and files a message came with are named under it, the pictures numbered in the order they are attached."
        return ([header] + sections).joined(separator: "\n\n")
    }

    /// Removes the prompt at `index` and every following adjacent prompt with the same
    /// non-nil bundle, returning them as one merged prompt.
    private func takeBundle(startingAt index: Int) -> FollowUpPrompt {
        let merged = mergedBundle(startingAt: index)
        let bundle = followUps[index].bundleID
        if let bundle {
            var end = index
            while end + 1 < followUps.count, followUps[end + 1].bundleID == bundle { end += 1 }
            followUps.removeSubrange(index...end)
        } else {
            followUps.remove(at: index)
        }
        return merged
    }

    /// Sends a queued follow-up right away instead of waiting its turn: the running turn
    /// stops and the prompt goes out as soon as the stop lands, exactly as Return does with
    /// the draft; idle, it simply sends. The rest of the queue waits for the new turn.
    /// Heads live on through a stop, in threads of their own, so the turn stops for the
    /// prompt as it would with none out: "now" means now.
    func sendFollowUpNow(_ id: UUID) {
        guard !isReverting else { return }
        guard let index = followUps.firstIndex(where: { $0.id == id }) else { return }
        guard !hasHandoffDraft else {
            app?.showToast("Review or discard the recovered draft before sending a queued message.")
            return
        }
        guard case .direct = limitSendRoute else {
            app?.showToast("Continue the chat on an available account before sending queued work.")
            return
        }
        var start = index
        if let bundle = followUps[index].bundleID {
            while start > 0, followUps[start - 1].bundleID == bundle { start -= 1 }
        }
        let prompt = takeBundle(startingAt: start)
        saveRevision += 1
        scheduleSave()
        guard !prompt.isEmpty else { return }
        if phase == .idle {
            if handleLocalCommand(prompt.text.trimmingCharacters(in: .whitespacesAndNewlines)) { return }
            Task { await startTurn(text: prompt.text, attachments: prompt.attachments, explicitGraphFollowUp: true) }
        } else if pendingSend == nil {
            pendingSend = prompt
            interrupt()
        } else {
            // Return already has a message going out the moment the turn stops; this one
            // goes right behind it.
            followUps.insert(prompt, at: 0)
            saveRevision += 1
            scheduleSave()
        }
    }

    func enqueueFollowUp(text: String, attachments: [Attachment]) {
        let prompt = FollowUpPrompt(
            text: text.trimmingCharacters(in: .whitespacesAndNewlines),
            attachments: attachments
        )
        guard !prompt.isEmpty else { return }
        // With Hydra on, a task queued behind a running turn goes to a head right away,
        // with a note on what the lead is doing, instead of waiting its turn.
        if phase != .idle, dispatchQueuedHead(prompt) { return }
        followUps.append(prompt)
        saveRevision += 1
        scheduleSave()
        // An idle lead takes the next queued message at once, even with heads still
        // out: the queue only ever waits behind a running turn, never behind an
        // idle lead. Without this a prompt queued while the lead is idle (steered
        // behind heads at work) sits until the next turn ends, which may be never.
        flushFollowUpsIfIdle()
    }

    /// Hands a queued prompt to a Ensembyte-run head, when the app and the chat allow it and
    /// the pair has room for one more. Returns whether the head went out.
    private func dispatchQueuedHead(_ prompt: FollowUpPrompt) -> Bool {
        guard let app, app.settings.hydraQueueHeads || app.settings.hydraAlwaysHeads else { return false }
        return dispatchHead(prompt, origin: .queued)
    }

    /// Hands a message the user sent, idle lead or not, to a Ensembyte-run head, when every
    /// message goes to heads and the pair has room. The local commands stay with the chat.
    /// Returns whether the head went out; if not, the message goes the ordinary way.
    private func dispatchSentHead(text: String, attachments: [Attachment]) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("/spawn ") || trimmed.hasPrefix("/hydra ") {
            let prefixLen = trimmed.hasPrefix("/spawn ") ? 7 : 7
            let taskPrompt = String(trimmed.dropFirst(prefixLen)).trimmingCharacters(in: .whitespacesAndNewlines)
            if !taskPrompt.isEmpty {
                let prompt = FollowUpPrompt(text: taskPrompt, attachments: attachments)
                if dispatchHead(prompt, origin: .sent) { return true }
            }
        }
        guard let app, app.settings.hydraAlwaysHeads else { return false }
        let prompt = FollowUpPrompt(text: trimmed, attachments: attachments)
        guard !prompt.isEmpty, prompt.text != "/plan", prompt.text != "/compact", prompt.text != "/hydra" else { return false }
        return dispatchHead(prompt, origin: .sent)
    }

    /// Sends a prompt out as a Ensembyte-run head with a note on what the lead is doing, or
    /// that it is idle. Returns whether the head went out.
    private func dispatchHead(_ prompt: FollowUpPrompt, origin: HydraHeadInfo.Origin) -> Bool {
        guard let app, let thread, !thread.isArchived, let launch = app.hydraLaunch(for: thread),
              launch.hasRoom(running: app.runningEnsembyteHeads(of: threadID) + unspawnedHydraReservations) else { return false }
        let task = TextCleanup.singleLine(prompt.text, limit: 60)
        let context = app.hydraChatContext(for: threadID)
        let leadIsWorking = phase != .idle
        let text = prompt.text
        return app.spawnEnsembyteHead(from: threadID, task: task, origin: origin, attachments: prompt.attachments) { persona, workplace in
            HydraPrompts.queuedHeadPrompt(persona: persona, task: text, context: context, workplace: workplace, leadIsWorking: leadIsWorking)
        } != nil
    }

    /// Follow-ups queued while the heads were all busy go out as heads once one frees up,
    /// as long as the lead is still at work; an idle lead takes them itself, in order.
    private func dispatchQueuedFollowUps() {
        guard phase != .idle else { return }
        while let index = nextAutomaticFollowUpIndex {
            let merged = mergedBundle(startingAt: index)
            guard dispatchQueuedHead(merged) else { break }
            _ = takeBundle(startingAt: index)
            saveRevision += 1
            scheduleSave()
        }
    }

    /// An interrupted turn keeps its queued follow-ups until a new send.
    private func flushFollowUpsIfIdle() {
        guard phase == .idle, !holdsFollowUpsForRecovery, !isRecoveringProviderTurn,
              !followUpFlushScheduled, nextAutomaticFollowUpIndex != nil, !lastTurnHitLimit,
              thread?.lastStatus != .interrupted else { return }
        followUpFlushScheduled = true
        Task { await startQueuedFollowUpTurn() }
    }

    /// The turn `flushFollowUpsIfIdle` scheduled. Something that started first (the
    /// heads' reports, or the user's own word) owns the queue now: its end drains it.
    private func startQueuedFollowUpTurn() async {
        followUpFlushScheduled = false
        guard phase == .idle, !holdsFollowUpsForRecovery, !isRecoveringProviderTurn, !lastTurnHitLimit else { return }
        // The queue drains exactly as after a completed turn: in order, skipping
        // prompts that emptied while queued.
        _ = drainFollowUps(after: .completed)
    }

    func removeFollowUp(_ id: UUID) {
        followUps.removeAll { $0.id == id }
        tidyBundles()
        saveRevision += 1
        scheduleSave()
    }

    /// Moves a queued follow-up next to another one, for drag reordering. A no-op
    /// when it is already there, so hovering the same half never churns.
    /// Moves a follow-up to sit right before or after `target`; returns whether the queue changed.
    @discardableResult
    func moveFollowUp(_ id: UUID, to target: UUID, placeAfter: Bool) -> Bool {
        guard id != target,
              let from = followUps.firstIndex(where: { $0.id == id }),
              let to = followUps.firstIndex(where: { $0.id == target }) else { return false }
        var dest = to + (placeAfter ? 1 : 0)
        if from < dest { dest -= 1 }
        guard from != dest else { return false }
        let prompt = followUps.remove(at: from)
        followUps.insert(prompt, at: dest)
        unbundleIfSeparated(id)
        saveRevision += 1
        scheduleSave()
        return true
    }

    func updateFollowUp(_ id: UUID, text: String, attachments: [Attachment]) {
        guard let index = followUps.firstIndex(where: { $0.id == id }) else { return }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty, attachments.isEmpty {
            followUps.remove(at: index)
            tidyBundles()
        } else {
            followUps[index].text = text
            followUps[index].attachments = attachments
        }
        saveRevision += 1
        scheduleSave()
    }

    /// Sends the next queued follow-up as a direct user message. Runs when idle after a turn
    /// the user did not stop: completed and failed turns both drain in order, an interrupted
    /// one means the user hit stop, so the queue waits for their next word. Returns whether a turn starts.
    private func drainFollowUps(after status: TurnStatus) -> Bool {
        guard status != .interrupted, phase == .idle, let start = nextAutomaticFollowUpIndex else { return false }
        var next = takeBundle(startingAt: start)
        saveRevision += 1
        // Skip prompts that emptied while queued (an attachment file deleted on disk still counts,
        // so only the text+attachment check applies).
        while next.isEmpty, let index = nextAutomaticFollowUpIndex {
            next = takeBundle(startingAt: index)
            saveRevision += 1
        }
        guard !next.isEmpty else {
            scheduleSave()
            return false
        }
        scheduleSave()
        if handleLocalCommand(next.text.trimmingCharacters(in: .whitespacesAndNewlines)) {
            return drainFollowUps(after: status)
        }
        // This turn starts on its own (see autoStartedTurnToken).
        autoStartedTurnToken &+= 1
        Task {
            await ensureLoaded()
            await startTurn(text: next.text, attachments: next.attachments, queuedFollowUp: next)
        }
        return true
    }

    func implementPlan(_ entryID: String) {
        guard phase == .idle, let entry = entryIndex[entryID], case .plan(var plan) = entry.item.content else { return }
        plan.state = .accepted
        entry.item.content = .plan(plan)
        saveRevision += 1
        app?.updateThread(threadID) { $0.interactionMode = .build }
        Task { await startTurn(text: "Implement the plan.", attachments: [], explicitGraphFollowUp: true) }
    }

    func dismissPlan(_ entryID: String) {
        guard let entry = entryIndex[entryID], case .plan(var plan) = entry.item.content else { return }
        plan.state = .dismissed
        entry.item.content = .plan(plan)
        saveRevision += 1
        scheduleSave()
    }

    private func handleLocalCommand(_ text: String) -> Bool {
        switch text {
        case "/plan":
            if let provider = thread?.provider { app?.providers.recordCommand("plan", for: provider) }
            app?.updateThread(threadID) { $0.interactionMode = $0.interactionMode == .plan ? .build : .plan }
            return true
        case "/compact" where thread?.provider.supportsCompact == true:
            if let provider = thread?.provider { app?.providers.recordCommand("compact", for: provider) }
            compact()
            return true
        case "/hydra":
            guard let app, let thread else { return false }
            let next = !app.hydraIsOn(thread)
            app.setHydra(next, for: thread.id)
            appendHydraNote("Hydra is now \(next ? "enabled" : "disabled") for this chat.")
            return true
        default:
            return false
        }
    }

    /// Starts a turn on `text`. `hydraHeads` marks the message as heads reporting back to
    /// their lead rather than the user's own words; `hydraBrief` marks it as the lead's
    /// brief to a head, shown as a pill rather than a plain bubble.
    private func startTurn(
        text: String, attachments: [Attachment], hydraHeads: [Int]? = nil,
        hydraBrief: Bool = false, hydraTimeoutReport: Bool = false, continuationTurnID: UUID? = nil,
        explicitGraphFollowUp: Bool = false, queuedFollowUp: FollowUpPrompt? = nil,
        providerPromptOverride: String? = nil, isPausedResume: Bool = false,
        handoff: ContinuationHandoffIntent? = nil, mergedFollowUps: [FollowUpPrompt] = [],
        manualHandoff: ContinuationHandoffIntent? = nil,
        newRequestAfter completedTurnID: UUID? = nil
    ) async {
        // A new turn must not race a provider-side archive. This wait occurs before
        // claiming the idle runtime, and the same session is restored before sending.
        await providerHistoryOperation?.value
        await ensureLoaded()
        if let handoff, !canSendHandoffTurn(handoff) { return }
        guard !historyWriteBlocked else {
            finishUnstartedGraphHead(hydraBrief: hydraBrief, hydraTimeoutReport: hydraTimeoutReport, reason: "The head's saved history is read-only.")
            return
        }
        guard phase == .idle, !isReverting, !isRecoveringProviderTurn else {
            if finishUnstartedGraphHead(hydraBrief: hydraBrief, hydraTimeoutReport: hydraTimeoutReport, reason: "The head could not start its assigned turn.") { return }
            if continuationTurnID == nil, !isPausedResume { enqueueFollowUp(text: text, attachments: attachments) }
            return
        }
        guard let app, let initialThread = app.thread(threadID), let project = app.project(initialThread.projectID) else {
            finishUnstartedGraphHead(hydraBrief: hydraBrief, hydraTimeoutReport: hydraTimeoutReport, reason: "The head's project is unavailable.")
            return
        }
        if let head = initialThread.hydra, head.graphTaskID != nil {
            // The initiating task can be stopped while the runtime restores its history.
            if hydraBrief || hydraTimeoutReport, head.status != .running { return }
            guard head.hasOwnCopy, initialThread.worktreePath != nil else {
                if !finishUnstartedGraphHead(hydraBrief: hydraBrief, hydraTimeoutReport: hydraTimeoutReport, reason: "The owned worktree is unavailable.") {
                    appendHydraNote("This graph head needs its owned worktree. Start a new task to continue.")
                }
                return
            }
            if !hydraBrief, head.batchID != nil, head.status == .running, !hydraTimeoutReport {
                appendHydraNote("This graph head is still running. Send a follow-up once it has reported.")
                return
            }
            if !hydraBrief && !hydraTimeoutReport,
               let batchID = head.batchID, let parentID = initialThread.parentThreadID {
                let lead = app.runtime(for: parentID)
                guard await lead.loadHydraGoal(), phase == .idle, thread == initialThread,
                      lead.hydraAllowsManualFollowUp(headID: threadID, batchID: batchID) else {
                    if draft.isEmpty { draft = ComposerDraft(text: text, attachments: attachments) }
                    appendHydraNote("Review this head's interrupted task in the lead's Hydra checkpoint before sending.")
                    return
                }
            }
        }
        guard !initialThread.isArchived else {
            if finishUnstartedGraphHead(hydraBrief: hydraBrief, hydraTimeoutReport: hydraTimeoutReport, reason: "The head was archived before its turn started.") { return }
            if continuationTurnID == nil, !isPausedResume { enqueueFollowUp(text: text, attachments: attachments) }
            return
        }
        if let continuationTurnID {
            guard acceptsContinuation(continuationTurnID) else { return }
        } else if continuationCheckpoint?.state == .waiting {
            guard await app.autoContinue.cancelWait(threadID), phase == .idle, thread == initialThread else {
                if !isPausedResume { enqueueFollowUp(text: text, attachments: attachments) }
                return
            }
        } else if continuationWriteUnconfirmed, let checkpoint = continuationCheckpoint {
            guard await writeContinuation(checkpoint, replacing: checkpoint), phase == .idle, thread == initialThread else {
                if !isPausedResume { enqueueFollowUp(text: text, attachments: attachments) }
                return
            }
        }
        // শেষ অপেক্ষার পর ড্রাফট আর কিউ দুটোই মিলিয়ে নিয়ে একই লেখায় টার্নটি সংরক্ষণ করি।
        if handoffRequiresManualSend && manualHandoff == nil { return }
        let handoffToClaim = handoff ?? manualHandoff ?? persistedHandoffDraft.flatMap { $0.continuesInSourceThread ? $0 : nil }
        if let handoffToClaim {
            guard canSendHandoffTurn(handoffToClaim, automatic: manualHandoff == nil),
                  followUps == mergedFollowUps, followUpEdit == nil else {
                if handoff != nil {
                    appendNotice(.warning, "Your queued work changed. Review the unsent account handoff before continuing.")
                }
                if handoff == nil, draft.isEmpty { draft = ComposerDraft(text: text, attachments: attachments) }
                return
            }
        } else if continuationTurnID == nil, persistedHandoffDraft != nil {
            guard await clearPersistedHandoffDraft(), phase == .idle, thread == initialThread else {
                if draft.isEmpty { draft = ComposerDraft(text: text, attachments: attachments) }
                app.showToast("The recovered draft could not be prepared for sending.")
                return
            }
        }
        if explicitGraphFollowUp, initialThread.hydra?.graphTaskID != nil {
            hydraGraphFollowUpPolicy.allowAfterExplicitSend(holding: followUps)
        }
        let turnIndex = (turns.map(\.index).max() ?? -1) + 1
        var turn = TurnRecord(index: turnIndex)
        if let previous = turns.last, previous.status != .running,
           let saved = providerInterruption(for: previous.id) {
            let snapshot = saved.approvals.isEmpty ? nil : ProviderInterruption(approvals: saved.approvals)
            setProviderInterruption(snapshot, for: previous.id)
        }
        if let continuationTurnID { turn.id = continuationTurnID }
        let userItem = TimelineItem(turnID: turn.id, content: .user(UserMessage(text: text, attachments: attachments, hydraHeads: hydraHeads, hydraBrief: hydraBrief ? true : nil, isPausedResume: isPausedResume ? true : nil)))
        turn.userItemID = userItem.id
        if let handoffToClaim, !claimHandoffTurn(turn, userItem: userItem, consuming: handoffToClaim,
                                                automatic: manualHandoff == nil) {
            if draft.isEmpty { draft = ComposerDraft(text: text, attachments: attachments) }
            app.showToast("The account continuation could not be saved for sending.")
            return
        }
        // কেবল সফল টার্নের পর সরাসরি পাঠানো অনুরোধে নতুন হিসাব শুরু হয়।
        // বর্তমান অ্যাকাউন্ট রাখলে পুরনো বার্তার আইডি আর ফরওয়ার্ড করা প্রসঙ্গ সুরক্ষিত থাকে।
        if let completedTurnID, turns.last?.id == completedTurnID, turns.last?.status == .completed,
           handoffToClaim == nil, !handoffVisitedAccountIDs.isEmpty, let accountID = initialThread.providerAccountID {
            handoffVisitedAccountIDs = [accountID]
        }
        turns.append(turn)
        saveRevision += 1
        currentTurnID = turn.id
        currentProviderDiff = nil
        currentProviderAnchor = nil
        // A new turn is a new plan: the mirror and its owner are cleared so the turn's
        // first list starts fresh rather than merging into the settled one behind it, and
        // a late rewrite of the finished turn's list is dropped against the new owner.
        todos = .init()
        todosTurnID = nil
        planApprovalAnnouncedTurnID = nil
        append(userItem)
        phase = .starting
        turnStartedAt = .now
        app.updateThread(threadID) {
            $0.updatedAt = .now
            $0.lastStatus = .running
        }
        // A settled thread put back to work is open again.
        app.reopenIfSettled(threadID)
        hydraCurrentTurnTouchedPaths = []
        // `hydraHeads == nil` marks a turn of the user's own: it starts the request's
        // delegation budget over. Turns carrying head reports or a refusal notice continue it.
        if let stream = legacyDelegationStream { finishLegacyDelegationStream(for: stream.turnID) }
        delegationParser = nil
        hydraBudget.beginTurn(userAuthored: hydraHeads == nil)
        // A finished head told more from the panel is at work again: its lead's team
        // counts it, and its next report goes out as a fresh one.
        if let info = initialThread.hydra, info.kind == .ensembyte, info.isFinished {
            app.updateHydraHead(threadID) {
                $0.status = .running
                $0.finishedAt = nil
                if info.graphTaskID != nil {
                    $0.canStop = true
                    $0.batchID = nil
                }
            }
        }
        if let info = initialThread.hydra, info.kind == .ensembyte {
            app.updateHydraHead(threadID) {
                if turns.count > 1 {
                    $0.startedAt = .now
                    $0.queuedAt = nil
                    $0.executionStartedAt = .now
                }
                $0.executionFinishedAt = nil
                $0.landingStartedAt = nil
                $0.landingFinishedAt = nil
            }
        }
        // A Ensembyte-run head gets so long for a turn, on any provider. The API sessions
        // stop themselves a little sooner from inside the turn; this is the backstop, and
        // the only stop a CLI head has.
        let isFinalReport = headReportsNext
        headReportsNext = false
        // A work turn of the head (not its report turn, which carries the last stop's
        // reason to `finishHydraHead`): an earlier stop is old news by now, so its
        // reason cannot follow a head that is steered on for fresh work.
        if initialThread.hydra?.kind == .ensembyte, !isFinalReport { hydraLastStopReason = nil }
        if initialThread.hydra?.kind == .ensembyte {
            let allowance = isFinalReport
                ? HydraBudget.reportSeconds
                : HydraBudget.maxSeconds + (initialThread.provider.isAPIKeyBased ? 90 : 0)
            headBudget?.cancel()
            headBudget = Task { [weak self] in
                try? await Task.sleep(for: .seconds(allowance))
                guard let self, !Task.isCancelled, self.currentTurnID == turn.id, self.phase != .idle else { return }
                self.headBudgetSpent = !isFinalReport
                // The budget clock is what stopped this turn: it writes the shared stop
                // reason and pulls the watchdog's "Thinking for N min…" label, so the
                // row and the finished record both show the budget, not the stall.
                self.hydraLastStopReason = HydraBudget.stoppedNote
                if let activity = self.hydraActivity, activity.hasPrefix("Thinking for ") { self.hydraActivity = nil }
                self.interrupt()
            }
        }
        saveNow()
        // The chat is named as its first message goes in, not when the session finally
        // takes it: a cold session can take seconds, and a first send that fails must
        // not leave the chat nameless for good.
        if !isPausedResume {
            generateTitle(from: text, attachments: attachments)
        }

        await ensureModel(initialThread)

        let directory = initialThread.worktreePath ?? project.path
        let git = Git(directory)
        let checkpointRef = Git.checkpointRef(thread: threadID, turn: turnIndex, phase: "start")
        // Anything could have happened in the checkout since the last turn, so no snapshot
        // from it stands any more.
        settledTree = nil
        latestTree = nil
        treeEpoch += 1
        // The other checkouts earlier commands worked in are snapshotted afresh for the
        // same reason, alongside the checkpoint, so a command there this turn is diffed
        // from a tree that predates it. A folder that is gone is forgotten.
        foreignTrees = [:]
        for root in foreignRoots {
            guard FileManager.default.fileExists(atPath: root) else { foreignRoots.remove(root); continue }
            foreignTrees[root] = captureTree(Git(root))
        }
        // The checkpoint is several git processes over the whole checkout. It runs while
        // the session starts rather than in front of it, and both are waited for before a
        // word reaches the model, so nothing the agent does can slip past the snapshot.
        let checkpoint = Task.detached(priority: .userInitiated) { () -> Bool in
            guard await git.isRepository() else { return false }
            return (try? await git.captureCheckpoint(checkpointRef)) != nil
        }

        do {
            // A session started while the message was being typed is the one to use. The
            // session starts alongside the checkpoint. It is picked up from the runtime
            // afterwards rather than handed back as a value, because a session is not
            // Sendable and this task is one of its own.
            if let warmup { await warmup.value }
            let start = Task { () async throws -> Void in
                if continuationTurnID != nil {
                    _ = try await self.resumeBoundSession(directory: directory)
                } else {
                    _ = try await self.ensureSession(directory: directory)
                }
            }
            if await checkpoint.value {
                updateTurn(turn.id) { $0.baseCheckpoint = checkpointRef }
            }
            try await start.value
            if SlashCommand.name(in: text) != nil {
                await app.providers.loadCommands(initialThread.provider, directory: directory)
            }
            // The user can stop a turn while it is still starting.
            guard currentTurnID == turn.id, let session, let thread = app.thread(threadID) else { return }
            let command = SlashCommand.name(in: text).flatMap { name in
                app.providers.commands[ProviderRegistry.commandKey(thread.provider, directory: directory)]?.first { $0.name == name }
            }
            var prompt = providerPromptOverride ?? text
            // কেবল পাঠানোর কপিতে নির্দেশনা দিন। রিজিউম, হ্যান্ডঅফ আর Hydra-র নিজস্ব বার্তা অপরিবর্তিত থাকে।
            if let guidance = thread.effortGuidance, providerPromptOverride == nil, !isPausedResume,
               hydraHeads == nil, !hydraBrief, !hydraTimeoutReport, !isFinalReport,
               continuationTurnID == nil, handoff == nil {
                prompt = EffortScale(app.effortOption(for: thread)).prompt(text, guidance: guidance)
            }
            let files = attachments.filter { !$0.isImage }
            if !files.isEmpty {
                prompt += "\n\nAttached files:\n" + files.map { "- \($0.path)" }.joined(separator: "\n")
            }
            // Every lead's heads are Ensembyte-run, and it is told how to ask Ensembyte for
            // them. A session that keeps that policy in its system prompt (the API providers,
            // and Claude, Codex and Copilot) gets the team note here; every other CLI also
            // gets the policy, having nowhere else to keep it. The user's enabled delegation
            // request is added below both paths.
            if let launch = app.hydraLaunch(for: thread) {
                let merge = launch.autoMerges ? HydraPrompts.mergeStatus(merges: hydraMerges, unmergedFiles: app.hydraUnmergedFileCount(of: threadID)) : nil
                let team = HydraPrompts.teamStatus(app.hydraTeam(of: threadID).compactMap(\.hydra))
                let canDelegate = hydraBudget.canDelegate
                if Self.keepsHydraPolicyInSystemPrompt(thread.provider) {
                    prompt = (hydraHeads == nil ? HydraPrompts.fallbackTurnNote(team: team, merge: merge) : HydraPrompts.fallbackReportNote(team: team, merge: merge, canDelegate: canDelegate)) + prompt
                } else if hydraHeads == nil {
                    prompt = HydraPrompts.fallbackPreamble(launch, team: team, merge: merge) + prompt
                } else {
                    prompt = HydraPrompts.fallbackReportPreamble(launch, team: team, merge: merge, canDelegate: canDelegate) + prompt
                }
                // Selecting Hydra is a request to delegate. Carry that request at the
                // user-input boundary as well as keeping the routing policy in the session.
                // Automatic reports and paused-turn resumptions stay focused on direct execution.
                if hydraHeads == nil, !isPausedResume {
                    let lower = text.lowercased()
                    let explicitSpawn = (lower.contains("hydra") && (lower.contains("spawn") || lower.contains("delegate") || lower.contains("head")))
                        || lower.contains("spawn heads")
                        || lower.contains("/hydra")
                        || lower.contains("/spawn")
                    prompt = HydraPrompts.delegationRequest(launch, explicitSpawn: explicitSpawn) + prompt
                }
            }
            // Leave slash commands at the start of the input; deliver guidance with the next ordinary message.
            var injectedAntiSlopPolicy = false
            let antiSlopEpoch = sessionEpoch
            if !Self.keepsHydraPolicyInSystemPrompt(thread.provider),
               SlashCommand.name(in: text) == nil,
               !antiSlopFallbackSent {
                let instructions = AntiSlopPolicy.instructions(enabled: sessionSignature?.antiSlopEnabled ?? app.settings.antiSlopEnabled)
                if !instructions.isEmpty {
                    prompt = instructions + "\n\n" + prompt
                    injectedAntiSlopPolicy = true
                }
            }
            // Forwarded context from the source thread precedes the first ordinary
            // message, after the prompt the user's own words built. A slash command
            // consumes no ordinary prompt, so it neither carries the snapshot nor
            // spends the one delivery.
            var injectedContinuation = false
            let continuationEpoch = sessionEpoch
            if let continuation, handoffVisitedAccountIDs.isEmpty, continuationDelivery.isPending, SlashCommand.name(in: text) == nil {
                prompt = continuation.prompt + "\n\n" + prompt
                injectedContinuation = true
            }
            // A block dropped with no refusal turn left to say so still reaches the lead:
            // its notice rides on the front of whatever turn comes next. Taken here, with
            // the send about to run, so a turn that aborts while starting keeps it waiting.
            if let notice = hydraBudget.takeDropNotice() {
                prompt = notice + prompt
            }
            if let continuationTurnID {
                guard let codex = session as? CodexSession, let principal = continuationCheckpoint?.principal,
                      await currentPrincipal(codex) == principal,
                      self.session === session, acceptsContinuation(continuationTurnID, starting: true) else {
                    throw ProviderError.failed("The original account or session changed before continuation.")
                }
            }
            if let head = app.thread(threadID), let batchID = head.hydra?.batchID,
               head.hydra?.graphTaskID != nil, let leadID = head.parentThreadID {
                let identity = sessionIdentity ?? head.providerSessionID
                guard let lead = app.existingRuntime(for: leadID),
                      await lead.recordHydraGraphBinding(
                        headID: threadID, batchID: batchID,
                        binding: .init(providerAccountID: head.providerAccountID, providerSessionID: identity)
                      ),
                      self.session === session, currentTurnID == turn.id, phase == .starting,
                      app.thread(threadID)?.hydra?.status == .running else {
                    throw ProviderError.failed("The Hydra provider session could not be checkpointed for this attempt.")
                }
            }
            let beingCheckpointed = checkpointProviderTurn(turn.id, directory: directory)
            if let binding = beingCheckpointed.session, binding.provider == .codex,
               binding.accountID != nil, binding.principal != nil, persistenceEnabled {
                let snapshot = snapshotForSave()
                let saved = await DiskWriter.shared.writeThreadDurably(snapshot)
                if saved { acknowledgeSave(snapshot) }
                guard !Task.isCancelled, currentTurnID == turn.id, phase == .starting,
                      persistenceEnabled, self.session === session, session.isRunning,
                      sessionEpoch == continuationEpoch, let current = self.thread, let sessionIdentity,
                      providerWorkspace(for: current) == binding.directory,
                      binding == ProviderInterruption.Session(thread: current, directory: binding.directory,
                                                              sessionID: sessionIdentity) else {
                    throw CancellationError()
                }
                guard saved else {
                    if let queuedFollowUp {
                        followUps.insert(queuedFollowUp, at: 0)
                    } else if explicitGraphFollowUp, !isPausedResume {
                        if draft.isEmpty {
                            draft = ComposerDraft(text: text, attachments: attachments)
                        } else {
                            followUps.insert(.init(text: text, attachments: attachments), at: 0)
                        }
                    }
                    if let pendingSend {
                        followUps.insert(pendingSend, at: 0)
                        self.pendingSend = nil
                    }
                    appendNotice(.error, "Ensembyte could not save recovery evidence before sending this message.")
                    await finishTurn(status: .interrupted, turnID: turn.id)
                    return
                }
            }
            guard self.session === session else { throw CancellationError() }
            if thread.provider.acceptsAPIKey,
               sessionSignature?.credentialRevision != app.providers.credentialRevision(for: thread.provider) {
                throw ProviderError.failed("The API key changed before this message was sent. Review the account and send again.")
            }
            updateTurn(turn.id) { $0.dispatchedToProvider = true }
            saveRevision += 1
            phase = .running
            try await session.send(TurnInput(
                text: prompt,
                images: thread.provider.supportsImages ? attachments.filter(\.isImage) : [],
                model: thread.model,
                effort: app.providerEffort(for: thread),
                serviceTier: serviceTier(for: thread),
                fastMode: thread.fastMode,
                runtimeMode: thread.runtimeMode,
                interactionMode: thread.interactionMode,
                isFinalReport: isFinalReport,
                command: command,
                clientTurnID: turn.id
            ))
            // Failed sends and replaced sessions must leave delivery pending.
            if injectedAntiSlopPolicy, sessionEpoch == antiSlopEpoch {
                antiSlopFallbackSent = true
            }
            if injectedContinuation {
                continuationDelivery.didSend(epoch: continuationEpoch, currentEpoch: sessionEpoch)
            }
            // The session has a conversation the provider can resume from here on.
            if sessionEpoch == continuationEpoch, self.session === session, let unsentSessionID {
                self.unsentSessionID = nil
                app.updateThread(threadID) { $0.providerSessionID = unsentSessionID }
            }
            if let command { app.providers.recordCommand(command.name, for: thread.provider) }
        } catch {
            guard currentTurnID == turn.id, terminalGate.reserveDelivery(turn.id) else { return }
            if finishTurnUpdatingCLI(error.localizedDescription, status: .failed, turnID: turn.id) { return }
            if !(error is CancellationError) { observeAccountFailure(error.localizedDescription) }
            appendNotice(.error, error.localizedDescription)
            await finishTurn(status: .failed, turnID: turn.id)
        }
    }

    /// Whether the provider's session carries the lead's Hydra policy from launch: the API
    /// sessions put it in their system prompt, and Claude, Codex and Copilot define it at
    /// launch with their own sub-agent tool switched off. Such a session takes the team as
    /// part of its signature, so a change to the team, or Hydra going on or off, restarts
    /// it, and the switch-off holds for every turn and every relaunch.
    private static func keepsHydraPolicyInSystemPrompt(_ provider: ProviderKind) -> Bool {
        AppModel.hydraDefinesPolicyAtLaunch(provider) || provider.isAPIKeyBased
    }

    /// Codex takes fast mode per turn as a service tier; models without a fast tier send none.
    /// A tier a pair picked past the plain fast one (Ultrafast) is sent while the model
    /// still lists it.
    private func serviceTier(for thread: ChatThread) -> String? {
        guard thread.provider == .codex,
              let option = app?.providers.model(thread.model, for: thread.provider),
              let tier = option.fastTier else { return nil }
        guard thread.fastMode else { return ModelSpeedTier.standardID }
        if let chosen = thread.speedTier, option.speeds.contains(where: { $0.id == chosen }) { return chosen }
        return tier
    }

    /// A thread with no model yet takes the provider's default, so the session launches
    /// with the model the app would show.
    private func ensureModel(_ thread: ChatThread) async {
        guard thread.model == nil, let app else { return }
        await app.providers.loadCatalog(thread.provider)
        if let model = app.providers.defaultModel(for: thread.provider) {
            let preference = app.settings.preference(for: thread.provider, model: model.id)
            let scale = EffortScale(model)
            app.updateThread(threadID) {
                guard $0.provider == thread.provider, $0.model == nil else { return }
                $0.model = model.id
                $0.effort = scale.providerEffort($0.effort ?? preference.effort)
                $0.effortGuidance = scale.isGuided ? $0.effortGuidance ?? preference.effortGuidance : nil
            }
        }
    }

    /// The provider process, started while the user is still typing the first message,
    /// so sending does not wait for the CLI to boot: about half a second for `claude`.
    /// Only for CLI providers without a session; a send in the meantime waits for the
    /// warm-up instead of starting a second process.
    func warmSession() {
        guard phase == .idle, session == nil, warmup == nil, !isReverting,
              !isLoadingHistory, !holdsFollowUpsForRecovery, !isRecoveringProviderTurn,
              let app, let thread = app.thread(threadID), !thread.isArchived, !thread.provider.isAPIKeyBased,
              let project = app.project(thread.projectID) else { return }
        let directory = thread.worktreePath ?? project.path
        warmup = Task { [weak self] in
            guard let self else { return }
            await ensureModel(thread)
            guard phase == .idle, session == nil, !holdsFollowUpsForRecovery, !isRecoveringProviderTurn else {
                warmup = nil
                return
            }
            // A start that fails is not retried on every keystroke: the send makes its own.
            if (try? await ensureSession(directory: directory, isWarmup: true)) != nil { warmup = nil }
        }
    }

    /// Prepares a persisted account-owned session for durable continuation.
    func resumeBoundSession(directory: String) async throws -> any ProviderSession {
        guard let thread, thread.providerAccountID != nil else {
            throw ProviderError.failed("Confirm which account owns this conversation before continuing automatically.")
        }
        guard thread.provider == .codex || thread.provider == .grok else {
            throw ProviderError.failed("\(thread.provider.displayName) cannot verify exact resume for automatic continuation.")
        }
        return try await ensureSession(directory: directory, allowNewSession: false)
    }

    func ensureSession(directory: String, allowNewSession: Bool = true, isWarmup: Bool = false,
                       recovery: ProviderInterruption.Session? = nil) async throws -> any ProviderSession {
        guard recovery != nil || !isRecoveringProviderTurn else { throw CancellationError() }
        guard let app, let thread = app.thread(threadID) else { throw ProviderError.notRunning }
        let resumeSessionID = recovery?.sessionID ?? thread.providerSessionID
        let boundAccountID = recovery?.accountID ?? thread.providerAccountID
        if !allowNewSession && resumeSessionID?.isEmpty != false {
            throw ProviderError.failed("The original conversation has no upstream session ID to resume.")
        }
        let account = try app.providers.accounts.accountForSession(
            thread.provider, boundAccountID: boundAccountID, resuming: resumeSessionID != nil
        )
        let legacyResume = recovery == nil && thread.provider.supportsAccounts && boundAccountID == nil && resumeSessionID != nil
        let mayStartNewSession = allowNewSession && !legacyResume && recovery == nil
        let expectedSessionID = mayStartNewSession ? nil : resumeSessionID
        let launchEpoch = sessionEpoch
        if thread.provider.acceptsAPIKey { await LoginEnvironment.load() }
        guard sessionEpoch == launchEpoch else { throw CancellationError() }
        let revision = app.providers.credentialRevision(for: thread.provider)

        func validateLaunchTarget() throws {
            guard app.providers.credentialRevision(for: thread.provider) == revision else {
                throw ProviderError.failed("The API key changed during setup. Review the account and send again.")
            }
            guard !Task.isCancelled, let current = app.thread(threadID),
                  current.provider == thread.provider, current.projectID == thread.projectID,
                  current.worktreePath == thread.worktreePath, current.providerAccountID == thread.providerAccountID,
                  current.providerAccountPrincipal == thread.providerAccountPrincipal,
                  current.providerSessionID == thread.providerSessionID, current.providerResumeAt == thread.providerResumeAt else {
                throw CancellationError()
            }
            if let recovery {
                guard recovery == providerRecoverySession, recovery.directory == directory else {
                    throw CancellationError()
                }
            }
            if let account {
                guard app.providers.isLiveAccount(account) else {
                    throw ProviderError.failed("This conversation’s account is being removed.")
                }
                let boundAccountID = legacyResume ? nil : account.id
                guard try app.providers.accounts.accountForSession(
                    thread.provider, boundAccountID: boundAccountID, resuming: legacyResume
                )?.id == account.id else {
                    throw CancellationError()
                }
                if app.providers.accountState(account.id).auth == .signedOut {
                    throw ProviderError.failed(
                        "Sign in to this conversation’s \(thread.provider.displayName) account in Settings → Providers."
                    )
                }
            }
        }

        try validateLaunchTarget()
        // Copilot switches modes live, except that Auto's assisted-approval judge is a
        // session flag: entering or leaving Auto resumes the session with it set right.
        let copilotLaunchMode: RuntimeMode? = thread.provider == .copilot && thread.runtimeMode == .auto ? .auto : nil
        // A pair that sends its heads out on another provider names their model from that
        // provider's catalogue, which this chat may never have loaded. The lead's brief
        // names the model, and the brief is part of the session's signature, so the
        // catalogue loads first rather than the session restarting once it has.
        if recovery == nil, app.hydraIsOn(thread), let pair = app.hydraPair(for: thread),
           app.hydraHeadsProvider(of: pair) != thread.provider {
            await app.providers.loadCatalog(app.hydraHeadsProvider(of: pair))
        }
        // Claude, Codex and Copilot define the lead's Hydra policy at launch, with their own
        // sub-agent tool switched off; the API providers put it in their system prompt.
        // Either way the team is part of the session, and a change to it restarts one.
        guard sessionEpoch == launchEpoch, !isStartingSession else { throw CancellationError() }
        try validateLaunchTarget()
        let hydra = Self.keepsHydraPolicyInSystemPrompt(thread.provider) ? app.hydraLaunch(for: thread) : nil
        let providerEffort = app.providerEffort(for: thread)
        let signature = SessionSignature(
            provider: thread.provider,
            directory: directory,
            launchRuntimeMode: thread.provider == .cursor || thread.provider == .grok || thread.provider == .devin || thread.provider == .antigravity || thread.provider == .omp ? thread.runtimeMode : copilotLaunchMode,
            launchEffort: thread.provider == .claude || thread.provider == .antigravity ? providerEffort : nil,
            launchFast: thread.provider == .claude ? thread.fastMode : nil,
            launchModel: thread.provider == .antigravity ? thread.model : nil,
            launchInteraction: thread.provider == .antigravity || thread.provider == .omp ? thread.interactionMode : nil,
            hydra: hydra,
            antiSlopEnabled: app.settings.antiSlopEnabled,
            accountID: account?.id,
            credentialRevision: revision
        )
        if recovery != nil, session?.isRunning == true {
            throw ProviderError.failed("Finish using the open provider session before recovering this turn.")
        }
        if let session, session.isRunning, sessionSignature == signature,
           expectedSessionID == nil || expectedSessionID == sessionIdentity {
            if let expected = thread.providerAccountPrincipal, let codex = session as? CodexSession {
                guard await currentPrincipal(codex) == expected, self.session === session, sessionEpoch == launchEpoch else {
                    throw ProviderError.failed("Sign in as the original account to continue this conversation.")
                }
                try validateLaunchTarget()
            }
            if let codex = session as? CodexSession, thread.hydra?.codexHistoryArchived == true {
                try await codex.restoreHeadHistory()
                guard sessionEpoch == launchEpoch, self.session === session else { throw CancellationError() }
                try validateLaunchTarget()
                app.updateHydraHead(threadID) {
                    $0.codexHistoryArchived = false
                    $0.providerHistoryIssue = nil
                }
            }
            if let expectedSessionID { requiredSessionID = expectedSessionID }
            if !isWarmup, recovery == nil, thread.providerSessionID == nil, thread.providerAccountID == nil, let account {
                let boundPrincipal: ProviderAccountPrincipal?
                if let expected = thread.providerAccountPrincipal {
                    boundPrincipal = expected
                } else if let codex = session as? CodexSession {
                    boundPrincipal = await currentPrincipal(codex)
                } else {
                    boundPrincipal = nil
                }
                guard self.session === session, sessionEpoch == launchEpoch else { throw CancellationError() }
                try validateLaunchTarget()
                app.updateThread(threadID) {
                    $0.providerAccountID = account.id
                    if let boundPrincipal, $0.providerAccountPrincipal == nil {
                        $0.providerAccountPrincipal = boundPrincipal
                    }
                }
            }
            return session
        }
        // A message sent right after launch waits for the login shell, where a CLI installed
        // off the fallback PATH is found; this must not read as "not installed".
        await LoginEnvironment.load()
        guard sessionEpoch == launchEpoch, !isStartingSession else { throw CancellationError() }
        try validateLaunchTarget()
        releaseSession(stop: true)
        try await waitForReplacedSessions()
        try validateLaunchTarget()
        let environment = app.providers.environment(for: thread.provider, account: account)

        func start(_ candidate: any ProviderSession) async throws -> String {
            session = candidate
            sessionSignature = signature
            requiredSessionID = expectedSessionID
            let returnedID = try await sessionCoordinator.start(candidate)
            guard session === candidate, !Task.isCancelled else { throw CancellationError() }
            let reportedID = sessionIdentity ?? returnedID
            if let expectedSessionID, returnedID != expectedSessionID || reportedID != expectedSessionID {
                throw ProviderError.failed("The provider did not resume the original conversation.")
            }
            return reportedID
        }

        if thread.provider.isAPIKeyBased {
            guard !app.settings.apiKey(for: thread.provider).isEmpty else {
                throw ProviderError.notInstalled(thread.provider)
            }
            func makeAPISession(resumeID: String?) -> any ProviderSession {
                let configuration = SessionConfiguration(
                    provider: thread.provider,
                    executable: nil,
                    workingDirectory: URL(fileURLWithPath: directory),
                    environment: environment,
                    resumeID: resumeID,
                    resumeAt: resumeID == nil ? nil : thread.providerResumeAt,
                    model: thread.model,
                    effort: providerEffort,
                    fastMode: thread.fastMode,
                    runtimeMode: thread.runtimeMode,
                    interactionMode: thread.interactionMode,
                    apiKey: app.settings.apiKey(for: thread.provider),
                    hydra: hydra,
                    solo: app.isSingleAgentMode(for: threadID),
                    transcript: apiTranscript(),
                    isHydraHead: thread.hydra?.kind == .ensembyte,
                    antiSlopEnabled: signature.antiSlopEnabled,
                    allowNewSession: mayStartNewSession
                )
                let created: OpenAICompatibleSession = switch thread.provider {
                case .deepseek: DeepSeekSession(configuration: configuration)
                case .meta: MetaSession(configuration: configuration)
                case .zai: ZaiSession(configuration: configuration)
                default: DeepSeekSession(configuration: configuration)
                }
                created.isCredentialCurrent = { [weak app, kind = thread.provider] in
                    app?.providers.credentialRevision(for: kind) == revision
                }
                observe(created)
                return created
            }
            var candidate = makeAPISession(resumeID: thread.providerSessionID)
            let sessionID: String
            var started = false
            defer {
                if !started {
                    candidate.onEvent = nil
                    if session === candidate {
                        releaseSession(stop: true)
                    } else {
                        candidate.stop()
                    }
                }
            }
            do {
                sessionID = try await start(candidate)
            } catch where thread.providerSessionID != nil && thread.providerResumeAt == nil && mayStartNewSession && session === candidate && !Task.isCancelled {
                // The session that would not resume is let go of entirely, handler and
                // all, before the one that starts over takes its place.
                releaseSession(stop: true)
                try await waitForReplacedSessions()
                try validateLaunchTarget()
                candidate = makeAPISession(resumeID: nil)
                sessionID = try await start(candidate)
            }
            guard session === candidate else { throw CancellationError() }
            try validateLaunchTarget()
            started = true
            sessionIdentity = sessionID
            app.updateThread(threadID) { $0.providerSessionID = sessionID }
            return candidate
        }

        guard let executable = app.providers.executable(for: thread.provider) else {
            throw ProviderError.notInstalled(thread.provider)
        }
        func makeSession(resumeID: String?) -> any ProviderSession {
            let configuration = SessionConfiguration(
                provider: thread.provider,
                executable: executable,
                workingDirectory: URL(fileURLWithPath: directory),
                environment: environment,
                resumeID: resumeID,
                resumeAt: resumeID == nil || recovery != nil ? nil : thread.providerResumeAt,
                model: thread.model,
                effort: providerEffort,
                fastMode: thread.fastMode,
                runtimeMode: thread.runtimeMode,
                interactionMode: thread.interactionMode,
                hydra: hydra,
                solo: app.isSingleAgentMode(for: threadID),
                isHydraHead: thread.provider == .codex && thread.hydra?.kind == .ensembyte,
                managesCodexHeadHistory: thread.provider == .codex && thread.hydra?.tracksProviderHistory == true
                    && (resumeID == nil || thread.hydra?.ownedCodexSessionID == resumeID),
                codexHistoryArchived: thread.hydra?.ownedCodexSessionID == resumeID && thread.hydra?.codexHistoryArchived == true,
                codexHistoryDirectory: thread.hydra?.ownedCodexWorkingDirectory,
                antiSlopEnabled: signature.antiSlopEnabled,
                isVoiceOrchestrator: thread.isVoiceSession,
                allowNewSession: mayStartNewSession,
                recoveryPrincipal: recovery?.principal
            )
            let created: any ProviderSession = switch thread.provider {
            case .codex: CodexSession(configuration: configuration)
            case .claude: ClaudeSession(configuration: configuration)
            case .antigravity: AntigravitySession(configuration: configuration)
            case .copilot: CopilotSession(configuration: configuration)
            case .commandcode: CommandCodeSession(configuration: configuration)
            case .pi: PiSession(configuration: configuration)
            case .omp: OmpSession(configuration: configuration)
            case .cursor, .opencode, .opencodeGo, .grok, .devin: ACPSession(configuration: configuration)
            case .deepseek: DeepSeekSession(configuration: configuration)
            case .meta: MetaSession(configuration: configuration)
            case .zai: ZaiSession(configuration: configuration)
            }
            if recovery == nil {
                observe(created)
            } else {
                sessionCoordinator.invalidate()
            }
            return created
        }

        var candidate = makeSession(resumeID: resumeSessionID)
        let sessionID: String
        var started = false
        var discardResumeAnchor = false
        defer {
            if !started {
                candidate.onEvent = nil
                if session === candidate {
                    releaseSession(stop: true)
                } else {
                    candidate.stop()
                }
            }
        }
        do {
            sessionID = try await start(candidate)
        } catch where mayStartNewSession && session === candidate && !Task.isCancelled
            && !(thread.provider == .codex && thread.hydra?.codexHistoryArchived == true
                && thread.hydra?.ownedCodexSessionID == thread.providerSessionID && thread.providerSessionID != nil)
            && Self.startsOver(after: error, resuming: thread) {
            // The session that would not resume is let go of entirely, handler and all,
            // before the one that starts over takes its place. A conversation the provider
            // no longer has cannot be picked up at a rewind anchor either, so the anchor
            // goes with it, and the chat is told its agent starts afresh.
            releaseSession(stop: true)
            try await waitForReplacedSessions()
            try validateLaunchTarget()
            if Self.lostConversation(error) {
                discardResumeAnchor = true
                if currentTurnID != nil {
                    appendNotice(.warning, "\(thread.provider.displayName) no longer has this conversation. It starts a new one here, without the messages above.")
                }
            } else if currentTurnID != nil {
                appendNotice(.warning, "\(thread.provider.displayName) couldn't pick this conversation back up (\(error.localizedDescription)). It starts a new one here, without the messages above.")
            }
            candidate = makeSession(resumeID: nil)
            sessionID = try await start(candidate)
        }
        guard session === candidate else { throw CancellationError() }
        try validateLaunchTarget()
        let principal: ProviderAccountPrincipal?
        if let codex = candidate as? CodexSession, account != nil, !legacyResume {
            let generation = sessionEpoch
            principal = await currentPrincipal(codex)
            guard session === candidate, sessionEpoch == generation else { throw CancellationError() }
            try validateLaunchTarget()
            if let expected = recovery?.principal ?? thread.providerAccountPrincipal, principal != expected {
                throw ProviderError.failed("Sign in as the original account to continue this conversation.")
            }
        } else {
            principal = nil
        }
        started = true
        if recovery != nil {
            sessionIdentity = sessionID
            return candidate
        }
        let newAccountID = !isWarmup && thread.providerSessionID == nil && thread.providerAccountID == nil ? account?.id : nil
        let mayBindPrincipal = !isWarmup && principal != nil && thread.providerAccountPrincipal == nil
            && (thread.providerSessionID == nil || thread.providerSessionID == sessionID)
        if discardResumeAnchor || newAccountID != nil || mayBindPrincipal {
            app.updateThread(threadID) {
                if discardResumeAnchor { $0.providerResumeAt = nil }
                if let newAccountID { $0.providerAccountID = newAccountID }
                if mayBindPrincipal { $0.providerAccountPrincipal = principal }
            }
        }
        recordSessionID(sessionID)
        if thread.provider == .codex, thread.hydra?.kind == .ensembyte,
           thread.hydra?.tracksProviderHistory == true {
            app.updateHydraHead(threadID) {
                // A resumed/imported id never gains ownership retroactively.
                if thread.providerSessionID == nil { $0.ownedCodexSessionID = sessionID }
                if $0.ownedCodexSessionID == sessionID {
                    $0.codexHistoryArchived = false
                    $0.ownedCodexWorkingDirectory = directory
                    $0.providerHistoryIssue = nil
                }
            }
        }
        return candidate
    }

    private func currentPrincipal(_ session: CodexSession) async -> ProviderAccountPrincipal? {
        guard let status = try? await session.voiceRequest("account/read", ["refreshToken": false], seconds: 5)
        else { return nil }
        return ProviderRegistry.codexContinuationPrincipal(fromAccountStatus: status)
    }

    /// A completion owns one process incarnation and one completed turn. The strong
    /// reference keeps that process available through landing; it confers no authority
    /// over a replacement session or a later turn on the same process.
    struct CodexHeadCompletionSession {
        fileprivate let session: CodexSession
        fileprivate let epoch: Int
        fileprivate let providerSessionID: String
        fileprivate let turnID: UUID
    }

    func retainCodexHeadSessionForHistory() -> CodexHeadCompletionSession? {
        guard canArchiveCompletedHeadHistory,
              let app, app.settings.hydraArchivesCodexHeads,
              let head = thread, head.provider == .codex, let info = head.hydra,
              info.kind == .ensembyte, info.origin == .delegated, info.tracksProviderHistory,
              !info.codexHistoryArchived, let ownedID = info.ownedCodexSessionID,
              head.providerSessionID == ownedID, head.parentThreadID != nil,
              let turn = turns.last, turn.status == .completed,
              let codex = session as? CodexSession, codex.isRunning else { return nil }
        return CodexHeadCompletionSession(session: codex, epoch: sessionEpoch, providerSessionID: ownedID, turnID: turn.id)
    }

    private func isCurrentCompletionSession(_ completed: CodexHeadCompletionSession) -> Bool {
        session === completed.session && sessionEpoch == completed.epoch
            && turns.last?.id == completed.turnID
    }

    /// Called from the landing task's defer, including early returns and failed landings.
    /// A restarted or re-steered head owns its own shutdown; this completion cannot stop it.
    func stopCompletedCodexHeadSession(_ completed: CodexHeadCompletionSession) async {
        await waitForProviderHistory()
        // A rewind may have acquired the same idle session as the archive finished.
        // Let it release that session, or clean it up after a failed rewind returns.
        while isCurrentCompletionSession(completed), phase == .idle, isReverting {
            guard (try? await Task.sleep(for: .milliseconds(50))) != nil else { return }
        }
        guard isCurrentCompletionSession(completed), phase == .idle, !isReverting else { return }
        stopSession()
    }

    /// A repeated completion or a settings change must not close a process in the
    /// middle of its already-dispatched archive. With no archive this stays synchronous.
    func stopHeadSessionAfterProviderHistory() {
        guard providerHistoryOperation != nil else {
            stopSession()
            return
        }
        let originalSession = session
        let epoch = sessionEpoch
        let completedTurn = turns.last?.id
        Task {
            await waitForProviderHistory()
            while session === originalSession, sessionEpoch == epoch,
                  turns.last?.id == completedTurn, phase == .idle, isReverting {
                guard (try? await Task.sleep(for: .milliseconds(50))) != nil else { return }
            }
            guard session === originalSession, sessionEpoch == epoch,
                  turns.last?.id == completedTurn, phase == .idle, !isReverting else { return }
            stopSession()
        }
    }

    /// Triggered only by a newly completed head, never by settings changes, startup,
    /// sidebar hiding, or local archive. No historical sweep or automatic retry.
    func archiveCodexHeadHistory(completion: CodexHeadCompletionSession) {
        guard isCurrentCompletionSession(completion),
              thread?.providerSessionID == completion.providerSessionID,
              providerHistoryOperation == nil, canArchiveCompletedHeadHistory,
              let app, app.settings.hydraArchivesCodexHeads,
              let head = thread, head.provider == .codex, let info = head.hydra,
              info.kind == .ensembyte, info.origin == .delegated, info.tracksProviderHistory, info.status == .completed,
              !info.codexHistoryArchived, let ownedID = info.ownedCodexSessionID,
              head.providerSessionID == ownedID, head.parentThreadID != nil,
              let codex = session as? CodexSession, codex.isRunning else { return }
        let epoch = sessionEpoch
        let continuationToken = autoStartedTurnToken
        providerHistoryOperation = Task { [weak self] in
            guard let self else { return }
            defer { providerHistoryOperation = nil }
            do {
                try await codex.archiveHeadHistory(expectedID: ownedID, stillEligible: { [weak self] in
                    guard let self, let current = thread else { return false }
                    return session === codex && sessionEpoch == epoch && canArchiveCompletedHeadHistory
                        && autoStartedTurnToken == continuationToken
                        && app.settings.hydraArchivesCodexHeads && current.provider == .codex
                        && current.providerSessionID == ownedID && current.hydra?.ownedCodexSessionID == ownedID
                        && current.hydra?.status == .completed && !current.isArchived
                }, willArchive: {
                    app.updateHydraHead(threadID) { $0.codexHistoryArchived = true }
                    do {
                        try await app.saveProviderHistoryIntent()
                    } catch {
                        app.updateHydraHead(threadID) { $0.codexHistoryArchived = false }
                        throw error
                    }
                })
                guard thread?.provider == .codex, thread?.providerSessionID == ownedID,
                      thread?.hydra?.ownedCodexSessionID == ownedID else { return }
                app.updateHydraHead(threadID) {
                    $0.codexHistoryArchived = true
                    $0.providerHistoryIssue = nil
                }
                appendNotice(.info, "This head's Codex session history is archived. Its Ensembyte transcript is kept; a follow-up restores the same Codex session.")
            } catch {
                guard thread?.provider == .codex, thread?.providerSessionID == ownedID else { return }
                let message = "Codex history archive was not confirmed: \(error.localizedDescription) No deletion was requested."
                app.updateHydraHead(threadID) { $0.providerHistoryIssue = message }
                appendNotice(.warning, message)
            }
            scheduleSave()
        }
    }

    /// `hasSentPrompts` intentionally counts a head's initial brief elsewhere. History
    /// cleanup must instead use the same user-authored distinction as `sentPrompts`:
    /// neither a Hydra brief nor a head report is a direct user follow-up.
    private var canArchiveCompletedHeadHistory: Bool {
        isQuiescent && sentPrompts.isEmpty
            && followUps.isEmpty && !followUpFlushScheduled
            && !hasWorkingHeads
    }

    func waitForProviderHistory() async {
        while let operation = providerHistoryOperation { await operation.value }
    }

    /// Puts the session's ID on the thread, or holds it back while no message has gone
    /// through the session (`unsentSessionID`). A thread whose conversation the session
    /// picked up takes the ID at once: a provider may hand out a new one for it.
    private func recordSessionID(_ sessionID: String) {
        guard let app, !sessionID.isEmpty else { return }
        sessionIdentity = sessionID
        if app.thread(threadID)?.providerSessionID == nil {
            unsentSessionID = sessionID
        } else {
            app.updateThread(threadID) { $0.providerSessionID = sessionID }
        }
    }

    /// Whether a session that would not resume the thread's conversation starts over
    /// from nothing: only when the provider confirms the conversation is gone.
    private static func startsOver(after error: Error, resuming thread: ChatThread) -> Bool {
        guard thread.providerSessionID != nil else { return false }
        if lostConversation(error) { return true }
        // A rewind anchor is never given up, and neither is a conversation that only hit a
        // passing failure: a new session would drop the history for nothing. Anything else
        // starts over, out loud, since not every agent words a missing session the same way.
        return thread.providerResumeAt == nil && !passingFailure(error)
    }

    /// A failure that says nothing about the conversation itself: the agent was slow, the
    /// network or sign-in failed, or a limit was hit. Retrying the same session is right.
    private static func passingFailure(_ error: Error) -> Bool {
        if error is SessionDeadlineError || error is URLError || error is CancellationError { return true }
        if case ProviderError.notInstalled = error { return true }
        let text = error.localizedDescription.lowercased()
        if UsageLimitSignal.matches(text) || UsageLimitSignal.requiresSignIn(text) { return true }
        return ["timed out", "timeout", "network", "offline", "connection refused", "could not connect",
                "unauthorized", "not authenticated", "sign in", "log in", "login", "401", "403",
                "rate limit", "429", "usage limit", "overloaded"].contains { text.contains($0) }
    }

    /// The provider's word for a conversation it no longer has: Claude Code's "No
    /// conversation found with session ID", Command Code's own line.
    private static func lostConversation(_ error: Error) -> Bool {
        let text = error.localizedDescription
        return text.localizedCaseInsensitiveContains("no conversation found")
            || text.localizedCaseInsensitiveContains("no longer has this conversation")
            || ["thread", "rollout", "session"].contains { subject in
                text.range(of: "\(subject)(?: id)?[^\n.:]{0,120}(?:not found|does not exist)", options: [.regularExpression, .caseInsensitive]) != nil
                    || text.localizedCaseInsensitiveContains("no \(subject) found")
            }
    }

    /// The conversation before the current turn as plain exchanges, for an API session
    /// that starts over: it keeps its history in memory only, so this is how a head
    /// steered on after its session went, or any chat reopened later, still knows what
    /// was said and done. Tool calls stay out; the replies say what they did. Bounded, so
    /// a long thread does not send its whole past with every relaunch.
    private func apiTranscript() -> [TranscriptMessage] {
        // One pass to collect the exchanges, then the runs are joined rather than
        // appended into one another: repeated `+=` on array elements copies the whole
        // reply for every fragment, which is quadratic on fragmented history.
        let exclude = currentTurnID
        var fragments: [(assistant: Bool, text: String)] = []
        fragments.reserveCapacity(entries.count)
        for entry in entries where entry.item.turnID != exclude {
            switch entry.item.content {
            case .user(let message) where !message.text.isEmpty:
                fragments.append((assistant: false, text: message.text))
            case .assistant(let message) where !message.text.isEmpty:
                fragments.append((assistant: true, text: message.text))
            default:
                break
            }
        }
        var transcript: [TranscriptMessage] = []
        transcript.reserveCapacity(fragments.count)
        var index = 0
        while index < fragments.count {
            if !fragments[index].assistant {
                transcript.append(TranscriptMessage(role: .user, text: fragments[index].text))
                index += 1
                continue
            }
            // The status lines a turn streams between its tools read as one reply.
            let runStart = index
            while index < fragments.count, fragments[index].assistant { index += 1 }
            let joined = fragments[runStart..<index].map(\.text).joined(separator: "\n\n")
            transcript.append(TranscriptMessage(role: .assistant, text: joined))
        }
        var kept = Array(transcript.suffix(40))
        var budget = 60_000
        for index in kept.indices.reversed() {
            let length = kept[index].text.count
            if length <= budget {
                budget -= length
            } else if budget > 200 {
                kept[index].text = "…" + String(kept[index].text.suffix(budget))
                budget = 0
            } else {
                kept.removeSubrange(...index)
                break
            }
        }
        return kept
    }

    // MARK: - Controls

    func interrupt() {
        guard phase != .idle else { return }
        let turnID = currentTurnID
        interruptWatchdog?.cancel()
        interruptWatchdog = nil
        // Nothing has been sent yet: the provider has no turn of its own to stop, and
        // asking it would do nothing at all, leaving the watchdog to kill a session that
        // is only just starting. The turn ends here instead, and the message it was about
        // to send never goes.
        if phase == .starting {
            currentTurnID = nil
            Task { await finishTurn(status: .interrupted, turnID: turnID) }
            return
        }
        Task {
            guard currentTurnID == turnID, turnID != nil else { return }
            if let session {
                await session.interrupt()
            } else {
                await finishTurn(status: .interrupted, turnID: turnID)
            }
        }
        interruptWatchdog = Task { [weak self] in
            try? await Task.sleep(for: .seconds(8))
            guard let self, !Task.isCancelled, self.currentTurnID == turnID, turnID != nil else { return }
            self.releaseSession(stop: true)
            await self.finishTurn(status: .interrupted)
        }
    }

    var canResumePausedTurn: Bool {
        guard phase == .idle,
              !isResumingPausedTurn,
              !hasWorkingHeads,
              !hasHandoffDraft,
              messageEdit == nil,
              !isReverting,
              !isRecoveringProviderTurn,
              !isContinuingStoppedThread,
              !isLoadingHistory,
              !historyWriteBlocked,
              !lastTurnHitLimit,
              continuationCheckpoint?.state != .waiting,
              continuationCheckpoint?.approvedHandoff == nil,
              let thread = app?.thread(threadID),
              !thread.isArchived,
              thread.hydra?.graphTaskID == nil,
              let lastTurn = turns.last,
              lastTurn.status == .interrupted else {
            return false
        }
        return hasResumablePausedTurnContent(for: lastTurn)
    }

    func resumePausedTurn() {
        guard !isDictating,
              canResumePausedTurn,
              let app,
              let thread = app.thread(threadID),
              let lastTurn = turns.last,
              let snapshot = pausedTurnResumeSnapshot(for: lastTurn) else { return }
        let secrets = app.providers.accounts.accounts(for: thread.provider).compactMap(\.home)
            + (thread.providerSessionID.map { [$0] } ?? [])
        guard let plan = PausedTurnResumeBuilder.build(from: snapshot, excluding: secrets) else { return }
        if !plan.isSyntheticResume {
            let trimmed = plan.providerPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
            if handleLocalCommand(trimmed) { return }
            if dispatchSentHead(text: trimmed, attachments: plan.attachments) { return }
        }
        isResumingPausedTurn = true
        Task { [weak self] in
            guard let self else { return }
            defer { self.isResumingPausedTurn = false }
            await self.startTurn(
                text: plan.displayText,
                attachments: plan.attachments,
                explicitGraphFollowUp: true,
                providerPromptOverride: plan.isSyntheticResume ? plan.providerPrompt : nil,
                isPausedResume: plan.isSyntheticResume
            )
        }
    }

    private func trailingInterruptedChain() -> [TurnRecord] {
        var chain: [TurnRecord] = []
        for turn in turns.reversed() {
            guard turn.status == .interrupted else { break }
            chain.append(turn)
        }
        chain.reverse()
        return chain
    }

    private func tailEntries(for chain: [TurnRecord]) -> [TimelineEntry] {
        guard let firstTurn = chain.first else { return [] }
        let chainIDs = Set(chain.map(\.id))
        let cutoff = firstTurn.startedAt
        var reversedMatches: [TimelineEntry] = []
        for entry in entries.reversed() {
            if let turnID = entry.turnID {
                if chainIDs.contains(turnID) {
                    reversedMatches.append(entry)
                } else {
                    break
                }
            } else if entry.item.date < cutoff {
                break
            }
        }
        reversedMatches.reverse()
        return reversedMatches
    }

    private func hasResumablePausedTurnContent(for _: TurnRecord) -> Bool {
        let chain = trailingInterruptedChain()
        guard !chain.isEmpty else { return false }
        if chain.count > 1 || holdsFollowUpsForRecovery { return true }
        let chainIDs = Set(chain.map(\.id))
        let cutoff = chain[0].startedAt
        for entry in entries.reversed() {
            if let turnID = entry.turnID {
                guard chainIDs.contains(turnID) else { break }
                switch entry.item.content {
                case .user(let message):
                    if !message.isFromHydra, !message.isHydraBrief, message.isPausedResume != true,
                       !message.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !message.attachments.isEmpty {
                        return true
                    }
                case .assistant(let message):
                    if !message.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return true }
                case .tool, .todos, .plan, .artifact:
                    return true
                case .reasoning, .notice, .turnEnd:
                    break
                }
            } else if entry.item.date < cutoff {
                break
            }
        }
        for entry in entries.reversed() {
            if case .user(let message) = entry.item.content,
               !message.isFromHydra, !message.isHydraBrief, message.isPausedResume != true,
               !message.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !message.attachments.isEmpty {
                return true
            }
        }
        return false
    }

    private func pausedTurnResumeSnapshot(for latestTurn: TurnRecord) -> PausedTurnResumeSnapshot? {
        let chain = trailingInterruptedChain()
        guard !chain.isEmpty else { return nil }
        let chainEntries = tailEntries(for: chain)

        var originalPrompt = ""
        var originalAttachments: [Attachment] = []
        for entry in chainEntries.reversed() {
            guard case .user(let message) = entry.item.content,
                  !message.isFromHydra, !message.isHydraBrief, message.isPausedResume != true else { continue }
            originalPrompt = message.text
            originalAttachments = message.attachments
            break
        }
        if originalPrompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, originalAttachments.isEmpty {
            for entry in entries.reversed() {
                guard case .user(let message) = entry.item.content,
                      !message.isFromHydra, !message.isHydraBrief, message.isPausedResume != true else { continue }
                originalPrompt = message.text
                originalAttachments = message.attachments
                break
            }
        }

        let projectRoot = thread.flatMap { current in
            app?.project(current.projectID).map { current.worktreePath ?? $0.path }
        }

        var completedTools: [String] = []
        var latestTurnTools: [(status: ToolCall.Status, title: String)] = []
        var partialAssistantTail: String?
        var completedTodos: [String] = []
        var pendingTodos: [String] = []
        var touchedSet = Set<String>()
        var touchedPaths: [String] = []
        var hasProviderWork = false

        func recordPath(_ rawPath: String) {
            let resolved = projectRoot.flatMap { TouchedPaths.relative(rawPath, root: $0) } ?? rawPath
            guard !resolved.isEmpty, touchedSet.insert(resolved).inserted else { return }
            touchedPaths.append(resolved)
        }

        for turn in chain {
            let paths = turn.touchedPaths ?? []
            for path in paths { recordPath(path) }
            if !paths.isEmpty { hasProviderWork = true }
        }

        for entry in chainEntries {
            switch entry.item.content {
            case .assistant(let message):
                let trimmed = message.text.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    partialAssistantTail = trimmed
                    hasProviderWork = true
                }
            case .tool(let call):
                hasProviderWork = true
                let label = call.detail.map { "\($0.isEmpty ? call.title : "\(call.title) (\($0))")" } ?? call.title
                if call.status == .completed {
                    completedTools.append(label)
                }
                if entry.turnID == latestTurn.id {
                    latestTurnTools.append((call.status, label))
                }
                for edit in call.edits { recordPath(edit.path) }
            case .todos(let list):
                hasProviderWork = true
                completedTodos = list.items.filter { $0.status == .done }.map(\.text)
                pendingTodos = list.items.filter { $0.status != .done }.map(\.text)
            case .plan, .artifact:
                hasProviderWork = true
            case .user, .reasoning, .notice, .turnEnd:
                break
            }
        }

        var interruptedTools: [String] = []
        let lastCompletedIndex = latestTurnTools.lastIndex(where: { $0.status == .completed })
        for (offset, tool) in latestTurnTools.enumerated() {
            if tool.status == .running || (tool.status == .failed && (lastCompletedIndex.map { offset > $0 } ?? true)) {
                interruptedTools.append(tool.title)
            }
        }

        let hasPriorCompletedTurn = turns.contains { $0.status == .completed }
        let hasSession = thread?.providerSessionID != nil
        let wasDispatched = chain.contains { $0.dispatchedToProvider == true || $0.providerTurnID != nil }
        let crashInterrupted = holdsFollowUpsForRecovery
        let interruptedBeforeStart = !hasProviderWork && !crashInterrupted && chain.count == 1 && !wasDispatched
        let hasProgress = hasProviderWork || chain.count > 1 || wasDispatched || crashInterrupted || (hasPriorCompletedTurn && !interruptedBeforeStart)

        return PausedTurnResumeSnapshot(
            originalPrompt: originalPrompt,
            originalAttachments: originalAttachments,
            hasProviderSession: hasSession,
            hasPriorProgress: hasProgress,
            interruptedBeforeStart: interruptedBeforeStart,
            partialAssistantTail: partialAssistantTail,
            completedTools: completedTools,
            interruptedTools: interruptedTools,
            touchedPaths: touchedPaths,
            completedTodos: completedTodos,
            pendingTodos: pendingTodos
        )
    }

    func resolve(_ request: ApprovalRequest, option: ApprovalRequest.Option) {
        guard let turnID = currentTurnID, let session, session.isRunning, let thread else { return }
        if let saved = providerInterruption(for: turnID)?.session {
            guard let directory = providerWorkspace(for: thread),
                  saved == ProviderInterruption.Session(thread: thread, directory: directory, sessionID: sessionIdentity)
            else { return }
        }
        let generation = sessionEpoch
        guard requests.consume(request, option: option, owner: .init(generation: generation, turnID: turnID)) else { return }
        if request.kind == .plan, let itemID = request.toolItemID,
           let entry = entryIndex[itemID], case .plan(var plan) = entry.item.content {
            plan.state = option.role == .approve ? .accepted : .dismissed
            entry.item.content = .plan(plan)
            saveRevision += 1
            scheduleSave()
        }
        let reportDelivery = answerDeliveryHandler()
        session.resolveApproval(request.id, optionID: option.id) { [weak self] delivered in
            guard let self, sessionEpoch == generation, currentTurnID == turnID else { return }
            if delivered { removeSavedProviderApproval(request.id, from: turnID) }
            reportDelivery(delivered)
        }
    }

    func answer(_ request: QuestionRequest, answers: [String: [String]]) {
        guard requests.consume(request) else { return }
        let delivered = answerDeliveryHandler()
        guard let session else { delivered(false); return }
        session.answerQuestion(request.id, answers: answers, delivered: delivered)
    }

    private func answerDeliveryHandler() -> @MainActor (Bool) -> Void {
        let name = thread?.provider.displayName ?? "the provider"
        return { [weak self] delivered in
            guard !delivered else { return }
            self?.appendNotice(.warning, "Your answer didn't reach \(name): its session had already closed. Send a message to carry on.")
        }
    }

    func compact() {
        guard phase == .idle else { return }
        guard let session, session.isRunning else {
            appendNotice(.info, "Nothing to compact yet.")
            return
        }
        appendNotice(.info, "Compacting context.")
        Task {
            do {
                try await session.compact()
                // Compaction replaces the session's history with a summary, and the
                // fallback prefix went with it: the next turn carries the policy again,
                // and the forwarded context along with it.
                antiSlopFallbackSent = false
                continuationDelivery.reset()
            } catch {
                appendNotice(.warning, error.localizedDescription)
            }
        }
    }

    /// What restoring the files to before a turn would touch: the whole checkout against
    /// the turn's checkpoint. A `git add` of the checkout into a scratch index plus a
    /// numstat, hundreds of milliseconds on a big repository, so the message editor asks
    /// for it from the pencil's hover and again on the click, and both get one run.
    /// Kept while the thread's files stay as the last turn left them (`diffRevision`) and
    /// for ten seconds, so edits made outside the app are picked up soon after.
    func revertPreview(for turnID: UUID) -> Task<RevertPreview, Error> {
        if let entry = revertPreviews[turnID], entry.revision == diffRevision, entry.startedAt.duration(to: .now) < .seconds(10) {
            return entry.task
        }
        let revision = diffRevision
        let task = Task { [weak self] () throws -> RevertPreview in
            guard let self else { throw ProviderError.notRunning }
            let result: Result<RevertPreview, Error>
            do { result = .success(try await self.previewRevert(to: turnID)) } catch { result = .failure(error) }
            if self.revertPreviews[turnID]?.revision == revision { self.revertPreviews[turnID]?.result = result }
            return try result.get()
        }
        // Previews of files as they were before the last turn are stale for every message.
        revertPreviews = revertPreviews.filter { $0.value.revision == revision }
        revertPreviews[turnID] = RevertPreviewEntry(revision: revision, startedAt: .now, task: task, result: nil)
        return task
    }

    /// The preview already in hand for a turn, if a hover fetched it: the editor opens on
    /// it at once instead of on a spinner.
    func cachedRevertPreview(for turnID: UUID) -> Result<RevertPreview, Error>? {
        guard let entry = revertPreviews[turnID], entry.revision == diffRevision,
              entry.startedAt.duration(to: .now) < .seconds(10) else { return nil }
        return entry.result
    }

    private struct RevertPreviewEntry {
        let revision: Int
        let startedAt: ContinuousClock.Instant
        let task: Task<RevertPreview, Error>
        var result: Result<RevertPreview, Error>?
    }

    /// Bounded by the thread's turns: only entries of the current revision are kept.
    @ObservationIgnored private var revertPreviews: [UUID: RevertPreviewEntry] = [:]

    /// The files this thread's agent changed from a turn on, as undoing them would find them.
    /// Only the paths its tools and shell commands touched are looked at, so work done in the
    /// same checkout by other threads or by hand never shows up here, let alone gets undone.
    private func previewRevert(to turnID: UUID) async throws -> RevertPreview {
        guard let app, let thread, let project = app.project(thread.projectID),
              let index = turns.firstIndex(where: { $0.id == turnID }), let base = turns[index].baseCheckpoint else {
            throw ProviderError.failed("No file checkpoint is available for this message. You can still keep the file changes.")
        }
        let removed = turns[index...]
        let paths = Set(removed.flatMap { $0.touchedPaths ?? [] }).sorted()
        let end = removed.compactMap(\.endCheckpoint).last
        return try await Git(thread.worktreePath ?? project.path).previewRestore(base: base, end: end, paths: paths)
    }

    /// Edits a sent message: the conversation rewinds to before its turn, the files it and
    /// everything after it changed are put back when asked, and the edited message goes out
    /// from there. Whatever was in the composer stays there. A rewind that fails throws and
    /// leaves the conversation as it was. Rewound but with the files not restored, the edit
    /// waits in the composer beside the notice instead of going out against the wrong tree.
    func resend(_ turnID: UUID, text: String, attachments: [Attachment], restoreFiles: Bool) async throws {
        await ensureLoaded()
        guard case .direct = limitSendRoute, !hasHandoffDraft else {
            throw ProviderError.failed("Continue on an available account before editing and resending this message.")
        }
        let restored = try await revert(to: turnID, restoreFiles: restoreFiles)
        let edited = ComposerDraft(text: text, attachments: attachments)
        guard restored else {
            draft = edited
            return
        }
        let kept = draft
        draft = edited
        send()
        draft = kept
    }

    /// Rewinds the conversation to before a turn, optionally restoring the files it changed.
    /// Throws, with the conversation untouched, when it cannot; returns whether the files
    /// were restored as asked, a failure there being reported in the thread.
    @discardableResult
    func revert(to turnID: UUID, restoreFiles: Bool) async throws -> Bool {
        // Rewind restores/resumes and mutates the provider's same history. Acquire its
        // idle turn only after a prior archive has finished, just as a new send does.
        await waitForProviderHistory()
        guard phase == .idle, !isReverting else { throw ProviderError.failed("Wait for the running turn to finish first.") }
        guard !isDictating else { throw ProviderError.failed("Stop or cancel dictation before editing or rewinding a message.") }
        guard let app, let thread = app.thread(threadID), let project = app.project(thread.projectID),
              let index = turns.firstIndex(where: { $0.id == turnID }) else {
            throw ProviderError.failed("This message is no longer in the thread.")
        }
        guard app.runningEnsembyteHeads(of: threadID) == 0 else {
            throw ProviderError.failed("Stop the running agents before reverting this conversation.")
        }
        let removed = Array(turns[index...])
        let directory = thread.worktreePath ?? project.path

        isReverting = true
        defer { isReverting = false }
        if restoreFiles {
            guard let base = removed.first?.baseCheckpoint else {
                throw ProviderError.failed("This turn has no file checkpoint. Choose to keep the file changes instead.")
            }
            _ = try await Git(directory).output(["rev-parse", "--verify", base])
        }
        switch thread.provider {
        case .codex:
            if let targetID = removed.lazy.compactMap(\.providerTurnID).first {
                guard thread.providerSessionID != nil,
                      let codex = try await ensureSession(directory: directory, allowNewSession: false) as? CodexSession else {
                    throw ProviderError.failed("The original Codex conversation is unavailable.")
                }
                let sessionID = try await codex.rollback(from: targetID)
                app.updateThread(threadID) { $0.providerSessionID = sessionID }
            } else if thread.providerSessionID != nil || removed.contains(where: { $0.status != .failed }) {
                throw ProviderError.failed("The selected message has no Codex turn ID, so its history cannot be safely reverted.")
            }
            stopSession()
        case .copilot:
            guard thread.providerSessionID != nil,
                  let copilot = try await ensureSession(directory: directory, allowNewSession: false) as? CopilotSession else {
                throw ProviderError.failed("The original Copilot conversation is unavailable.")
            }
            try await copilot.rollback(turns: removed.count)
            stopSession()
        case .claude:
            releaseSession(stop: true)
            if index == 0 {
                stopSession()
                app.updateThread(threadID) {
                    $0.providerSessionID = nil
                    $0.providerResumeAt = nil
                }
            } else {
                guard thread.providerSessionID != nil, let anchor = turns[index - 1].providerAnchor else {
                    throw ProviderError.failed("Claude has no resume point before this message. The conversation was kept.")
                }
                stopSession()
                app.updateThread(threadID) { $0.providerResumeAt = anchor }
            }
        case .omp:
            if index == 0 {
                // Nothing before the first message to go back to: the conversation starts over.
                releaseSession(stop: true)
                app.updateThread(threadID) { $0.providerSessionID = nil }
            } else {
                guard thread.providerSessionID != nil,
                      let omp = try await ensureSession(directory: directory, allowNewSession: false) as? OmpSession else {
                    throw ProviderError.failed("The original omp conversation is unavailable.")
                }
                // omp forks a new session file holding what came before; the thread goes on in it.
                let file = try await omp.rollback(removing: removed.map(userText(of:)))
                app.updateThread(threadID) { $0.providerSessionID = file }
                stopSession()
            }
        default:
            // A provider that cannot rewind a conversation of its own starts a new one:
            // the files, the timeline and the draft are put back all the same, and the
            // next turn opens from the shortened history rather than the one that was
            // reverted away.
            releaseSession(stop: true)
            app.updateThread(threadID) {
                $0.providerSessionID = nil
                $0.providerResumeAt = nil
            }
        }

        var fileError: String?
        if restoreFiles, let base = removed.first?.baseCheckpoint {
            do {
                // Only what this thread changed and nothing has changed since goes back.
                let preview = try await previewRevert(to: turnID)
                try await Git(directory).restore(preview.restorable.map(\.path), from: base)
            } catch {
                fileError = "Conversation reverted, but files could not be restored: \(error.localizedDescription)"
            }
        }

        let removedIDs = Set(removed.map(\.id))
        entries.removeAll { entry in
            guard let turn = entry.item.turnID else { return false }
            return removedIDs.contains(turn)
        }
        entryIndex = Dictionary(uniqueKeysWithValues: entries.map { ($0.id, $0) })
        turns.removeSubrange(index...)
        // A head's paths list is what the turn in flight has changed; the turn they
        // belonged to is gone.
        hydraCurrentTurnTouchedPaths = []
        // The thread's status is its last remaining turn's, or none: with every turn gone
        // it is unused again, so a new thread reuses it and ⌘W deletes it.
        app.updateThread(threadID) { $0.lastStatus = turns.last?.status }
        saveRevision += 1
        usage = nil
        if let fileError { appendNotice(.error, fileError) }
        diffSelection = nil
        diffRevision += 1
        scheduleSave()
        return fileError == nil
    }

    /// The files this thread's agent changed across every turn, or nil when it changed none.
    private(set) var changeStats: FileChangeSummary?

    @ObservationIgnored private var changeStatsRevision: Int?

    /// Runs once per diff revision: showing the thread again (switching threads, reopening the
    /// window) reuses what the last run found instead of running git and the parser again.
    func refreshChangeStats() async {
        let revision = diffRevision
        guard changeStatsRevision != revision else { return }
        let files = await parsedDiff(selection: nil)
        guard revision == diffRevision else { return }
        let stats = files.isEmpty ? nil : FileChangeSummary(files: files)
        if stats != changeStats { changeStats = stats }
        changeStatsRevision = revision
    }

    /// Parsed patches shared by the changes tab, the diff panel and the historical file
    /// cards. A finished turn's diff is fixed by its checkpoints and reported edits, so it is
    /// kept by turn for the runtime's life (a revert takes the turn, and its entry, away);
    /// the whole thread's and a running turn's move with the revision and go with it.
    /// Concurrent callers share one run.
    @ObservationIgnored private var turnDiffs = RecentCache<UUID, Task<[DiffFile], Never>>(limit: 64)
    @ObservationIgnored private var revisionDiffs = RecentCache<String, Task<[DiffFile], Never>>(limit: 4)
    @ObservationIgnored private var repositoryRootLookup: (directory: URL, id: UUID, task: Task<URL, Never>)?

    private func repositoryRoot(for git: Git) -> Task<URL, Never> {
        if let lookup = repositoryRootLookup, lookup.directory == git.directory { return lookup.task }
        let id = UUID()
        let task = Task { [weak self] in
            var repository = git.directory
            if let prefix = try? await git.output(["rev-parse", "--show-prefix"]) {
                for _ in prefix.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: "/") {
                    repository.deleteLastPathComponent()
                }
            }
            if let self, repositoryRootLookup?.id == id { repositoryRootLookup = nil }
            return repository
        }
        repositoryRootLookup = (git.directory, id, task)
        return task
    }

    /// A finished turn's diff outlives revisions; anything else is keyed by the revision.
    private func fixedTurn(_ selection: UUID?) -> UUID? {
        guard let selection, let turn = turns.first(where: { $0.id == selection }), turn.status != .running else { return nil }
        return selection
    }

    private func cachedDiff(selection: UUID?) -> Task<[DiffFile], Never>? {
        if let turn = fixedTurn(selection) { return turnDiffs.value(for: turn) }
        return revisionDiffs.value(for: selection?.uuidString ?? "all")
    }

    private func cacheDiff(_ task: Task<[DiffFile], Never>, selection: UUID?) {
        if let turn = fixedTurn(selection) {
            turnDiffs.insert(task, for: turn)
        } else {
            revisionDiffs.insert(task, for: selection?.uuidString ?? "all")
        }
    }

    func hasCachedDiff(selection: UUID?) -> Bool {
        cachedDiff(selection: selection) != nil
    }

    func turnsWithChanges() -> [TurnRecord] {
        var edited: Set<UUID> = []
        for entry in entries {
            guard let id = entry.turnID, case .tool(let call) = entry.item.content, !call.edits.isEmpty else { continue }
            edited.insert(id)
        }
        return turns.filter { $0.endCheckpoint != nil || $0.providerDiff != nil || $0.touchedPaths?.isEmpty == false || edited.contains($0.id) }
    }

    /// Reverts changes made to a specific file back to the base checkpoint or HEAD.
    func revertFile(path: String) async throws {
        guard let app, let thread = app.thread(threadID), let project = app.project(thread.projectID) else { return }
        let root = thread.worktreePath ?? project.path
        let git = Git(root)
        let baseRef: String = {
            if let selection = diffSelection, let turn = turns.first(where: { $0.id == selection }), let base = turn.baseCheckpoint {
                return base
            }
            if let firstBase = turns.first(where: { $0.baseCheckpoint != nil })?.baseCheckpoint {
                return firstBase
            }
            return "HEAD"
        }()
        try await git.restore([path], from: baseRef)
        turnDiffs = RecentCache<UUID, Task<[DiffFile], Never>>(limit: 64)
        diffRevision += 1
    }

    /// Reverts changes made to multiple files.
    func revertAllFiles(paths: [String]) async throws {
        guard !paths.isEmpty, let app, let thread = app.thread(threadID), let project = app.project(thread.projectID) else { return }
        let root = thread.worktreePath ?? project.path
        let git = Git(root)
        let baseRef: String = {
            if let selection = diffSelection, let turn = turns.first(where: { $0.id == selection }), let base = turn.baseCheckpoint {
                return base
            }
            if let firstBase = turns.first(where: { $0.baseCheckpoint != nil })?.baseCheckpoint {
                return firstBase
            }
            return "HEAD"
        }()
        try await git.restore(paths, from: baseRef)
        turnDiffs = RecentCache<UUID, Task<[DiffFile], Never>>(limit: 64)
        diffRevision += 1
    }

    func parsedDiff(selection: UUID?, providerFiles: [DiffFile]? = nil) async -> [DiffFile] {
        if let task = cachedDiff(selection: selection) { return await task.value }
        guard let app, let thread = app.thread(threadID), let project = app.project(thread.projectID) else { return [] }
        let root = thread.worktreePath ?? project.path
        let git = Git(root)
        let repository = repositoryRoot(for: git)
        let selectedTurns = selection.map { id in turns.filter { $0.id == id } } ?? turns
        guard !selectedTurns.isEmpty else { return [] }
        let selectedIDs = Set(selectedTurns.map(\.id))
        // The agent's writes to its own notes and settings, a scratch file in /tmp, a
        // stray write into a head's copy: none of it is the chat's work, and a memory
        // note it saved showed on the turn's card as "Edited 1 file" in a chat that had
        // changed nothing. A file in another sidebar project is work, and stays.
        let projectRoots = app.projects.map(\.path)
        let edits = entries.flatMap { entry -> [FileEdit] in
            guard let id = entry.turnID, selectedIDs.contains(id), case .tool(let call) = entry.item.content else { return [] }
            return call.edits.filter { Self.isProjectFile($0.path, root: root, projects: projectRoots) }
        }
        // Only the files this chat's turns reported count. A turn without a record (one cut off
        // by a crash) contributes nothing rather than lifting the filter: the snapshot spans the
        // whole checkout and would otherwise show every merge and other thread's work since the
        // chat began.
        let touched = Set(selectedTurns.flatMap { $0.touchedPaths ?? [] }.map { TouchedPaths.normalize($0, root: root) })
        var span: (first: String, last: String)?
        if let ended = selectedTurns.lastIndex(where: { $0.endCheckpoint != nil }),
           let first = selectedTurns[...ended].first(where: { $0.baseCheckpoint != nil })?.baseCheckpoint,
           let last = selectedTurns[ended].endCheckpoint {
            span = (first, last)
        }
        let task = Task { () -> [DiffFile] in
            let repositoryPath = await repository.value.path
            let providerPatch = providerFiles == nil ? selectedTurns.compactMap(\.providerDiff).joined(separator: "\n") : ""
            let reported = providerFiles ?? DiffParser.parse(providerPatch)
            let paths = Set((Array(touched) + reported.flatMap { [$0.path] + ($0.oldPath.map { [$0] } ?? []) } + edits.map(\.path)).compactMap { path -> String? in
                guard !path.isEmpty else { return nil }
                let absolute = URL(fileURLWithPath: path, relativeTo: URL(fileURLWithPath: root, isDirectory: true)).standardizedFileURL.path
                return TouchedPaths.relative(absolute, root: repositoryPath)
            })
            var snapshot: String?
            // The paths are the repository's, and git reads a pathspec against the folder it
            // runs in: a project inside a larger repository asks for the whole diff instead.
            let atTop = URL(fileURLWithPath: repositoryPath).resolvingSymlinksInPath().standardizedFileURL.path
                == URL(fileURLWithPath: root).resolvingSymlinksInPath().standardizedFileURL.path
            if let span { snapshot = try? await git.diff(from: span.first, to: span.last, paths: paths.isEmpty || !atTop ? nil : paths.sorted()) }
            return await Self.resolveDiff(repositoryRoot: repository.value.path, snapshot: snapshot, providerPatch: providerPatch, providerFiles: providerFiles, edits: edits, touched: touched, root: root)
        }
        cacheDiff(task, selection: selection)
        return await task.value
    }

    /// Whether a path an agent reported editing lies in the chat's checkout or in another
    /// sidebar project: the files a turn's card and diff can speak for.
    private static func isProjectFile(_ path: String, root: String, projects: [String]) -> Bool {
        TouchedPaths.relative(path, root: root) != nil || projects.contains { TouchedPaths.relative(path, root: $0) != nil }
    }

    @concurrent
    private nonisolated static func resolveDiff(repositoryRoot: String, snapshot: String?, providerPatch: String, providerFiles: [DiffFile]?, edits: [FileEdit], touched: Set<String>, root: String) async -> [DiffFile] {
        TurnDiff.merge(snapshot: snapshot.map { DiffParser.parse($0) }, providerPatch: providerPatch, edits: edits, touched: touched, root: root, repositoryRoot: repositoryRoot, providerFiles: providerFiles)
    }

    @concurrent
    private nonisolated static func parseDiff(_ patch: String) async -> [DiffFile] {
        DiffParser.parse(patch)
    }

    /// Only the session observed last is listened to: one observed before it may still
    /// speak as it closes, and nothing it says reaches the thread.
    func observe(_ provider: any ProviderSession) {
        provider.onEvent = sessionCoordinator.observe { [weak self] event in
            self?.handle(event)
        }
    }

    /// Lets a session go: from here on it drives nothing, whatever it still has to say as
    /// it closes. Its handler is cleared a turn of the loop later, because a session that
    /// is ending usually says so from inside that very handler.
    private func releaseSession(stop: Bool) {
        flushDeltas(scheduleSave: false)
        backgroundTasks = []
        opensTurnAfterFinish = false
        deferredBackgroundTurnEvents.removeAll()
        sessionSignature = nil
        sessionIdentity = nil
        requiredSessionID = nil
        unsentSessionID = nil
        // A new session has a new history: whatever the fallback prefix did in the old
        // one, it has to go out again, and a forwarded context needs a new session to
        // land in. Reset before any early return, so a session that was never made still
        // leaves the next one to deliver both.
        antiSlopFallbackSent = false
        continuationDelivery.reset()
        requests.clear()
        sessionCoordinator.release(stop: stop)
    }

    private func waitForReplacedSessions() async throws {
        try await sessionCoordinator.waitForReplacedSessions()
    }

    private var holdsFollowUpsForRecovery: Bool {
        guard let turnID = turns.last?.id else { return false }
        return crashInterruptedTurnIDs.contains(turnID)
            || providerInterruption(for: turnID)?.isCrashRecovery == true
            || (turns.last?.status == .interrupted && thread?.lastStatus == .running)
    }

    var interruptedProviderTurnID: UUID? {
        guard !isLoadingHistory, let latest = turns.last, latest.status == .interrupted,
              holdsFollowUpsForRecovery else { return nil }
        return latest.id
    }

    private func providerWorkspace(for thread: ChatThread) -> String? {
        guard let project = app?.project(thread.projectID) else { return nil }
        let url = URL(fileURLWithPath: thread.worktreePath ?? project.path).resolvingSymlinksInPath()
        guard (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else { return nil }
        return url.path
    }

    private var providerRecoverySession: ProviderInterruption.Session? {
        guard persistenceEnabled, !historyWriteBlocked, phase == .idle, !isReverting, let thread, !thread.isArchived,
              thread.hydra?.codexHistoryArchived != true, let id = interruptedProviderTurnID,
              turns.last?.providerTurnID?.isEmpty == false,
              let evidence = providerInterruption(for: id), let saved = evidence.session,
              turns.last?.providerInterruption == nil || evidence.process != nil,
              saved.provider == .codex, saved.accountID != nil, saved.principal != nil,
              let workspace = providerWorkspace(for: thread),
              saved.matches(thread, directory: workspace, allowingMissingBinding: turns.last?.providerInterruption != nil)
        else { return nil }
        return saved
    }

    var canRecoverProviderTurn: Bool { !isRecoveringProviderTurn && providerRecoverySession != nil }

    func recoveredProviderApprovals(for turnID: UUID) -> [SavedProviderApproval] {
        guard currentTurnID != turnID else { return [] }
        return providerInterruption(for: turnID)?.approvals ?? []
    }

    var recoveredProviderApprovals: [SavedProviderApproval] {
        RuntimeSavedProviderRequests.recoveredApprovals(
            turns: turns, excluding: currentTurnID, legacy: thread?.providerInterruptions
        )
    }

    @discardableResult
    private func checkpointProviderTurn(_ turnID: UUID, directory: String) -> ProviderInterruption {
        var interruption = providerInterruption(for: turnID) ?? ProviderInterruption()
        guard interruption.session == nil, let thread, let sessionIdentity, !sessionIdentity.isEmpty else {
            return interruption
        }
        let workspace = URL(fileURLWithPath: directory).resolvingSymlinksInPath().path
        interruption.session = .init(thread: thread, directory: workspace, sessionID: sessionIdentity)
        interruption.process = session?.processFingerprint
        setProviderInterruption(interruption, for: turnID)
        return interruption
    }

    private func providerInterruption(for id: UUID) -> ProviderInterruption? {
        turns.last(where: { $0.id == id })?.providerInterruption ?? thread?.providerInterruptions?[id]
    }

    private func setProviderInterruption(_ interruption: ProviderInterruption?, for id: UUID) {
        guard interruption != nil || providerInterruption(for: id) != nil else { return }
        var value = interruption ?? ProviderInterruption()
        value.approvals = value.approvals.map(\.safeForTurn)
        guard turns.last(where: { $0.id == id })?.providerInterruption != value else { return }
        updateTurn(id) { $0.providerInterruption = value }
    }

    private func removeSavedProviderApproval(_ requestID: String, from turnID: UUID) {
        guard let interruption = RuntimeSavedProviderRequests.removing(
            requestID, from: providerInterruption(for: turnID)
        ) else { return }
        setProviderInterruption(interruption, for: turnID)
        saveNow()
    }

    @discardableResult
    func recoverInterruptedProviderTurn() async -> Bool {
        guard !isRecoveringProviderTurn, let target = providerRecoverySession, let app,
              let turnID = interruptedProviderTurnID, let upstreamTurnID = turns.last?.providerTurnID else { return false }
        isRecoveringProviderTurn = true
        providerRecoveryMessage = nil
        defer { isRecoveringProviderTurn = false }

        let fingerprint = providerInterruption(for: turnID)?.process
        if StdioProcess.inspect(fingerprint) == .matches {
            providerRecoveryMessage = "The original provider process is still running. Check again after it exits."
            return false
        }
        do {
            let candidate = try await ensureSession(directory: target.directory, allowNewSession: false, recovery: target)
            let generation = sessionEpoch
            defer {
                if session === candidate, sessionEpoch == generation { releaseSession(stop: true) }
            }
            guard let codex = candidate as? CodexSession, sessionIdentity == target.sessionID else {
                throw CancellationError()
            }
            let observation = try await sessionCoordinator.readInterruptedTurn(
                using: candidate, generation: generation, turnID: upstreamTurnID
            )
            let principal = await currentPrincipal(codex)
            guard !Task.isCancelled, session === candidate, sessionEpoch == generation, candidate.isRunning,
                  sessionIdentity == target.sessionID, providerRecoverySession == target,
                  interruptedProviderTurnID == turnID, turns.last?.providerTurnID == upstreamTurnID,
                  let accountID = target.accountID, let account = app.providers.accounts.account(accountID),
                  account.provider == target.provider, app.providers.isLiveAccount(account),
                  app.providers.accountState(accountID).auth != .signedOut, principal == target.principal else {
                throw CancellationError()
            }
            guard let observation, observation.status == .completed else {
                providerRecoveryMessage = "Codex could not confirm that this turn completed."
                return false
            }
            guard applyRecoveredCompletion(observation, turnID: turnID) else {
                providerRecoveryMessage = "Ensembyte could not save the recovered turn."
                return false
            }
            app.updateThread(threadID) {
                $0.lastStatus = .completed
                if $0.providerSessionID == nil { $0.providerSessionID = target.sessionID }
                if $0.providerAccountID == nil { $0.providerAccountID = target.accountID }
                if $0.providerAccountPrincipal == nil { $0.providerAccountPrincipal = target.principal }
            }
            if let previous = continuationCheckpoint, let owner = continuationOwner {
                var checkpoint = previous
                if checkpoint.complete(continuationTurnID: turnID, expectedOwner: owner) {
                    _ = await writeContinuation(checkpoint, replacing: previous)
                }
            }
            saveNow()
            return true
        } catch is CancellationError {
            providerRecoveryMessage = "The conversation changed during recovery. Review the saved turn before trying again."
        } catch {
            providerRecoveryMessage = error.localizedDescription
        }
        return false
    }

    private func applyRecoveredCompletion(_ result: ProviderTurnObservation, turnID: UUID) -> Bool {
        updateTurn(turnID) { $0.status = .completed }
        let endIndex = entries.lastIndex(where: { $0.turnID == turnID && $0.kind == .turnEnd })
        let endEntry = endIndex.map { entries[$0] }
        let originalEnd = endEntry?.item
        if let endIndex, case .turnEnd(var summary) = entries[endIndex].item.content {
            summary.status = .completed
            entries[endIndex].item.content = .turnEnd(summary)
        }
        let insertion = endIndex ?? entries.endIndex
        let turnEntries = entries[..<insertion].filter { $0.turnID == turnID }
        let lastTool = turnEntries.lastIndex(where: { $0.kind == .tool })
        let hasReply = turnEntries.enumerated().contains { offset, entry in
            entry.kind == .assistant && (lastTool.map { offset > $0 } ?? true)
        }
        var recoveredItems = [TimelineItem(turnID: turnID, content: .notice(Notice(level: .info, message: "Recovered how the last turn ended from Codex.")))]
        if !hasReply, let text = result.lastAgentMessage, !text.trimmed.isEmpty {
            recoveredItems.append(TimelineItem(turnID: turnID, content: .assistant(AssistantMessage(text: TextCleanup.withoutEmDashes(text)))))
        }
        let recoveredEntries = recoveredItems.map { TimelineEntry($0) }
        for entry in recoveredEntries { entryIndex[entry.id] = entry }
        entries.insert(contentsOf: recoveredEntries, at: insertion)
        if commitProviderSnapshot() { return true }
        entries.removeSubrange(insertion..<(insertion + recoveredEntries.count))
        for entry in recoveredEntries { entryIndex[entry.id] = nil }
        if let originalEnd { endEntry?.item = originalEnd }
        updateTurn(turnID) { $0.status = .interrupted }
        return false
    }

    func stopSession() {
        releaseSession(stop: true)
        // The session's own end is dropped with it (see `releaseSession`), so a turn cut
        // off here is closed by hand: left running, the thread showed the working line
        // for good once reopened, Return queued instead of sending, a head's lead heard
        // nothing until the budget fired. `finishTurn` saves what the turn had.
        guard phase != .idle else { return }
        // A turn cut off here has events its save timer has not written yet, and the timer
        // may not outlive the runtime.
        saveNow()
        // Nothing is left to end the turn, so it ends here, as interrupted. It leaves
        // `currentTurnID` first, the way a stop during a start does, so a message still on
        // its way to the session never goes.
        let turnID = currentTurnID
        currentTurnID = nil
        Task { await finishTurn(status: .interrupted, turnID: turnID) }
    }

    // MARK: - Events

    /// Opens the turn Claude started by itself while `finishTurn` was finalizing the one
    /// before, and hands it the events that waited. Returns whether there was one.
    private func replayBackgroundTurn() -> Bool {
        guard opensTurnAfterFinish else { return false }
        opensTurnAfterFinish = false
        let events = deferredBackgroundTurnEvents
        deferredBackgroundTurnEvents.removeAll()
        terminalGate.reset()
        closingTurnID = nil
        for event in events { handle(event) }
        return true
    }

    private func openBackgroundTurn() {
        rehearseTurn(nil)
        // A voice call hands its work to Codex as a turn of its own; the call is the reason.
        if isVoiceOrchestrator { return }
        let name = thread?.provider.displayName ?? "The agent"
        appendNotice(.info, "\(name) picked the work back up after a background task finished.")
    }

    /// A replacement session can reuse an item ID from a turn already in the local transcript.
    private func transcriptID(for providerID: String) -> String {
        guard !handoffVisitedAccountIDs.isEmpty, let turnID = turnIDForNewRows,
              let existing = entryIndex[providerID], existing.turnID != turnID else { return providerID }
        return "\(turnID.uuidString)/\(providerID)"
    }

    private func handle(_ event: ProviderEvent) {
        if opensTurnAfterFinish {
            deferredBackgroundTurnEvents.append(event)
            return
        }
        switch event {
        case .sessionReady(let sessionID):
            if isStartingSession {
                if !sessionID.isEmpty { sessionIdentity = sessionID }
            } else if let requiredSessionID, sessionID != requiredSessionID {
                stopSession()
                appendNotice(.error, "The provider changed the original conversation’s session ID.")
            } else {
                recordSessionID(sessionID)
            }
        case .turnStarted(let providerTurnID):
            if terminalGate.isPreparingTerminalWork(for: currentTurnID) {
                opensTurnAfterFinish = true
                deferredBackgroundTurnEvents.append(event)
                return
            }
            if currentTurnID == nil { openBackgroundTurn() }
            phase = .running
            if let currentTurnID {
                if let thread, let directory = providerWorkspace(for: thread) {
                    checkpointProviderTurn(currentTurnID, directory: directory)
                }
                updateTurn(currentTurnID) {
                    $0.dispatchedToProvider = true
                    if let providerTurnID, $0.providerTurnID == nil { $0.providerTurnID = providerTurnID }
                }
                if providerTurnID != nil, let unsentSessionID {
                    self.unsentSessionID = nil
                    app?.updateThread(threadID) { $0.providerSessionID = unsentSessionID }
                }
            }
            saveNow()
        case .backgroundTasks(let descriptions):
            backgroundTasks = descriptions
        case .messageDelta(let id, let text):
            queueDelta(transcriptID(for: id), .message, text)
        case .messageCompleted(let id, let text):
            flushDeltas()
            completeMessage(transcriptID(for: id), text: text)
        case .reasoningDelta(let id, let text):
            queueDelta(transcriptID(for: id), .reasoning, text)
        case .reasoningCompleted(let id, let text):
            flushDeltas()
            completeReasoning(transcriptID(for: id), text: text)
        case .toolStarted(let providerID, let call):
            let id = transcriptID(for: providerID)
            flushDeltas()
            upsertTool(id, call)
            if call.kind == .command { watchCommand(id, call) }
        case .toolOutput(let id, let text):
            queueDelta(transcriptID(for: id), .toolOutput, text)
        case .toolUpdated(let providerID, let update):
            let id = transcriptID(for: providerID)
            flushDeltas()
            applyToolUpdate(id, update)
            if let entry = entryIndex[id], case .tool(let call) = entry.item.content,
               call.kind == .command, call.status != .running {
                settleCommand(id)
            }
        case .planDelta(let id, let text):
            queueDelta(transcriptID(for: id), .plan, text)
        case .planCompleted(let id, let markdown):
            flushDeltas()
            completePlan(transcriptID(for: id), markdown: markdown)
        case .todos(let steps):
            upsertTodos(steps)
        case .artifact(let artifact):
            upsertArtifact(artifact)
        case .approval(var request):
            guard phase == .running, let turnID = currentTurnID, session?.isRunning == true else { break }
            if let itemID = request.toolItemID { request.toolItemID = transcriptID(for: itemID) }
            let interruption = RuntimeSavedProviderRequests.recording(request, in: providerInterruption(for: turnID))
            setProviderInterruption(interruption, for: turnID)
            if persistenceEnabled, !commitProviderSnapshot() {
                appendNotice(.error, "Ensembyte could not save the pending approval.")
                stopSession()
                break
            }
            requests.publish(request, owner: .init(generation: sessionEpoch, turnID: turnID))
            if request.kind == .plan {
                planApprovalAnnouncedTurnID = turnID
            }
            app?.threadNeedsAttention(threadID)
        case .question(let request):
            requests.publish(request)
            app?.threadNeedsAttention(threadID)
        case .requestResolved(let id):
            requests.remove(id)
            if let currentTurnID { removeSavedProviderApproval(id, from: currentTurnID) }
        case .usage(let usage):
            self.usage = usage
            saveRevision += 1
            // The turn just spent from the account, so the balance read before it is stale.
            if let provider = thread?.provider {
                app?.providers.invalidateCredits(provider)
                app?.providers.invalidatePlanLimits(provider)
            }
        case .diff(let diff):
            if currentTurnID != nil { currentProviderDiff = diff }
        case .notice(let notice):
            if let limit = notice.limit, limit.threadID == threadID,
               let checkpoint = continuationCheckpoint, checkpoint.id == limit.checkpointID,
               checkpoint.state == .waiting, checkpoint.sourceTurnID == turns.last?.id {
                append(TimelineItem(turnID: checkpoint.sourceTurnID, content: .notice(notice)))
                scheduleSave()
            } else {
                appendNotice(notice.level, notice.message)
            }
        case .usageLimit(let resetsAt):
            if hydraAllowsAutomaticContinuation {
                app?.autoContinue.noteLimit(threadID, resetsAt: resetsAt)
            } else if thread?.hydra?.batchID != nil, currentTurnID != nil {
                hydraGraphHeadLifecycle.recordProviderLimit()
            }
        case .modeChanged(let mode):
            app?.updateThread(threadID) { $0.interactionMode = mode }
        case .models(let list, _):
            if let provider = thread?.provider { app?.providers.updateCatalog(list, for: provider) }
        case .commands(let list):
            if let app, let thread, let project = app.project(thread.projectID) {
                app.providers.updateCommands(list, for: thread.provider, directory: thread.worktreePath ?? project.path)
            }
        case .title(let title):
            // Provider titles are only a fallback; they must not replace the one Ensembyte writes.
            guard turns.count <= 1, let app, let thread, !thread.hasCustomTitle,
                  app.textEngine(preferring: thread.provider) == nil else { break }
            app.updateThread(threadID) { $0.title = TextCleanup.withoutEmDashes(title) }
        case .assistantMessageID(let anchor):
            if currentTurnID != nil { currentProviderAnchor = anchor }
        case .turnCompleted(let status, let error, let identity):
            guard let turnID = currentTurnID, finishingTurnID == nil,
                  RuntimeTerminalGate.matchesCompletion(identity, active: turnID,
                      providerTurnID: turns.first(where: { $0.id == turnID })?.providerTurnID,
                      isRunning: phase == .running), terminalGate.reserveDelivery(turnID) else { break }
            flushDeltas()
            if let error, finishTurnUpdatingCLI(error, status: status, turnID: turnID) { break }
            if let error {
                if status == .failed { observeAccountFailure(error) }
                appendNotice(.error, error)
            }
            Task { await finishTurn(status: status, turnID: turnID) }
            if status == .completed { requestProviderTitle() }
        case .exited(let error):
            backgroundTasks = []
            flushDeltas()
            // A session that exits while it starts is reported by its `start()` throwing:
            // `ensureSession` starts over where it can, and otherwise the turn ends with
            // that error. Letting the session go here broke the start-over, which needs
            // the session it replaces still in place, and failed the turn before it.
            if isStartingSession { break }
            releaseSession(stop: false)
            if let turnID = currentTurnID, terminalGate.reserveDelivery(turnID) {
                let name = thread?.provider.displayName ?? "The agent"
                if let error, finishTurnUpdatingCLI(error, status: .failed, turnID: turnID) { break }
                if let error { observeAccountFailure(error) }
                appendNotice(.error, error ?? "\(name) stopped unexpectedly.")
                Task { await finishTurn(status: .failed, turnID: turnID) }
            }
        case .tokenSpend(let spend):
            // A provider sub-agent's spend is not this thread's own, as before. Hydra heads
            // never come from there: every head is a thread of its own, with its own spend.
            if spend.agentID == nil { recordTokenSpend(spend) }
        case .agentStarted, .agentEvent, .agentProgress, .agentFinished:
            // A provider's own sub-agent stays a tool row of its spawning call, Hydra on or
            // off: heads are Ensembyte-run threads, never mirrored from inside a session.
            break
        }
    }

    /// A model newer than the installed CLI fails with the CLI's own "version X or newer
    /// is required". That is not left to the user: the turn ends, the CLI runs its own
    /// updater, and the message goes out again on the new version. Returns whether the
    /// error was taken that way; the caller then neither posts it nor ends the turn.
    private func finishTurnUpdatingCLI(_ error: String, status: TurnStatus, turnID: UUID?) -> Bool {
        guard let turnID, let provider = thread?.provider, ProviderRegistry.updatesOwnCLI(provider),
              continuationCheckpoint?.state != .claimed(continuationTurnID: turnID),
              ProviderRegistry.needsNewerCLI(error) else { return false }
        // Part of the turn, so the resend's rewind takes it away with the failed attempt.
        appendNotice(.info, "This model needs a newer \(provider.displayName). Updating it, then sending your message again.")
        Task { [weak self] in
            guard let self else { return }
            await finishTurn(status: status, turnID: turnID)
            guard phase == .idle, turns.last?.id == turnID, turns.last?.status == status else { return }
            await resendAfterCLIUpdate(turnID, provider: provider, error: error)
        }
        return true
    }

    /// What the user wrote in a turn, as the timeline holds it.
    private func userText(of turn: TurnRecord) -> String {
        guard let itemID = turn.userItemID, let entry = entryIndex[itemID], case .user(let message) = entry.item.content else { return "" }
        return message.text
    }

    /// omp never names a conversation by itself over RPC, so once the first turn is done it is
    /// asked to, with `/rename`, and the title it sends back is the thread's (see the `.title`
    /// case). Only when no Claude or Codex writes the titles: those are the app's own, and a
    /// model call that would be thrown away is not made.
    private func requestProviderTitle() {
        guard turns.count == 1, let app, let thread, thread.provider == .omp, !thread.hasCustomTitle,
              app.textEngine(preferring: .omp) == nil, let omp = session as? OmpSession else { return }
        Task { await omp.requestTitle() }
    }

    private func resendAfterCLIUpdate(_ turnID: UUID, provider: ProviderKind, error: String) async {
        guard let app else { return }
        let command = "\(provider.executableName) update"
        await app.providers.updateCLIIfDue(provider, force: true)
        let installedVersion = await app.providers.installedCLIVersion(provider)
        guard phase == .idle, turns.last?.id == turnID, thread?.provider == provider else { return }
        guard let version = installedVersion, cliResendVersions[provider] != version else {
            appendNotice(.error, "\(error)\n\nEnsembyte could not bring \(provider.displayName) up to date. Run `\(command)` in Terminal, then send the message again.")
            return
        }
        cliResendVersions[provider] = version
        guard let turn = turns.last, turn.id == turnID, let itemID = turn.userItemID,
              let entry = entryIndex[itemID], case .user(let message) = entry.item.content, !message.isFromHydra else {
            appendNotice(.error, "\(error)\n\n\(provider.displayName) is up to date now (\(version)). Send the message again.")
            return
        }
        releaseSession(stop: true)
        do {
            try await resend(turnID, text: message.text, attachments: message.attachments, restoreFiles: false)
        } catch {
            appendNotice(.error, "\(provider.displayName) is up to date now (\(version)), but the message could not be sent again: \(error.localizedDescription) Send it again.")
        }
    }

    private func recordTokenSpend(_ spend: TokenSpend) {
        guard spend.totalTokens > 0,
              let index = turns.lastIndex(where: { $0.id == currentTurnID }) ?? (thread?.hydra?.kind == .native ? turns.indices.last : nil) else { return }
        var amounts = turns[index].tokenSpends ?? []
        if let source = amounts.firstIndex(where: { $0.provider == spend.provider && $0.model == spend.model && $0.agentID == spend.agentID }) {
            amounts[source].merge(spend)
        } else {
            amounts.append(spend)
        }
        turns[index].tokenSpends = amounts
        if thread?.hydra?.kind == .ensembyte { hydraTokens += spend.totalTokens }
        saveRevision += 1
        scheduleSave()
    }

    /// Closes the running turn. `turnID` names the turn when the caller has already taken
    /// it out of `currentTurnID`, as a stop during the start of a turn does, so that the
    /// message on its way can no longer be sent.
    private func finishTurn(status: TurnStatus, turnID explicitTurnID: UUID? = nil) async {
        guard let turnID = explicitTurnID ?? currentTurnID else {
            guard finishingTurnID == nil else { return }
            phase = .idle
            turnStartedAt = nil
            drainPendingSend()
            return
        }
        guard let turn = turns.first(where: { $0.id == turnID }),
              terminalGate.claim(turnID, active: currentTurnID, storedStatus: turn.status) else { return }
        defer { terminalGate.release(turnID) }

        interruptWatchdog?.cancel()
        interruptWatchdog = nil
        headBudget?.cancel()
        headBudget = nil
        for id in Array(commandTrees.keys) + Array(foreignCommandBases.keys) { settleCommand(id) }
        // A finished turn waits for its diffs; a stopped or failed one gives them three
        // seconds and lets the rest land on their own, so Stop never hangs on git.
        closingTurnID = turnID
        defer { closingTurnID = nil }
        let settles = Array(commandSettles.values)
        commandSettles.removeAll()
        if status == .completed {
            for task in settles { await task.value }
        } else {
            await withTaskGroup(of: Void.self) { group in
                group.addTask { for task in settles { await task.value } }
                group.addTask { try? await Task.sleep(for: .seconds(3)) }
                await group.next()
                group.cancelAll()
            }
        }
        // কখনও ক্রেডিটের কারণটি শুধু নোটিশে থাকে, শেষে আসে সাধারণ ত্রুটি।
        let workspaceDenied = status == .failed && limitNotices(for: turn).workspaceDepleted
        if workspaceDenied && hydraAllowsAutomaticContinuation {
            app?.autoContinue.noteLimit(threadID, resetsAt: nil, workspaceDepleted: true)
        }
        if workspaceDenied, let pendingSend {
            followUps.insert(pendingSend, at: 0)
            self.pendingSend = nil
            saveRevision += 1
        }
        currentTurnID = nil
        flushDeltas()
        requests.clear()
        // One pass over the turn's rows: they are closed, and the files their tools
        // reported are collected for the summary below rather than scanned for again.
        var reportedEdits: [FileEdit] = []
        for entry in entries where entry.item.turnID == turnID {
            endStreaming(entry)
            guard case .tool(var call) = entry.item.content else { continue }
            if call.status == .running {
                call.finish(status == .completed ? .completed : .failed)
                entry.item.content = .tool(call)
                saveRevision += 1
            }
            reportedEdits.append(contentsOf: call.edits)
        }
        let providerDiff = currentProviderDiff
        let providerAnchor = currentProviderAnchor
        currentProviderDiff = nil
        currentProviderAnchor = nil
        updateTurn(turnID) {
            $0.status = status
            $0.completedAt = .now
            if let providerDiff { $0.providerDiff = providerDiff }
            if let providerAnchor { $0.providerAnchor = providerAnchor }
        }
        if let saved = providerInterruption(for: turnID), !saved.approvals.isEmpty {
            setProviderInterruption(ProviderInterruption(approvals: saved.approvals), for: turnID)
        } else {
            setProviderInterruption(nil, for: turnID)
        }
        settleTodos(status, turnID: turnID)
        if let previous = continuationCheckpoint, let owner = continuationOwner {
            var checkpoint = previous
            if checkpoint.complete(continuationTurnID: turnID, expectedOwner: owner, status: status) {
                _ = await writeContinuation(checkpoint, replacing: previous)
            }
        }
        if let providerAnchor, thread?.providerResumeAt != nil {
            app?.updateThread(threadID) { $0.providerResumeAt = providerAnchor }
        }

        let providerPatch = providerDiff ?? turns.first(where: { $0.id == turnID })?.providerDiff ?? ""
        // Parsed off the main actor, and only once: a turn's patch can be large, and
        // this lands exactly as the reply appears.
        let providerFiles = providerPatch.isEmpty ? [] : await Self.parseDiff(providerPatch)
        if let app, let thread = app.thread(threadID), let project = app.project(thread.projectID) {
            let root = thread.worktreePath ?? project.path
            let git = Git(root)
            var endCheckpoint: String?
            if turn.baseCheckpoint != nil {
                let ref = Git.checkpointRef(thread: threadID, turn: turn.index, phase: "end")
                if (try? await git.captureCheckpoint(ref)) != nil { endCheckpoint = ref }
            }
            // Only files this thread's agent edited count, never edits made elsewhere in
            // the repository meanwhile. A path outside the checkout is no part of the turn:
            // the agent writes to its own notes and settings too, and git cannot stage a
            // file it does not hold.
            var touched = Set<String>()
            for edit in reportedEdits {
                if let path = TouchedPaths.relative(edit.path, root: root) { touched.insert(path) }
            }
            // The provider's own repository diff is no part of a turn's record, because
            // it spans every file that changed in the checkout while the turn ran, another
            // chat's work included, and one such file was once merged out under a chat that
            // had changed nothing; a change of the turn that no edit reported is caught by
            // the merge's checkout sweep instead.
            let touchedPaths = touched.sorted()
            // One write of `turns`: every write re-evaluates the timeline body.
            updateTurn(turnID) {
                if let endCheckpoint { $0.endCheckpoint = endCheckpoint }
                $0.touchedPaths = touchedPaths
            }
            // The turn is done touching: the live set is folded in so it holds the turn's
            // finished paths for any head that asks afterwards what this turn changed
            // (see `hydraCurrentTurnTouchedPaths`). It is cleared in `startTurn`,
            // `install` and `revert`, not here.
            hydraCurrentTurnTouchedPaths.formUnion(touched)
        }
        diffRevision += 1
        let changes = FileChangeSummary(files: await parsedDiff(selection: turnID, providerFiles: providerFiles))

        let summary = TurnSummary(
            turnID: turnID,
            status: status,
            duration: Date.now.timeIntervalSince(turn.startedAt),
            filesChanged: changes.files.count,
            additions: changes.additions,
            deletions: changes.deletions,
            changes: changes
        )
        append(TimelineItem(turnID: turnID, content: .turnEnd(summary)))
        phase = .idle
        turnStartedAt = nil
        // The turn's own events shared one save every few seconds; whatever they left is
        // written here, so a finished turn is always on disk.
        saveNow()
        guard thread?.isArchived != true else {
            headBudgetSpent = false
            let continues = replayBackgroundTurn()
            app?.turnFinished(threadID, status: status, continues: continues)
            return
        }
        // The Return-while-running message jumps the queue: it goes right away
        // and anything queued waits for it. A reply that ends in a delegation block
        // sends the heads out instead, and their reports come back as a message of
        // their own; the lead is free meanwhile, so the next queued prompt starts on
        // it at once rather than waiting out the heads, and the reports follow that
        // turn. Either way the app hears whether a next turn is on its way, so
        // "finished" only sounds when nothing is.
        var continues: Bool
        if replayBackgroundTurn() {
            continues = true
        } else if pendingSend != nil {
            continues = drainPendingSend()
        } else if status == .completed, case let delegation = spawnDelegatedHeads(for: turnID), delegation != .none {
            continues = true
            if delegation == .headsOut { _ = drainFollowUps(after: status) }
        } else if status == .completed, flushHydraReports() {
            continues = true
        } else {
            // A turn that failed or was stopped with a block in its reply: the block leaves
            // the reply and a note says no heads went out, rather than the raw block
            // sitting there as if something were coming.
            if status != .completed { dropDelegationBlock(for: turnID, status: status) }
            if workspaceDenied || (status == .failed && app?.autoContinue.shouldInterceptFailedTurnForLimit(threadID) == true) {
                continues = false
            } else {
                continues = drainFollowUps(after: status)
            }
        }
        if legacyDelegationStream?.turnID == turnID {
            if status == .completed { finishLegacyDelegationStream(for: turnID) }
            else { dropDelegationBlock(for: turnID, status: status) }
        }
        // Reports that came in while this turn ran are heard whatever became of it. Only a
        // turn the user stopped is left alone, as their queued messages are: they are in
        // charge of the chat then, and the reports go out with their next word.
        if !continues, status != .interrupted, flushHydraReports() { continues = true }
        // Heads still out will report, and the lead will work again: the job is not
        // finished until it has heard from all of them.
        if !continues, status == .completed, let app,
           !hydraGraphs.isEmpty || app.runningEnsembyteHeads(of: threadID) > 0 { continues = true }
        // A head stopped for its budget writes its report as its next turn, so its lead
        // hears what it managed rather than only that it was stopped.
        if headBudgetSpent {
            headBudgetSpent = false
            if status == .interrupted, thread?.hydra?.kind == .ensembyte {
                let isGraphHead = thread?.hydra?.graphTaskID != nil
                if isGraphHead { hydraGraphHeadLifecycle.recordBudgetInterruption() }
                headReportsNext = true
                // This turn starts on its own (see autoStartedTurnToken).
                autoStartedTurnToken &+= 1
                Task {
                    await startTurn(text: HydraBudget.finalNote, attachments: [], hydraTimeoutReport: isGraphHead)
                }
                continues = true
            }
        }
        app?.turnFinished(threadID, status: status, continues: continues)
        // The job is done: the lead has answered, every head is back and nothing is
        // waiting. With the setting on, the work goes out and lands by itself, whether
        // heads took part or the lead did it all; a job that changed no file is let be.
        // A merge while any head is still at work would commit its half-done files and
        // then, the head having finished before the next turn began, never come back for
        // the rest.
        if !continues, status == .completed,
           hydraPendingReports.isEmpty, hydraBatches.isEmpty, hydraWaiting.isEmpty,
           let app, let thread, app.hydraIsOn(thread), app.settings.hydraAutoMerge,
           app.runningHydraHeads(of: threadID) == 0 {
            Task { await app.autoMergeHydraWork(of: threadID) }
        }
    }

    /// Sends the message captured by Return while a turn ran, once the stop
    /// lands. Runs for any finish status: if the turn completed on its own in
    /// the meantime, the message still goes right away. Returns whether a turn starts.
    @discardableResult
    private func drainPendingSend() -> Bool {
        guard phase == .idle, let pending = pendingSend else { return false }
        pendingSend = nil
        let text = pending.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty || !pending.attachments.isEmpty else {
            scheduleSave()
            return false
        }
        if handleLocalCommand(text) { return false }
        Task { await startTurn(text: pending.text, attachments: pending.attachments, explicitGraphFollowUp: true) }
        return true
    }

    // MARK: - Hydra

    /// An idle provider may still have a report or a user message waiting to run.
    /// Those continuations must finish before its files take part in a merge.
    var isReadyForHydraMerge: Bool {
        isQuiescent && turns.last?.status == .completed && !hasWorkingHeads
    }

    var persistedHydraGoal: HydraGoalCheckpoint? { hydraGoalJournal.snapshot }
    var hydraGoalJournalFailure: String? { hydraGoalJournal.failure }
    var hydraGoalAllowsPublication: Bool {
        guard persistenceEnabled, hydraGoalJournal.isLoaded, hydraGoalJournal.failure == nil,
              hydraGraphAdmission == nil else { return false }
        guard let goal = persistedHydraGoal else { return true }
        return goal.isComplete && !goal.isPaused
    }

    @discardableResult
    func loadHydraGoal() async -> Bool {
        guard persistenceEnabled else { return false }
        return await hydraGoalJournal.load()
    }

    func beginHydraGoalPublication(operationID: UUID, goalID: UUID,
                                   evidence: HydraCandidateVerification.Evidence, sourceBranch: String) async -> Bool {
        let candidate = evidence.candidate
        guard hydraGoalAllowsPublication, persistedHydraGoal?.id == goalID,
              evidence.permits(candidate: candidate, policy: evidence.policy),
              let records = Self.hydraCandidateVerificationRecords(evidence) else { return false }
        return await hydraGoalJournal.update(goalID: goalID) {
            for record in records where !$0.verification.contains(record) {
                guard $0.recordVerification(record) else { return false }
            }
            return $0.beginPublication(operationID: operationID, projectID: candidate.projectID,
                                       candidateCommit: candidate.commit, remote: candidate.remote,
                                       sourceBranch: sourceBranch, targetBranch: candidate.targetBranch,
                                       remoteWriteAuthorized: false, at: .now)
        }
    }

    func hydraGoalPublicationIsAuthorized(_ operationID: UUID, goalID: UUID) -> Bool {
        guard persistenceEnabled, !hydraGraphStopRequested, hydraGoalJournalFailure == nil,
              let goal = persistedHydraGoal, goal.id == goalID, !goal.requiresRecovery,
              !goal.isPaused, !goal.isCancelled else { return false }
        return goal.publications.contains { $0.operation.id == operationID && $0.outcome == .inProgress }
    }

    func installHydraPublicationLaunchGate(
        _ gate: HydraPublicationLaunchGate, operationID: UUID? = nil, goalID: UUID? = nil
    ) -> Bool {
        let authorized: Bool
        if let operationID, let goalID {
            authorized = hydraGoalPublicationIsAuthorized(operationID, goalID: goalID)
        } else {
            authorized = operationID == nil && goalID == nil && hydraGoalAllowsPublication && !hydraGraphStopRequested
        }
        guard hydraPublicationLaunchGate == nil, authorized,
              app?.settings.registerHydraPublication(gate) == true else { return false }
        hydraPublicationLaunchGate = gate
        return true
    }

    func removeHydraPublicationLaunchGate(_ gate: HydraPublicationLaunchGate) {
        guard hydraPublicationLaunchGate === gate else { return }
        gate.revoke()
        app?.settings.unregisterHydraPublication(gate)
        hydraPublicationLaunchGate = nil
    }

    func recordHydraGoalPublicationMayLaunch(operationID: UUID) async -> Bool {
        guard let goalID = persistedHydraGoal?.id, hydraGoalPublicationIsAuthorized(operationID, goalID: goalID)
        else { return false }
        return await hydraGoalJournal.update(goalID: goalID) { $0.recordPublicationMayLaunch(operationID: operationID) }
    }

    func recordHydraGoalPublicationRequest(operationID: UUID, requestURL: URL) async -> Bool {
        guard let goalID = persistedHydraGoal?.id else { return false }
        return await hydraGoalJournal.update(goalID: goalID) {
            $0.recordPublicationRequest(operationID: operationID, requestURL: requestURL)
        }
    }

    func finishHydraGoalPublication(operationID: UUID, mergeCommit: String?) async -> Bool {
        guard let goalID = persistedHydraGoal?.id else { return false }
        return await hydraGoalJournal.update(goalID: goalID) {
            $0.finishPublication(operationID: operationID, mergeCommit: mergeCommit, at: .now)
        }
    }

    func finishHydraGoalPublicationWithoutRemoteEffect(operationID: UUID) async -> Bool {
        await finishHydraGoalPublication(operationID: operationID, mergeCommit: nil)
    }

    func markHydraGoalPublicationUncertain(operationID: UUID) async -> Bool {
        guard let goalID = persistedHydraGoal?.id else { return false }
        return await hydraGoalJournal.update(goalID: goalID) { $0.markPublicationUncertain(operationID: operationID) }
    }

    /// The auto-merge has landed these turns' work: the next merge starts from what came
    /// after them, rather than offering the same files again.
    func markHydraMerged(_ turnIDs: [UUID]) {
        let ids = Set(turnIDs)
        var changed = false
        for index in turns.indices where ids.contains(turns[index].id) && !turns[index].hydraMerged {
            turns[index].hydraMerged = true
            changed = true
        }
        guard changed else { return }
        saveRevision += 1
        saveNow()
    }

    /// The turns whose work has not been merged yet, oldest first.
    var hydraUnmergedTurns: [TurnRecord] {
        turns.filter { !$0.hydraMerged }
    }

    /// The auto-merge's latest outcome for this thread, kept for the lead's next message.
    func recordHydraMerge(_ record: HydraMergeRecord) {
        hydraMerges.append(record)
        if hydraMerges.count > 20 { hydraMerges.removeFirst(hydraMerges.count - 20) }
        saveRevision += 1
        saveNow()
    }

    /// How many distinct files the finished, unmerged turns of this thread touched.
    var hydraUnmergedFileCount: Int {
        Set(hydraUnmergedTurns.filter { $0.status != .running }.flatMap { $0.touchedPaths ?? [] }).count
    }

    /// The head a tool row in this timeline sent out, if any.
    func hydraHead(forTool toolID: String) -> UUID? {
        hydraToolHeads[toolID]
    }

    /// Captures-only mapping of a tool row to its head thread.
    func rehearseHydraHead(toolID: String, headID: UUID) {
        hydraToolHeads[toolID] = headID
    }

    /// The app finished a head of this lead's (see `AppModel.finishHydraHead`): an older
    /// version's native head has its tool row completed; a Ensembyte-run head's report goes
    /// to the lead, once its
    /// batch is complete. A head reporting again (steered on from the panel) replaces
    /// any report of its own still waiting.
    func hydraHeadFinished(
        _ headID: UUID, info: HydraHeadInfo, status: HydraHeadInfo.Status, summary: String?,
        landing: HydraLanding? = nil, copyPath: String? = nil, retryPreparation: Bool = false,
        graphStopReason: HydraGoalCheckpoint.StopReason? = nil
    ) {
        switch info.kind {
        case .native:
            guard let toolID = info.toolUseID, let entry = entryIndex[toolID], case .tool(let call) = entry.item.content, call.status == .running else { return }
            let outcome: ToolCall.Status = status == .completed ? .completed : .failed
            applyToolUpdate(toolID, ToolUpdate(output: summary, status: outcome))
            // A head back with the lead idle and a prompt still queued (steered
            // behind the team while the lead sat idle) lets the lead take it now
            // rather than holding it until some later turn ends.
            flushFollowUpsIfIdle()
        case .ensembyte:
            if let batchID = info.batchID, info.graphTaskID != nil {
                Task { [weak self] in
                    guard let self else { return }
                    guard let recordedStatus = await self.persistHydraGraphCompletion(
                        headID: headID, batchID: batchID, info: info, status: status, landing: landing,
                        retryPreparation: retryPreparation, stopReason: graphStopReason
                    ) else { return }
                    self.deliverHydraHeadReport(
                        headID, info: info, status: recordedStatus, summary: summary, landing: landing, copyPath: copyPath
                    )
                }
                return
            }
            deliverHydraHeadReport(headID, info: info, status: status, summary: summary, landing: landing, copyPath: copyPath)
        }
    }

    func resolveHydraGoalPublication(operationID: UUID, mergeCommit: String) async -> Bool {
        guard let goalID = persistedHydraGoal?.id else { return false }
        return await hydraGoalJournal.update(goalID: goalID) {
            $0.resolvePublicationRecovery(operationID: operationID, observedMergeCommit: mergeCommit, at: .now)
        }
    }

    func resolveHydraGoalPublicationWithoutMerge(operationID: UUID) async -> Bool {
        guard let goalID = persistedHydraGoal?.id else { return false }
        return await hydraGoalJournal.update(goalID: goalID) {
            $0.resolvePublicationWithoutMerge(operationID: operationID, at: .now)
        }
    }

    func recordHydraCandidateVerification(_ evidence: HydraCandidateVerification.Evidence, goalID: UUID) async -> Bool {
        guard let records = Self.hydraCandidateVerificationRecords(evidence), !records.isEmpty else { return false }
        return await hydraGoalJournal.update(goalID: goalID) {
            for record in records where !$0.verification.contains(record) {
                guard $0.recordVerification(record) else { return false }
            }
            return true
        }
    }

    private static func hydraCandidateVerificationRecords(
        _ evidence: HydraCandidateVerification.Evidence
    ) -> [HydraGoalCheckpoint.VerificationEvidence]? {
        try? evidence.results.enumerated().map { index, result in
            try .init(candidateCommit: evidence.candidate.commit, command: "\(index + 1). \(result.command.name)",
                      exitCode: Int(result.exitCode), recordedAt: evidence.recordedAt, candidate: evidence.candidate)
        }
    }

    private func persistHydraGraphCompletion(
        headID: UUID, batchID: UUID, info: HydraHeadInfo, status: HydraHeadInfo.Status, landing: HydraLanding?,
        retryPreparation: Bool, stopReason: HydraGoalCheckpoint.StopReason?
    ) async -> HydraHeadInfo.Status? {
        guard let index = hydraGraphs.firstIndex(where: { $0.id == batchID }),
              let attempt = hydraGraphs[index].graph.attempt(for: headID) else { return nil }
        let elapsed = info.executionStartedAt.flatMap { start in
            info.executionFinishedAt.map { max(0, $0.timeIntervalSince(start)) }
        }
        let tokens = info.tokens > 0 ? info.tokens : nil
        let measurements: HydraTaskScheduler.Measurements? = elapsed != nil || tokens != nil
            ? .init(elapsed: elapsed, tokens: tokens) : nil
        let result: HydraGoalCheckpoint.TaskResult
        switch status {
        case .running: return nil
        case .stopped: result = .interrupted(stopReason ?? .cancelled)
        case .failed: result = retryPreparation ? .failedBeforeProvider : .failed
        case .completed:
            if let landing, landing.settledCleanly {
                if landing.isEmpty {
                    result = .succeeded(.verifiedNoChanges)
                } else if let tree = persistedHydraGoal?.tasks.first(where: { $0.id == attempt.taskID })?.attempts.last?.binding.resultTree {
                    result = .succeeded(.applied(tree: tree))
                } else {
                    result = .failed
                }
            } else {
                result = .failed
            }
        }
        let saved = await hydraGoalJournal.update(goalID: batchID) {
            $0.finishTask(attempt.taskID, attemptID: attempt.operationID, result: result, measurements: measurements, at: .now)
        }
        guard saved else {
            appendHydraNote(hydraGoalJournalFailure ?? "The Hydra task outcome could not be checkpointed. Its worktree remains available.")
            return nil
        }
        var retryAt: Date?
        if retryPreparation, !hydraGraphStopRequested {
            let retrySaved = await hydraGoalJournal.update(goalID: batchID) {
                guard !$0.isPaused else { return false }
                return $0.retryTask(attempt.taskID)
            }
            if retrySaved { retryAt = .now.addingTimeInterval(2) }
        }
        guard let index = hydraGraphs.firstIndex(where: { $0.id == batchID }) else { return nil }
        let recordedStatus: HydraHeadInfo.Status = result == .failed ? .failed : status
        guard hydraGraphs[index].graph.finish(
            headID, status: recordedStatus, landing: landing, measurements: measurements, retryAt: retryAt
        ) else { return nil }
        settleHydraGraphs()
        return recordedStatus
    }

    private func deliverHydraHeadReport(
        _ headID: UUID, info: HydraHeadInfo, status: HydraHeadInfo.Status, summary: String?,
        landing: HydraLanding?, copyPath: String?
    ) {
        let report = HydraReport(
            headIndex: info.index, task: info.task, origin: info.origin, status: status, text: summary ?? "",
            landing: landing, copyPath: copyPath, elapsed: Date.now.timeIntervalSince(info.startedAt), toolCalls: info.toolCalls
        )
        hydraPendingReports.removeAll { $0.headIndex == info.index }
        if let batchID = info.batchID, hydraBatches[batchID] != nil {
            hydraBatches[batchID]?.pending.remove(headID)
            hydraBatches[batchID]?.reports.removeAll { $0.headIndex == info.index }
            hydraBatches[batchID]?.reports.append(report)
        } else {
            hydraPendingReports.append(report)
        }
        spawnWaitingHeads()
        dispatchQueuedFollowUps()
        settleBatches()
        if phase == .idle, thread?.lastStatus != .interrupted { flushHydraReports() }
        flushFollowUpsIfIdle()
    }

    /// A batch with every head back and nothing left to send out hands its reports over.
    private func settleBatches() {
        for (batchID, batch) in hydraBatches where batch.pending.isEmpty
            && !hydraWaiting.contains(where: { $0.batchID == batchID })
            && hydraGraphAdmission != batchID
            && legacyDelegationStream?.batchID != batchID
            && !hydraGraphs.contains(where: { $0.id == batchID }) {
            hydraBatches[batchID] = nil
            hydraPendingReports += batch.reports.sorted { $0.headIndex < $1.headIndex }
        }
    }

    /// Sends the reports waiting on an idle lead as one message. Returns whether a turn
    /// starts. The reports stay put until the turn takes them: heads finishing together
    /// then go out as one message, instead of each starting a turn the next one cuts short.
    @discardableResult
    private func flushHydraReports() -> Bool {
        guard phase == .idle, !hydraFlushScheduled, !flushableHydraReports().isEmpty else { return false }
        hydraFlushScheduled = true
        // This turn starts on its own (see autoStartedTurnToken).
        autoStartedTurnToken &+= 1
        Task { await startHydraReportTurn() }
        return true
    }

    /// The reports an idle lead can hear now: every one waiting. A delegation's reports
    /// only get here once its whole batch is back (see `settleBatches`), and a head the
    /// user queued or sent out directly has nothing to do with a batch; neither waits on
    /// another delegation still out, which can mean waiting out a job of twenty minutes.
    private func flushableHydraReports() -> [HydraReport] {
        hydraPendingReports.sorted { $0.headIndex < $1.headIndex }
    }

    /// The turn `flushHydraReports` scheduled. A lead no longer idle (the user got a word
    /// in first) keeps the reports waiting for the end of that turn instead.
    private func startHydraReportTurn() async {
        // Cleared first and the reports left where they are: a turn that cannot run now
        // must be able to be asked for again, by the next head to finish or by the end of
        // whatever the lead is doing instead.
        hydraFlushScheduled = false
        guard phase == .idle, !isReverting, let app else { return }
        let reports = flushableHydraReports()
        guard !reports.isEmpty else { return }
        let sent = Set(reports.map(\.headIndex))
        hydraPendingReports.removeAll { sent.contains($0.headIndex) }
        let stillWorking = app.workingHydraHeadNames(of: threadID, excluding: sent)
        let text = HydraPrompts.reportMessage(
            reports,
            stillWorking: stillWorking,
            reviewsHeads: app.settings.hydraReviewHeads,
            autoMerges: app.settings.hydraAutoMerge
        )
        await ensureLoaded()
        await startTurn(text: text, attachments: [], hydraHeads: reports.map(\.headIndex))
    }

    /// How many tasks one delegation block may send out. Well past what a lead writes in
    /// practice, and the pair's cap still decides how many run at a time.
    private static let maxDelegatedTasks = 32

    /// What a reply's delegation block led to, for the end of the turn.
    private enum DelegationOutcome {
        /// No block, or nothing came of it.
        case none
        /// Heads went out; the lead is free until they report.
        case headsOut
        /// The lead is being told something instead, in a turn of its own already on its way.
        case turnStarted
    }

    /// A reply row of a turn that did not finish, holding a block: the block leaves it,
    /// and the timeline says the heads never went out.
    private func dropDelegationBlock(for turnID: UUID, status: TurnStatus) {
        let stream = takeLegacyDelegationStream(for: turnID)
        guard let entry = stream.flatMap({ entryIndex[$0.entryID] })
                ?? entries.last(where: { $0.turnID == turnID && $0.kind == .assistant && Self.holdsDelegationBlock($0) }),
              case .assistant(var message) = entry.item.content else { return }
        message.text = HydraPrompts.withoutDelegationBlock(message.text)
        if message.text.isEmpty { message.text = "Asked for heads." }
        entry.item.content = .assistant(message)
        saveRevision += 1
        scheduleSave()
        if let stream {
            settleBatches()
            appendHydraNote("Hydra assigned \(stream.sent) head tasks before the turn \(status == .interrupted ? "was stopped" : "failed"). The rest of the block was dropped.")
            return
        }
        appendHydraNote("Hydra sent no heads: the turn \(status == .interrupted ? "was stopped" : "failed") before they could go out. Ask again to send them.")
        // The timeline note is for the UI; the lead hears it too, on its next turn.
        hydraBudget.noteDropped(HydraPrompts.interruptedBlockMessage(stopped: status == .interrupted))
    }

    private static func holdsDelegationBlock(_ entry: TimelineEntry) -> Bool {
        guard case .assistant(let message) = entry.item.content else { return false }
        return HydraPrompts.hasDelegationBlock(in: message.text)
    }

    /// A reply on any provider may end in a delegation block: its tasks go out as
    /// Ensembyte-run heads, up to the pair's limit at a time, and the block leaves the reply.
    /// A block Ensembyte cannot read leaves the reply as well, and the lead hears so in
    /// a turn of its own: a block never stays in a reply doing nothing.
    private func spawnDelegatedHeads(for turnID: UUID) -> DelegationOutcome {
        // The row holding the block: the last reply row that has one, since a reply can
        // come as several rows with tool calls between them and the block may sit in any
        // of them; with none, the last reply row (which may be empty of blocks).
        guard let app, let thread, let launch = app.hydraLaunch(for: thread),
              let entry = entries.last(where: { $0.turnID == turnID && $0.kind == .assistant && Self.holdsDelegationBlock($0) })
                ?? entries.last(where: { $0.turnID == turnID && $0.kind == .assistant }),
              case .assistant(var message) = entry.item.content else { return .none }
        // Single-agent mode: no heads ever go out for this thread, even when the lead
        // writes a delegation block. The block leaves the reply and the lead hears the
        // work stays in the thread; `.none` so the caller starts no follow-up turn.
        if app.isSingleAgentMode(for: threadID) {
            _ = takeLegacyDelegationStream(for: turnID)
            guard HydraPrompts.hasDelegationBlock(in: message.text) else { return .none }
            message.text = HydraPrompts.withoutDelegationBlock(message.text)
            if message.text.isEmpty { message.text = "No heads went out." }
            entry.item.content = .assistant(message)
            saveRevision += 1
            scheduleSave()
            appendHydraNote("No heads went out: this thread is in single-agent mode, so the lead does it itself.")
            return .none
        }
        if let stream = legacyDelegationStream, let streamedEntry = entryIndex[stream.entryID],
           case .assistant(let streamedMessage) = streamedEntry.item.content {
            scanLegacyDelegations(entryID: streamedEntry.id, turnID: turnID, text: streamedMessage.text)
        }
        if finishLegacyDelegationStream(for: turnID) {
            return hydraBatches.isEmpty && hydraWaiting.isEmpty ? .none : .headsOut
        }
        guard let delegations = HydraPrompts.delegations(in: message.text) else {
            guard HydraPrompts.hasDelegationBlock(in: message.text) else { return .none }
            message.text = HydraPrompts.withoutDelegationBlock(message.text)
            if message.text.isEmpty { message.text = "Asking for heads." }
            entry.item.content = .assistant(message)
            saveRevision += 1
            scheduleSave()
            return refuseBlock(HydraPrompts.unreadableBlockMessage(reason: nil), dropped: "Its delegation block could not be read, and it had been told so already.")
        }
        let stripped = HydraPrompts.withoutDelegationBlock(message.text)
        // An empty block is the lead saying it did the work itself: the block leaves the
        // reply, a one-line note says no heads went out, and no turn is spent on it.
        if delegations.isEmpty {
            message.text = stripped.isEmpty ? "Done, with no heads." : stripped
            entry.item.content = .assistant(message)
            saveRevision += 1
            scheduleSave()
            appendHydraNote("No heads went out: the lead did this itself.")
            return .none
        }
        // One request gets so many rounds of heads; past that the lead hears why none went
        // out and finishes by itself, so no request chains heads without end.
        guard hydraBudget.canDelegate else {
            message.text = stripped.isEmpty ? "Asking for more heads." : stripped
            entry.item.content = .assistant(message)
            saveRevision += 1
            scheduleSave()
            return refuseBlock(HydraPrompts.heldBackMessage(count: delegations.count), dropped: "This request has had all \(HydraPrompts.maxDelegationRounds) of its rounds of heads, and the lead had been told so already.")
        }
        hydraBudget.chargeRound()
        // The card stays a moment in its sent state, then leaves the reply (see `holdSentDelegationBlock`).
        message.text = HydraPrompts.markingDelegationBlockSent(message.text)
        entry.item.content = .assistant(message)
        saveRevision += 1
        let batchID = UUID()
        hydraBatches[batchID] = HydraBatch(pending: [])
        let queuedAt = Date.now
        if delegations.contains(where: { $0.id != nil }) {
            admitHydraGoal(delegations, batchID: batchID, queuedAt: queuedAt, turnID: turnID, launch: launch)
        } else {
            let count = min(Self.maxDelegatedTasks, delegations.count)
            hydraWaiting += delegations.prefix(count).map { (delegation: $0, batchID: batchID, queuedAt: queuedAt) }
            noteLegacyDelegationsHeldBack(sent: count, total: delegations.count)
        }
        spawnWaitingHeads(launch: launch)
        holdSentDelegationBlock(entry.id)
        settleBatches()
        scheduleSave()
        return hydraBatches.isEmpty && hydraWaiting.isEmpty ? .none : .headsOut
    }

    private func scanLegacyDelegations(entryID: String, turnID: UUID, text: String, isDelta: Bool = false) {
        guard let app, let thread, !thread.isArchived, let launch = app.hydraLaunch(for: thread),
              !launch.solo, entryIndex[entryID]?.turnID == turnID else { return }
        if let stream = legacyDelegationStream, stream.entryID != entryID || stream.turnID != turnID { return }

        let parser: HydraDelegationStreamParser
        if isDelta, let existing = delegationParser, existing.entryID == entryID, existing.turnID == turnID {
            parser = existing
        } else {
            parser = HydraDelegationStreamParser(turnID: turnID, entryID: entryID)
        }
        parser.ingest(text)
        delegationParser = parser

        let sent = legacyDelegationStream?.sent ?? 0
        let fresh = parser.delegations.dropFirst(sent).prefix(Self.maxDelegatedTasks - sent)
        guard !fresh.isEmpty else { return }
        let batchID: UUID
        if let active = legacyDelegationStream {
            batchID = active.batchID
        } else {
            guard hydraBudget.canDelegate else { return }
            batchID = UUID()
            hydraBatches[batchID] = HydraBatch(pending: [])
            hydraBudget.chargeRound()
        }
        legacyDelegationStream = (turnID, entryID, batchID, sent + fresh.count)
        let queuedAt = Date.now
        hydraWaiting += fresh.map { (delegation: $0, batchID: batchID, queuedAt: queuedAt) }
        spawnWaitingHeads(launch: launch)
    }

    private func takeLegacyDelegationStream(for turnID: UUID) -> (turnID: UUID, entryID: String, batchID: UUID, sent: Int)? {
        if delegationParser?.turnID == turnID { delegationParser = nil }
        guard let stream = legacyDelegationStream, stream.turnID == turnID else { return nil }
        legacyDelegationStream = nil
        return stream
    }

    @discardableResult
    private func finishLegacyDelegationStream(for turnID: UUID) -> Bool {
        guard let stream = takeLegacyDelegationStream(for: turnID) else { return false }
        if let entry = entryIndex[stream.entryID], case .assistant(var message) = entry.item.content {
            let total = HydraPrompts.streamedDelegations(in: message.text)?.delegations.count ?? stream.sent
            noteLegacyDelegationsHeldBack(sent: stream.sent, total: total)
            message.text = HydraPrompts.markingDelegationBlockSent(message.text)
            entry.item.content = .assistant(message)
            saveRevision += 1
            holdSentDelegationBlock(entry.id)
            scheduleSave()
        }
        settleBatches()
        return true
    }

    private func noteLegacyDelegationsHeldBack(sent: Int, total: Int) {
        guard total > sent else { return }
        appendHydraNote("\(sent) of the \(total) tasks in this Hydra block were assigned. Ask again for the remaining tasks after the heads report.")
    }

    /// The delegation card keeps its place for `HydraPrompts.delegationSentHold` once the
    /// heads are out, wearing its done wave. Then it fades where it stands, still holding
    /// its room (`hydra-leaving`), and only once it is gone from sight does the block leave
    /// the reply and the text below close up: two steps, so the card never fades over
    /// content that has already moved up under it.
    private func holdSentDelegationBlock(_ entryID: String) {
        Task { [weak self] in
            try? await Task.sleep(for: HydraPrompts.delegationSentHold)
            guard let self, let entry = self.entryIndex[entryID],
                  case .assistant(var message) = entry.item.content,
                  HydraPrompts.hasSentDelegationBlock(in: message.text) else { return }
            message.text = HydraPrompts.markingDelegationBlockLeaving(message.text)
            withAnimation(.easeOut(duration: 0.4)) { entry.item.content = .assistant(message) }
            try? await Task.sleep(for: HydraPrompts.delegationLeaveFade)
            guard case .assistant(var faded) = entry.item.content,
                  HydraPrompts.hasSentDelegationBlock(in: faded.text) else { return }
            faded.text = HydraPrompts.withoutDelegationBlock(faded.text)
            if faded.text.isEmpty { faded.text = "Sent out heads." }
            withAnimation(Chrome.panelSlide) { entry.item.content = .assistant(faded) }
            self.saveRevision += 1
            self.scheduleSave()
        }
    }

    /// Tells the lead, in a turn of its own, that the block its reply ended in sent no heads
    /// out, and why: `message` is what it hears. Only so many times per request (see
    /// `HydraDelegationBudget.maxRefusals`): a lead that keeps answering with the same block
    /// would otherwise be answered with the same refusal, turn after turn, for as long as the
    /// app runs. Past the cap the block is dropped with a note in the timeline saying
    /// `dropped`, and the turn ends as a plain reply would — but the refusal also rides on
    /// the front of the lead's next turn, so a drop is never quieter than a refusal.
    private func refuseBlock(_ message: String, dropped: String) -> DelegationOutcome {
        guard hydraBudget.refuse(message) else {
            appendHydraNote("No heads went out\n\(dropped) The block was dropped from the reply.")
            return .none
        }
        Task { await ensureLoaded(); await startTurn(text: message, attachments: [], hydraHeads: []) }
        return .turnStarted
    }

    /// Sends out delegated tasks still waiting, as far as the pair's cap allows; without
    /// a pair, or an uncapped one, all of them.
    private func spawnWaitingHeads(launch: HydraLaunch? = nil) {
        guard let app, let thread else { return }
        defer { updateHydraWaitingCount() }
        guard let launch = launch ?? app.hydraLaunch(for: thread), !thread.isArchived, !launch.solo else {
            cancelWaitingHydraWork()
            return
        }
        guard !hydraWaiting.isEmpty || !hydraGraphs.isEmpty else { return }
        // Heads not on the provider the pair names (it is off or not installed): said once
        // per job, in the lead's timeline, rather than never.
        if let pair = app.hydraPair(for: thread), let note = app.hydraHeadsFallbackNote(of: pair), hydraFallbackNoted != pair.id {
            hydraFallbackNoted = pair.id
            appendHydraNote("Hydra: \(note)")
        }
        requestHydraGraphDispatch()
        while !hydraWaiting.isEmpty, launch.hasRoom(running: app.runningEnsembyteHeads(of: threadID) + unspawnedHydraReservations) {
            let next = hydraWaiting.removeFirst()
            let delegation = next.delegation
            // The lead's announced name is authoritative: resolving it here pins the
            // spawned head to exactly that roster name. Unknown or already-taken names
            // resolve to nil and the head goes out next in order, as before.
            let preferredIndex = delegation.name.flatMap(HydraRoster.index(named:))
            guard let head = app.spawnEnsembyteHead(from: threadID, task: delegation.task, origin: .delegated, batchID: next.batchID, preferredIndex: preferredIndex, project: delegation.project, profile: delegation.profile, brief: { persona, workplace in
                HydraPrompts.delegatedHeadPrompt(persona: persona, delegation: delegation, workplace: workplace)
            }) else { continue }
            app.updateHydraHead(head.id) { $0.queuedAt = next.queuedAt }
            hydraBatches[next.batchID, default: HydraBatch(pending: [])].pending.insert(head.id)
        }
    }

    private func admitHydraGoal(
        _ delegations: [HydraDelegation], batchID: UUID, queuedAt: Date, turnID: UUID, launch: HydraLaunch
    ) {
        guard persistenceEnabled, let app, app.settings.hydraIsolateHeads else {
            appendHydraNote("No graph heads went out. Select Own copy in Hydra settings to run a task graph.")
            return
        }
        guard hydraGraphAdmission == nil, hydraGraphs.isEmpty, !isHydraMerging else {
            appendHydraNote("Finish or cancel this lead's current Hydra goal before admitting another graph.")
            return
        }
        let objective = entries.reversed().lazy.compactMap { entry -> String? in
            guard case .user(let message) = entry.item.content, !message.isFromHydra, !message.isHydraBrief,
                  !message.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
            return message.text
        }.first
        guard let objective else {
            appendHydraNote("No graph heads went out. The original goal is unavailable.")
            return
        }
        let limits = HydraTaskScheduler.Limits(
            heads: launch.maxHeads ?? HydraLaunch.uncappedConcurrency,
            cpuUnits: app.settings.hydraGraphCPUUnits,
            memoryUnits: app.settings.hydraGraphMemoryUnits,
            providerHeads: Dictionary(uniqueKeysWithValues: ProviderKind.allCases.map { ($0, app.settings.hydraGraphProviderSlots) })
        )
        var tasks: [HydraGoalCheckpoint.Task] = []
        for task in delegations {
            guard let id = task.id, let provider = app.plannedHydraHeadProvider(from: threadID, profile: task.profile),
                  let checkpoint = try? HydraGoalCheckpoint.Task(delegation: task, provider: provider) else { return }
            guard task.cpuUnits <= limits.cpuUnits, task.memoryUnits <= limits.memoryUnits, limits.heads > 0 else {
                appendHydraNote("No graph heads went out. Task \(id) exceeds the configured Hydra capacity.")
                return
            }
            tasks.append(checkpoint)
        }
        let goal: HydraGoalCheckpoint
        do {
            goal = try HydraGoalCheckpoint(id: batchID, leadThreadID: threadID, sourceTurnID: turnID,
                                          objective: objective, tasks: tasks, limits: limits, createdAt: queuedAt)
        } catch {
            appendHydraNote("No graph heads went out. The goal or task graph could not be checkpointed.")
            return
        }
        hydraGraphAdmission = batchID
        hydraGraphStopRequested = false
        Task { [weak self] in
            guard let self else { return }
            defer {
                self.hydraGraphAdmission = nil
                self.settleBatches()
                self.updateHydraWaitingCount()
            }
            guard await self.hydraGoalJournal.admit(goal) else {
                self.appendHydraNote(self.hydraGoalJournalFailure ?? "The prior Hydra goal still needs attention before a new graph can run.")
                return
            }
            guard self.persistenceEnabled, !self.hydraGraphStopRequested, let thread = self.thread,
                  !thread.isArchived, self.app?.hydraLaunch(for: thread)?.solo == false else {
                _ = await self.hydraGoalJournal.update(goalID: goal.id) { $0.pause() }
                return
            }
            self.installLiveHydraGoal(goal)
            self.spawnWaitingHeads()
        }
    }

    private func installLiveHydraGoal(_ goal: HydraGoalCheckpoint) {
        guard !hydraGraphs.contains(where: { $0.id == goal.id }),
              let batch = try? HydraGraphBatch(goal: goal) else { return }
        hydraGraphs.append(batch)
        if hydraBatches[goal.id] == nil { hydraBatches[goal.id] = HydraBatch(pending: []) }
    }

    private var unspawnedHydraReservations: Int {
        hydraGraphs.reduce(0) { count, batch in
            count + max(0, batch.graph.scheduler.reservedUsage.heads - batch.graph.activeHeadIDs.count)
        }
    }

    private func requestHydraGraphDispatch() {
        guard !hydraGraphs.isEmpty else { return }
        hydraGraphDispatchRequested = true
        guard hydraGraphDispatchOwnership.claim(.dispatch) else { return }
        hydraGraphDispatch = Task { [weak self] in
            guard let self else { return }
            repeat {
                self.hydraGraphDispatchRequested = false
                await self.dispatchHydraGraphs()
            } while self.hydraGraphDispatchRequested && !Task.isCancelled
            self.hydraGraphDispatch = nil
            self.hydraGraphDispatchOwnership.release(.dispatch)
        }
    }

    private func dispatchHydraGraphs() async {
        guard persistenceEnabled, let app, hydraGoalJournalFailure == nil, !hydraGraphStopRequested,
              let goal = persistedHydraGoal, !goal.isPaused, !goal.isCancelled, !goal.requiresRecovery,
              let index = hydraGraphs.firstIndex(where: { $0.id == goal.id }) else { return }
        guard app.settings.hydraIsolateHeads else {
            cancelWaitingHydraWork()
            return
        }
        let now = Date.now
        let usage = hydraUsage(outsideGraphAt: index)
        let reservations = hydraGraphs[index].graph.scheduler.reserveReady(at: now, externalUsage: usage)
        for reservation in reservations {
            guard let index = hydraGraphs.firstIndex(where: { $0.id == goal.id }) else { return }
            let attempt = reservation.attemptID
            let taskID = reservation.task.id
            guard !hydraGraphStopRequested, let task = hydraGraphs[index].byID[taskID] else {
                hydraGraphs[index].graph.scheduler.releaseReservation(attempt)
                continue
            }
            let headID = UUID()
            let operationID = UUID()
            let claimed = await hydraGoalJournal.update(goalID: goal.id) {
                $0.beginTask(taskID, attemptID: attempt.operationID, operationID: operationID,
                             binding: .init(headID: headID), at: .now)
            }
            guard let index = hydraGraphs.firstIndex(where: { $0.id == goal.id }) else { return }
            guard claimed else {
                hydraGraphs[index].graph.scheduler.releaseReservation(attempt)
                continue
            }
            guard persistenceEnabled, !Task.isCancelled, !hydraGraphStopRequested,
                  let lead = thread, !lead.isArchived, app.hydraLaunch(for: lead)?.solo == false else {
                _ = await hydraGoalJournal.update(goalID: goal.id) {
                    $0.finishTask(taskID, attemptID: attempt.operationID, result: .interrupted(.cancelled), at: .now)
                }
                if let current = hydraGraphs.firstIndex(where: { $0.id == goal.id }) {
                    hydraGraphs[current].graph.scheduler.cancel(taskID: taskID)
                }
                continue
            }
            let preferredIndex = task.name.flatMap(HydraRoster.index(named:))
            guard let head = app.spawnEnsembyteHead(
                from: threadID, task: task.task, origin: .delegated, batchID: goal.id,
                preferredIndex: preferredIndex, project: task.project, profile: task.profile,
                expectedProvider: reservation.task.provider, graphTaskID: taskID, graphHeadID: headID,
                brief: { persona, workplace in
                    HydraPrompts.delegatedHeadPrompt(persona: persona, delegation: task, workplace: workplace)
                }
            ) else {
                let recorded = await hydraGoalJournal.update(goalID: goal.id) {
                    $0.finishTask(taskID, attemptID: attempt.operationID, result: .failed, at: .now)
                }
                if recorded, let current = hydraGraphs.firstIndex(where: { $0.id == goal.id }) {
                    hydraGraphs[current].graph.scheduler.complete(attempt, with: .failed(reason: "The head could not be routed."))
                }
                continue
            }
            app.updateHydraHead(head.id) { $0.queuedAt = goal.createdAt }
            hydraGraphs[index].graph.attach(head.id, to: attempt)
            hydraBatches[goal.id]?.pending.insert(head.id)
        }
        settleHydraGraphs()
        settleBatches()
        updateHydraWaitingCount()
        scheduleHydraGraphRetry(now: now)
        if phase == .idle, thread?.lastStatus != .interrupted { flushHydraReports() }
    }

    private func hydraUsage(outsideGraphAt index: Int) -> HydraTaskScheduler.Usage {
        var usage = HydraTaskScheduler.Usage()
        var graphHeads: Set<UUID> = []
        for (other, batch) in hydraGraphs.enumerated() {
            graphHeads.formUnion(batch.graph.activeHeadIDs)
            guard other != index else { continue }
            let reserved = batch.graph.scheduler.reservedUsage
            usage.heads += reserved.heads
            usage.cpuUnits += reserved.cpuUnits
            usage.memoryUnits += reserved.memoryUnits
            for (provider, count) in reserved.providerHeads {
                usage.providerHeads[provider, default: 0] += count
            }
        }
        for head in app?.hydraHeads(of: threadID) ?? [] where head.hydra?.kind == .ensembyte
            && head.hydra?.status == .running && !graphHeads.contains(head.id) {
            usage.heads += 1
            usage.cpuUnits += 1
            usage.memoryUnits += 1
            usage.providerHeads[head.provider, default: 0] += 1
        }
        return usage
    }

    private func scheduleHydraGraphRetry(now: Date) {
        hydraGraphRetry?.cancel()
        hydraGraphRetry = nil
        guard let retry = hydraGraphs.compactMap({ $0.graph.scheduler.nextRetryDate(after: now) }).min() else { return }
        hydraGraphRetry = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(max(0, retry.timeIntervalSinceNow))) }
            catch { return }
            guard let self, !Task.isCancelled else { return }
            self.spawnWaitingHeads()
            self.settleBatches()
            if self.phase == .idle, self.thread?.lastStatus != .interrupted { self.flushHydraReports() }
        }
    }

    private func settleHydraGraphs() {
        let finished = hydraGraphs.filter { !$0.graph.scheduler.hasPendingTasks }
        hydraGraphs.removeAll { !$0.graph.scheduler.hasPendingTasks }
        for batch in finished {
            let outcomes = batch.tasks.compactMap { task -> String? in
                guard let id = task.id else { return nil }
                switch batch.graph.scheduler.state(of: id) {
                case .failed(let reason, _): return "\(id): \(reason)"
                case .blocked(let prerequisite): return "\(id): blocked by \(prerequisite)."
                case .cancelled: return "\(id): stopped."
                default: return nil
                }
            }
            if !outcomes.isEmpty {
                appendHydraNote("Hydra graph finished with incomplete tasks\n" + outcomes.joined(separator: "\n"))
            }
        }
    }

    private func updateHydraWaitingCount() {
        hydraWaitingCount = hydraWaiting.count + hydraGraphs.reduce(0) { total, batch in
            total + batch.tasks.count { task in
                guard let id = task.id, case .waiting? = batch.graph.scheduler.state(of: id) else { return false }
                return true
            }
        }
    }

    func recordHydraGraphBinding(headID: UUID, batchID: UUID, binding: HydraGoalCheckpoint.AttemptBinding) async -> Bool {
        guard let attempt = hydraGraphAttempt(headID: headID, batchID: batchID) else { return false }
        return await hydraGoalJournal.update(goalID: batchID) {
            $0.updateAttempt(attempt.taskID, attemptID: attempt.operationID, binding: binding)
        }
    }

    func startOwnedHydraAttempt(headID: UUID, batchID: UUID) async -> Bool {
        guard await advanceHydraGraphEffect(headID: headID, batchID: batchID, to: .provider),
              let index = hydraGraphs.firstIndex(where: { $0.id == batchID }) else { return false }
        return hydraGraphs[index].graph.start(headID)
    }

    func recordHydraGraphLanding(headID: UUID, batchID: UUID) async -> Bool {
        await advanceHydraGraphEffect(headID: headID, batchID: batchID, to: .landing)
    }

    func markHydraGraphLandingUncertain(headID: UUID, batchID: UUID) async -> Bool {
        guard let attempt = hydraGraphAttempt(headID: headID, batchID: batchID) else { return false }
        let saved = await hydraGoalJournal.update(goalID: batchID) {
            $0.markLandingUncertain(attempt.taskID, attemptID: attempt.operationID)
        }
        guard saved, let index = hydraGraphs.firstIndex(where: { $0.id == batchID }) else { return false }
        _ = hydraGraphs[index].graph.finish(headID, status: .failed, landing: nil, measurements: nil, retryAt: nil)
        hydraBatches[batchID]?.pending.remove(headID)
        settleHydraGraphs()
        settleBatches()
        updateHydraWaitingCount()
        return true
    }

    private func advanceHydraGraphEffect(headID: UUID, batchID: UUID, to kind: HydraGoalCheckpoint.Operation.Kind) async -> Bool {
        guard persistenceEnabled, !hydraGraphStopRequested,
              let attempt = hydraGraphAttempt(headID: headID, batchID: batchID) else { return false }
        let operationID = UUID()
        let saved = await hydraGoalJournal.update(goalID: batchID) {
            $0.advanceTask(attempt.taskID, attemptID: attempt.operationID, to: kind, operationID: operationID, at: .now)
        }
        return saved && persistenceEnabled && !Task.isCancelled && !hydraGraphStopRequested
            && app?.thread(headID)?.hydra?.status == .running
    }

    private func hydraGraphAttempt(headID: UUID, batchID: UUID) -> HydraTaskScheduler.AttemptID? {
        hydraGraphs.first(where: { $0.id == batchID })?.graph.attempt(for: headID)
    }

    func pauseHydraGoal(expectedGoalID: UUID? = nil) async -> Bool {
        if expectedGoalID == nil { hydraPublicationLaunchGate?.revoke() }
        guard await loadHydraGoal(), let goalID = persistedHydraGoal?.id,
              expectedGoalID == nil || expectedGoalID == goalID else { return false }
        hydraPublicationLaunchGate?.revoke()
        return await hydraGoalJournal.update(goalID: goalID) { $0.pause() }
    }

    func resumeHydraGoal(expectedGoalID: UUID? = nil) async -> Bool {
        guard await loadHydraGoal(), let goalID = persistedHydraGoal?.id,
              expectedGoalID == nil || expectedGoalID == goalID,
              let app, let lead = thread, !lead.isArchived, app.settings.hydraIsolateHeads,
              app.hydraLaunch(for: lead)?.solo == false else { return false }
        guard await hydraGoalJournal.update(goalID: goalID, { $0.resume() }),
              let goal = persistedHydraGoal else { return false }
        hydraGraphStopRequested = false
        installLiveHydraGoal(goal)
        spawnWaitingHeads()
        return true
    }

    func cancelHydraGoal(expectedGoalID: UUID? = nil) async -> Bool {
        if expectedGoalID == nil { hydraPublicationLaunchGate?.revoke() }
        guard await loadHydraGoal(), let goalID = persistedHydraGoal?.id,
              expectedGoalID == nil || expectedGoalID == goalID else { return false }
        hydraPublicationLaunchGate?.revoke()
        let stopped = hydraGraphStopRequested
        hydraGraphStopRequested = true
        guard await hydraGoalJournal.update(goalID: goalID, { $0.cancel(at: .now) }) else {
            hydraGraphStopRequested = stopped
            return false
        }
        cancelLiveWaitingHydraWork()
        for headID in hydraGraphs.flatMap({ Array($0.graph.activeHeadIDs) }) {
            app?.stopHydraHead(headID)
        }
        return true
    }

    func retryHydraGoalTask(_ taskID: String, expectedGoalID: UUID? = nil) async -> Bool {
        guard await loadHydraGoal(), let goalID = persistedHydraGoal?.id,
              expectedGoalID == nil || expectedGoalID == goalID,
              hydraGraphs.allSatisfy({ $0.graph.activeHeadIDs.isEmpty }),
              hydraGraphDispatchOwnership.claim(.rebuild) else { return false }
        defer {
            hydraGraphDispatchOwnership.release(.rebuild)
            if hydraGraphDispatchRequested { requestHydraGraphDispatch() }
        }
        guard await hydraGoalJournal.update(goalID: goalID, { $0.retryTask(taskID) }),
              let goal = persistedHydraGoal else { return false }
        hydraGraphs.removeAll { $0.id == goalID }
        installLiveHydraGoal(goal)
        spawnWaitingHeads()
        return true
    }

    func abandonInterruptedHydraTask(_ taskID: String, attemptID: UUID) async -> Bool {
        guard await loadHydraGoal(), let goalID = persistedHydraGoal?.id else { return false }
        return await hydraGoalJournal.update(goalID: goalID) {
            $0.abandonInterruptedTask(taskID, attemptID: attemptID, at: .now)
        }
    }

    func abandonInterruptedHydraPublication(operationID: UUID) async -> Bool {
        guard await loadHydraGoal(), let goalID = persistedHydraGoal?.id else { return false }
        return await hydraGoalJournal.update(goalID: goalID) {
            $0.resolvePublicationRecovery(operationID: operationID, observedMergeCommit: nil, at: .now)
        }
    }

    func cancelWaitingHydraWork() {
        hydraPublicationLaunchGate?.revoke()
        hydraGraphStopRequested = true
        cancelLiveWaitingHydraWork()
        if let goal = persistedHydraGoal, !goal.isCancelled {
            let goalID = goal.id
            Task { [weak self] in
                _ = await self?.hydraGoalJournal.update(goalID: goalID) { $0.cancel(at: .now) }
            }
        }
    }

    private func cancelLiveWaitingHydraWork() {
        hydraWaiting.removeAll()
        hydraGraphRetry?.cancel()
        hydraGraphRetry = nil
        for index in hydraGraphs.indices {
            let tasks = hydraGraphs[index].tasks
            for task in tasks {
                guard let id = task.id, case .waiting? = hydraGraphs[index].graph.scheduler.state(of: id) else { continue }
                hydraGraphs[index].graph.scheduler.cancel(taskID: id)
            }
        }
        settleHydraGraphs()
        settleBatches()
        updateHydraWaitingCount()
    }

    // MARK: - Timeline mutations

    /// A note from Hydra in the timeline, with no turn behind it: what it merged, what it
    /// could not. Its first line is its title. An `id` lets the note land under an identity
    /// the timeline is already drawing (the merging pill, see `hydraMergeNoteID`).
    func appendHydraNote(_ text: String, id: String? = nil) {
        append(TimelineItem(id: id ?? UUID().uuidString, turnID: nil, content: .user(UserMessage(text: text, hydraHeads: []))))
        app?.updateThread(threadID) { $0.updatedAt = .now }
        scheduleSave()
    }

    private func append(_ item: TimelineItem) {
        for entry in entries.suffix(6) { endStreaming(entry) }
        let entry = TimelineEntry(item)
        entries.append(entry)
        entryIndex[item.id] = entry
        saveRevision += 1
    }

    private func remove(_ id: String) {
        entries.removeAll { $0.id == id }
        entryIndex[id] = nil
        streamBuffer.forgetRow(id)
        saveRevision += 1
    }

    private func endStreaming(_ entry: TimelineEntry) {
        switch entry.item.content {
        case .assistant(var message) where message.isStreaming:
            message.isStreaming = false
            entry.item.content = .assistant(message)
        case .reasoning(var block) where block.isStreaming:
            block.isStreaming = false
            entry.item.content = .reasoning(block)
        case .plan(var plan) where plan.state == .drafting:
            plan.state = .proposed
            entry.item.content = .plan(plan)
        default:
            break
        }
    }

    #if DEBUG
    func receiveDisplayedBenchmarkDelta(id: String, text: String) {
        guard EnsembyteApp.isUnitTestHost, InteractivePerformanceFixture.active != nil else { return }
        queueDelta(id, .message, text)
    }
    #endif

    private func queueDelta(_ id: String, _ kind: RuntimeStreamBuffer.Kind, _ text: String) {
        if entryIndex[id] == nil {
            switch kind {
            case .message:
                // Not until there is something to read: some providers open a text
                // block with an empty delta, which would leave a blank reply row behind.
                guard !text.isEmpty else { return }
                append(TimelineItem(id: id, turnID: turnIDForNewRows, content: .assistant(AssistantMessage(text: "", isStreaming: true))))
            case .reasoning:
                // Not until there is something to read: a redacted thinking block
                // only ever sends empty deltas and would leave a blank entry behind.
                guard !text.isEmpty else { return }
                if reasoningStartTimes[id] == nil { reasoningStartTimes[id] = Date() }
                append(TimelineItem(id: id, turnID: turnIDForNewRows, content: .reasoning(ReasoningBlock(text: "", isStreaming: true))))
            case .plan:
                append(TimelineItem(id: id, turnID: turnIDForNewRows, content: .plan(ProposedPlan(markdown: "", state: .drafting))))
            case .toolOutput:
                return
            }
        }
        guard !text.isEmpty else { return }
        let content = entryIndex[id]?.item.content
        streamBuffer.append(id: id, kind: kind, text: text, existingBytes: {
            switch content {
            case .assistant(let message): return message.text.utf8.count
            case .reasoning(let block): return block.text.utf8.count
            case .plan(let plan): return plan.markdown.utf8.count
            default: return 0
            }
        }())
        let isHead = thread?.hydra != nil
        if isHead { RuntimeHeadStreamLoad.shared.noteStreaming(ObjectIdentifier(self)) }
        var delay = RuntimeStreamPacing.flushDelay(proseBytes: streamBuffer.peakProseBytes,
                                                   scrolling: ScrollActivity.shared.isScrolling)
        if isHead { delay = max(delay, RuntimeHeadStreamLoad.shared.flushDelay()) }
        let remaining = Duration.milliseconds(delay) - (ContinuousClock.now - lastFlushAt)
        let firstVisible: Bool
        switch entryIndex[id]?.item.content {
        case .assistant(let message): firstVisible = message.text.isEmpty
        case .reasoning(let block): firstVisible = block.text.isEmpty
        case .plan(let plan): firstVisible = plan.markdown.isEmpty
        default: firstVisible = false
        }
        if firstVisible || remaining <= .zero {
            flushDeltas()
            return
        }
        guard flushTask == nil else { return }
        #if DEBUG
        InteractivePerformanceFixture.active?.streamTimerArmed(thread: threadID)
        #endif
        flushTask = Task { [weak self] in
            var wait = remaining
            while !Task.isCancelled {
                do {
                    try await Task.sleep(for: wait)
                } catch {
                    return
                }
                guard !Task.isCancelled, let self else { return }
                let scrolling = ScrollActivity.shared.isScrolling
                let headDelay = self.thread?.hydra != nil ? RuntimeHeadStreamLoad.shared.flushDelay() : 0
                wait = RuntimeStreamPacing.remainingScrollWait(
                    elapsed: ContinuousClock.now - self.lastFlushAt,
                    proseBytes: self.streamBuffer.peakProseBytes,
                    scrolling: scrolling,
                    headDelayMilliseconds: headDelay
                )
                #if DEBUG
                InteractivePerformanceFixture.active?.streamTimerWoke(
                    thread: self.threadID, scrolling: scrolling, beforeCurrentDeadline: wait > .zero
                )
                #endif
                if wait == .zero {
                    self.flushDeltas()
                    return
                }
            }
        }
    }

    private func flushDeltas(scheduleSave: Bool = true) {
        flushTask?.cancel()
        flushTask = nil
        let deltas = streamBuffer.drain()
        guard !deltas.isEmpty else { return }
        #if DEBUG
        InteractivePerformanceFixture.active?.streamDrained(thread: threadID, rows: deltas.count)
        #endif
        lastFlushAt = .now
        var heard = false
        var streamedRows: [(id: String, delta: String)] = []
        for (id, delta) in deltas {
            // Appended in place (see `appendStreamed`): binding the payload out of the enum
            // copied the whole message on every flush.
            guard let entry = entryIndex[id], entry.item.content.appendStreamed(delta.text, kind: delta.kind) else { continue }
            saveRevision += 1
            if delta.kind != .plan { heard = true }
            if delta.kind == .message, entry.kind == .assistant { streamedRows.append((id, delta.text)) }
        }
        // Once per flush, not per word: a head still talking is a head still at work.
        if heard { noteHydraHeadEvent() }
        if let turnID = currentTurnID {
            for row in streamedRows {
                scanLegacyDelegations(entryID: row.id, turnID: turnID, text: row.delta, isDelta: true)
            }
        }
        if scheduleSave { self.scheduleSave() }
    }

    private func completeMessage(_ id: String, text: String) {
        streamBuffer.forgetRow(id)
        let text = TextCleanup.withoutEmDashes(text)
        guard let entry = entryIndex[id] else {
            guard !text.isEmpty else { return }
            append(TimelineItem(id: id, turnID: turnIDForNewRows, content: .assistant(AssistantMessage(text: text))))
            return
        }
        guard case .assistant(var message) = entry.item.content else { return }
        if !text.isEmpty { message.text = text }
        message.isStreaming = false
        if !message.text.contains(where: { !$0.isWhitespace }) {
            remove(id)
        } else {
            entry.item.content = .assistant(message)
            saveRevision += 1
            if let turnID = currentTurnID { scanLegacyDelegations(entryID: id, turnID: turnID, text: message.text) }
        }
        scheduleSave()
    }

    private func completeReasoning(_ id: String, text: String) {
        streamBuffer.forgetRow(id)
        let duration = reasoningStartTimes.removeValue(forKey: id).map { Date().timeIntervalSince($0) }
        let text = TextCleanup.withoutEmDashes(text)
        guard let entry = entryIndex[id], case .reasoning(var block) = entry.item.content else {
            guard !text.isEmpty else { return }
            append(TimelineItem(id: id, turnID: turnIDForNewRows, content: .reasoning(ReasoningBlock(text: text, isStreaming: false, durationSeconds: duration))))
            return
        }
        if !text.isEmpty { block.text = text }
        block.isStreaming = false
        if let duration { block.durationSeconds = duration }
        if !block.text.contains(where: { !$0.isWhitespace }) {
            remove(id)
        } else {
            entry.item.content = .reasoning(block)
            saveRevision += 1
        }
        scheduleSave()
    }

    private func completePlan(_ id: String, markdown: String) {
        streamBuffer.forgetRow(id)
        let markdown = TextCleanup.withoutEmDashes(markdown)
        if let entry = entryIndex[id], case .plan(var plan) = entry.item.content {
            if !markdown.isEmpty { plan.markdown = markdown }
            plan.state = .proposed
            entry.item.content = .plan(plan)
            saveRevision += 1
        } else if !markdown.isEmpty {
            append(TimelineItem(id: id, turnID: turnIDForNewRows, content: .plan(ProposedPlan(markdown: markdown, state: .proposed))))
        }
        scheduleSave()
    }

    private func upsertTool(_ id: String, _ call: ToolCall) {
        noteToolMayWrite(call.kind)
        recordCurrentTurnEdits(call.edits)
        var call = call
        call.edits = Self.capped(call.edits)
        guard let entry = entryIndex[id], case .tool(var existing) = entry.item.content else {
            append(TimelineItem(id: id, turnID: turnIDForNewRows, content: .tool(call)))
            noteHydraHeadEvent(edits: call.edits.count, tool: true)
            return
        }
        if !call.title.isEmpty { existing.title = call.title }
        existing.detail = call.detail ?? existing.detail
        existing.kind = call.kind
        // Edits count once, when they first land on the call.
        let landed = !call.edits.isEmpty && existing.edits.isEmpty ? call.edits.count : 0
        if !call.edits.isEmpty, existing.edits != call.edits {
            existing.edits = call.edits
            // A mid-turn edit landing is what the artifact panel keys its live refresh on.
            diffRevision += 1
        }
        if existing.status == .running, call.status != .running { existing.finish(call.status) }
        entry.item.content = .tool(existing)
        saveRevision += 1
        noteHydraHeadEvent(edits: landed)
    }

    /// Something happened on this runtime's own timeline, and it is a head's: its
    /// watchdog clock restarts and the edits that landed count (see
    /// `AppModel.startHydraWatchdog`). A head counts its tools here, where its own
    /// session reports them.
    private func noteHydraHeadEvent(edits: Int = 0, tool: Bool = false) {
        guard let info = thread?.hydra else { return }
        hydraLastEventAt = .now
        hydraEditCount += edits
        if tool, info.kind == .ensembyte { hydraToolCalls += 1 }
    }

    /// A tool that is not plainly a read can have written a file, which makes the tree a
    /// command left behind no answer for what is on disk now. Commands keep their own
    /// count in `watchCommand`, which knows whether this one can write at all.
    private func noteToolMayWrite(_ kind: ToolCall.Kind?) {
        guard let kind, kind != .read, kind != .search, kind != .web, kind != .command else { return }
        settledTree = nil
        treeEpoch += 1
    }

    private func applyToolUpdate(_ id: String, _ update: ToolUpdate) {
        if let edits = update.edits { recordCurrentTurnEdits(edits) }
        noteToolMayWrite(update.kind)
        if entryIndex[id] == nil {
            append(TimelineItem(id: id, turnID: turnIDForNewRows, content: .tool(ToolCall(kind: update.kind ?? .other, title: update.title ?? "Tool"))))
        }
        guard let entry = entryIndex[id], case .tool(var call) = entry.item.content else { return }
        if let title = update.title, !title.isEmpty { call.title = title }
        if let detail = update.detail { call.detail = detail }
        if let kind = update.kind { call.kind = kind }
        var landed = 0
        if let edits = update.edits, !edits.isEmpty {
            if call.edits.isEmpty { landed = edits.count }
            let previous = call.edits
            call.edits = Self.capped(edits)
            // A mid-turn edit landing is what the artifact panel keys its live refresh on.
            if call.edits != previous { diffRevision += 1 }
        }
        if let output = update.output { call.setOutput(output) }
        if let exitCode = update.exitCode { call.exitCode = exitCode }
        if let status = update.status {
            if status == .running { call.status = .running } else { call.finish(status) }
        }
        entry.item.content = .tool(call)
        saveRevision += 1
        noteHydraHeadEvent(edits: landed)
        scheduleSave()
    }

    // MARK: - Command edits

    /// Agents that edit files from the shell (python heredocs, sed -i, patch)
    /// never report an edit, so a command's row gets its edits from the
    /// working tree instead: a tree known to predate the command, another
    /// captured as it finishes, and the diff between the two. Git-backed projects only.
    ///
    /// Nothing is captured as the command starts. The agent runs the command itself,
    /// the moment its tool call arrives, and a heredoc is done in a blink while a
    /// snapshot of a big checkout takes seconds: a snapshot started here raced the
    /// command and, more often than not, already held its write. Before and after then
    /// matched, the row got no edits, the turn counted no file, and the lead's merge had
    /// nothing to take; a sibling chat's sweep landed the work under its own title
    /// instead. The "before" is now always a tree that was complete before the command
    /// began (see `treeBeforeCommand`).
    private func watchCommand(_ id: String, _ call: ToolCall) {
        // A command that cannot write needs no snapshots at all: reading the checkout is
        // most of what an agent runs, and each snapshot is seconds of git on a big tree.
        guard commandTrees[id] == nil, foreignCommandBases[id] == nil, ShellCommandKind.mayWriteFiles(call.title) else { return }
        if currentTurnID != nil, let root = workingRoot,
           let directory = ShellCommandKind.leadingDirectory(of: call.title, from: root),
           TouchedPaths.relative(directory, root: root) == nil, directory != (root as NSString).standardizingPath {
            watchForeignCommand(id, directory: directory)
            return
        }
        guard repositoryGit != nil, let before = treeBeforeCommand() else { return }
        commandTrees[id] = Task<String?, Never> { before }
        commandStarts[id] = .now
        settledTree = nil
        treeEpoch += 1
    }

    /// A tree-ish that stood complete before a command starting now: the tree the last
    /// command left when nothing has run since, else the last snapshot any command in
    /// this turn finished, else the turn's own start checkpoint, which the turn waited
    /// for before its first word reached the model. Each is older than the command, so
    /// a diff from it can only hold more than the command wrote, never less; what an
    /// earlier tool of the turn already reported is taken back out as the row settles.
    private func treeBeforeCommand() -> String? {
        if let settled = settledTree, settled.epoch == treeEpoch { return settled.tree }
        if let latestTree { return latestTree }
        guard let currentTurnID, let turn = turns.first(where: { $0.id == currentTurnID }) else { return nil }
        return turn.baseCheckpoint
    }

    /// Repository-relative paths that other rows of a turn already carry as edits, so a
    /// command settling against an older tree does not show the turn's earlier work as
    /// its own. A path the command also touched stays on the row that reported it first
    /// and still counts for the turn.
    private func attributedPaths(inTurnOf id: String, git: Git, repositoryRoot: URL) -> Set<String> {
        guard let turnID = entryIndex[id]?.item.turnID else { return [] }
        var paths = Set<String>()
        for entry in entries where entry.id != id && entry.item.turnID == turnID {
            guard case .tool(let call) = entry.item.content else { continue }
            for edit in call.edits {
                let trimmed = edit.path.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { continue }
                let absolute = trimmed.hasPrefix("/") || trimmed.hasPrefix("~") ? trimmed : (git.directory.path as NSString).appendingPathComponent(trimmed)
                if let relative = TouchedPaths.relative(absolute, root: repositoryRoot.path) { paths.insert(relative) }
            }
        }
        return paths
    }

    private func settleCommand(_ id: String) {
        if foreignCommandBases[id] != nil { return settleForeignCommand(id) }
        let commandStart = commandStarts.removeValue(forKey: id)
        let turnStart = turns.first(where: { $0.id == currentTurnID })?.startedAt ?? .distantPast
        let owner = claimOwner
        guard let before = commandTrees.removeValue(forKey: id), let git = repositoryGit else { return }
        let epoch = treeEpoch
        commandSettles[id] = Task { [weak self] in
            guard let base = await before.value, let self else { return }
            guard let after = await captureTree(git).value else { return }
            latestTree = after
            // Nothing else started or ran alongside while the snapshot was taken, so it
            // still stands for the working tree and the next command starts from it.
            if treeEpoch == epoch, commandTrees.isEmpty { settledTree = (after, epoch) }
            guard base != after, let changed = try? await git.changedPaths(from: base, to: after) else { return }
            let repository = repositoryRoot(for: git)
            let attributed = attributedPaths(inTurnOf: id, git: git, repositoryRoot: await repository.value)
            // Only the files that are work: a head that builds in its copy leaves thousands of
            // compiler-cache records under build.noindex where the project's .gitignore missed
            // them, and a diff of all of those once put 7,632 edits and 7 MB on two rows, then
            // into the merge as strays. Listed first and diffed by name, they never get that far.
            var real = changed.filter { !$0.isEmpty && !TouchedPaths.isBuildOutput($0) && !attributed.contains($0) }
            let root = await repository.value.path
            real = await unclaimedCommandPaths(real, root: root, owner: owner, turnStart: turnStart, commandStart: commandStart)
            await attachCommandEdits(id, paths: real, git: git, from: base, to: after, repositoryRoot: repository.value, owner: owner)
        }
    }

    /// The files past which a command's row keeps counts alone: a codemod or a generator
    /// can rewrite hundreds of files, and a patch for each would put megabytes on the row
    /// and in the thread file. Every file still lands as an edit, so the turn and the merge
    /// count it; only the first ones carry the diff the row's edit lines open.
    private static let commandPatchLimit = 60

    /// Puts what a command changed on its row as ordinary edits, one per file with its own
    /// patch, which the timeline shows as edit lines under the command, exactly as the
    /// edit tools' rows (see `ToolRow`), and the turn counts as it counts theirs.
    private func attachCommandEdits(_ id: String, paths: [String], git: Git, from base: String, to after: String, repositoryRoot: URL, owner: UUID) async {
        guard !paths.isEmpty else { return }
        let patched = Array(paths.prefix(Self.commandPatchLimit))
        guard let patch = try? await git.diff(from: base, to: after, paths: patched), !patch.isEmpty else { return }
        var edits = await Self.fileEdits(from: patch, repositoryRoot: repositoryRoot)
        if paths.count > patched.count, let counts = try? await git.lineCounts(from: base, to: after, paths: Array(paths.dropFirst(patched.count))) {
            edits += counts.map { file in
                FileEdit(path: repositoryRoot.appendingPathComponent(file.path).standardizedFileURL.path, additions: file.additions, deletions: file.deletions)
            }
        }
        guard !edits.isEmpty, let entry = entryIndex[id], case .tool(var call) = entry.item.content else { return }
        // A provider that did report its edits keeps them.
        guard call.edits.allSatisfy({ $0.diff == nil }) else { return }
        call.edits = edits
        // Command-settled edits are what a shell-editing agent lands here: the artifact
        // panel refreshes on the revision, so a command writing files updates it live.
        diffRevision += 1
        CheckoutClaims.claim(paths, root: repositoryRoot.path, owner: owner)
        if entry.turnID == currentTurnID { recordCurrentTurnEdits(edits) }
        entry.item.content = .tool(call)
        saveRevision += 1
        noteHydraHeadEvent(edits: edits.count)
        scheduleSave()
    }

    /// What a command that starts in another checkout is diffed from: that checkout's root,
    /// a tree of it, and whether the tree is its last commit rather than a snapshot of
    /// the working tree, in which case only files written since the command began are its.
    struct ForeignBase: Sendable {
        let root: URL
        let tree: String
        let isCommit: Bool
    }

    /// A command that moves into another checkout before it writes (`cd ~/worktree &&
    /// python3 - <<'EOF'`): an agent that keeps its work in a worktree of its own edits
    /// there, and the thread's checkout never sees it change. That checkout is watched
    /// instead, from the last tree any command of the turn left there, else the one the
    /// turn took as it began, else its last commit, with the files limited to those
    /// written since the command started. Nothing is captured now, for the reason
    /// `watchCommand` gives.
    private func watchForeignCommand(_ id: String, directory: String) {
        commandStarts[id] = .now
        settledTree = nil
        treeEpoch += 1
        foreignCommandBases[id] = Task { [weak self] () -> ForeignBase? in
            guard let root = try? await Git(directory).repositoryRoot().standardizedFileURL, let self else { return nil }
            foreignRoots.insert(root.path)
            if let known = foreignTrees[root.path], let tree = await known.value {
                return ForeignBase(root: root, tree: tree, isCommit: false)
            }
            guard let head = try? await Git(root.path).output(["rev-parse", "--verify", "--quiet", "HEAD^{tree}"]).trimmed, !head.isEmpty else { return nil }
            return ForeignBase(root: root, tree: head, isCommit: true)
        }
    }

    private func settleForeignCommand(_ id: String) {
        let commandStart = commandStarts.removeValue(forKey: id)
        let turnStart = turns.first(where: { $0.id == currentTurnID })?.startedAt ?? .distantPast
        let owner = claimOwner
        guard let pending = foreignCommandBases.removeValue(forKey: id) else { return }
        commandSettles[id] = Task { [weak self] in
            guard let base = await pending.value, let self else { return }
            let git = Git(base.root.path)
            let capture = captureTree(git)
            // The next command in that checkout starts from this one's tree.
            foreignTrees[base.root.path] = capture
            guard let after = await capture.value, base.tree != after,
                  let changed = try? await git.changedPaths(from: base.tree, to: after) else { return }
            let attributed = attributedPaths(inTurnOf: id, git: git, repositoryRoot: base.root)
            var real = changed.filter { !$0.isEmpty && !TouchedPaths.isBuildOutput($0) && !attributed.contains($0) }
            if base.isCommit, let commandStart {
                // A diff from the last commit holds every uncommitted change in that copy,
                // earlier turns' included: only what was written while this command ran.
                let root = base.root.path
                let candidates = real
                real = await Task.detached(priority: .utility) {
                    candidates.filter { path in
                        let file = (root as NSString).appendingPathComponent(path)
                        guard let attributes = try? FileManager.default.attributesOfItem(atPath: file),
                              let modified = attributes[.modificationDate] as? Date else { return false }
                        return modified >= commandStart.addingTimeInterval(-1)
                    }
                }.value
            }
            real = await unclaimedCommandPaths(real, root: base.root.path, owner: owner, turnStart: turnStart, commandStart: commandStart)
            await attachCommandEdits(id, paths: real, git: git, from: base.tree, to: after, repositoryRoot: base.root, owner: owner)
        }
    }

    /// One working-tree snapshot at a time for this thread, each waiting for the one
    /// before it: they are heavy, and a turn's commands would otherwise run several at
    /// once, with eight heads doing the same in the same checkout.
    private func captureTree(_ git: Git) -> Task<String?, Never> {
        let previous = treeCaptures
        let capture = Task { () -> String? in
            _ = await previous?.value
            return await Task.detached(priority: .utility) { try? await git.captureTree() }.value
        }
        treeCaptures = capture
        return capture
    }

    private func recordCurrentTurnEdits(_ edits: [FileEdit]) {
        guard currentTurnID != nil, let root = workingRoot else { return }
        let paths = edits.compactMap { TouchedPaths.relative($0.path, root: root) }
        claimReportedPaths(paths, root: root)
        hydraCurrentTurnTouchedPaths.formUnion(paths)
    }

    private var claimOwner: UUID {
        guard let thread = app?.thread(threadID), thread.hydra != nil,
              thread.worktreePath == nil, let parentID = thread.parentThreadID else { return threadID }
        return parentID
    }

    private func claimReportedPaths(_ paths: [String], root: String) {
        let owner = claimOwner
        let repository = repositoryRoot(for: Git(root))
        Task {
            let repositoryRoot = await repository.value.path
            let relative = paths.compactMap {
                TouchedPaths.relative((root as NSString).appendingPathComponent($0), root: repositoryRoot)
            }
            CheckoutClaims.claim(relative, root: repositoryRoot, owner: owner)
        }
    }

    private func unclaimedCommandPaths(_ paths: [String], root: String, owner: UUID, turnStart: Date, commandStart: Date?) async -> [String] {
        // A checkout snapshot sees sibling writes too; their latest claim keeps them theirs.
        let foreign = CheckoutClaims.foreign(paths, root: root, owner: owner, since: turnStart)
        var own = paths.filter { !foreign.contains($0) }
        if CheckoutClaims.othersActive(root: root, owner: owner, since: turnStart), let commandStart {
            let candidates = own
            // An old before-tree can include writes finished before this command began.
            let earlier = await Task.detached(priority: .utility) {
                Set(candidates.filter { path in
                    let file = (root as NSString).appendingPathComponent(path)
                    guard let attributes = try? FileManager.default.attributesOfItem(atPath: file),
                          let modified = attributes[.modificationDate] as? Date else { return false }
                    return modified < commandStart.addingTimeInterval(-1)
                })
            }.value
            own.removeAll { earlier.contains($0) }
        }
        return own
    }

    /// The folder this thread's agent works in: its own copy of the checkout, or the
    /// project itself.
    private var workingRoot: String? {
        guard let app, let thread = app.thread(threadID), let project = app.project(thread.projectID) else { return nil }
        return thread.worktreePath ?? project.path
    }

    private var repositoryGit: Git? {
        guard let currentTurnID, let turn = turns.first(where: { $0.id == currentTurnID }), turn.baseCheckpoint != nil,
              let app, let thread = app.thread(threadID), let project = app.project(thread.projectID) else { return nil }
        return Git(thread.worktreePath ?? project.path)
    }

    /// How much of a patch an edit carries. Past it the edit is stats only, so neither the
    /// timeline nor the thread file grows by the whole of a written file.
    private nonisolated static let editDiffLimit = 200_000

    /// Edits as a provider reported them, with an outsized patch dropped: a Write tool
    /// hands over the entire new file, which can be megabytes, and every save would then
    /// write all of it again. The same cap the edits taken from a command's diff have.
    private static func capped(_ edits: [FileEdit]) -> [FileEdit] {
        edits.map { edit in
            guard let diff = edit.diff, diff.utf8.count > editDiffLimit else { return edit }
            var capped = edit
            capped.diff = nil
            return capped
        }
    }

    /// One edit per file in a multi-file patch, with the file's own section as its diff.
    @concurrent
    nonisolated static func fileEdits(from patch: String, repositoryRoot: URL) async -> [FileEdit] {
        var sections: [String] = []
        var current: [Substring] = []
        for line in patch.split(separator: "\n", omittingEmptySubsequences: false) {
            if line.hasPrefix("diff --git ") {
                if !current.isEmpty { sections.append(current.joined(separator: "\n")) }
                current = [line]
            } else if !current.isEmpty {
                current.append(line)
            }
        }
        if !current.isEmpty { sections.append(current.joined(separator: "\n")) }
        return sections.compactMap { section in
            guard let file = DiffParser.parse(section).first else { return nil }
            // Huge sections are stats only, so the thread file stays small.
            let diff = section.utf8.count <= editDiffLimit ? section : nil
            let path = URL(fileURLWithPath: file.path, relativeTo: repositoryRoot).standardizedFileURL.path
            return FileEdit(path: path, diff: diff, additions: file.additions, deletions: file.deletions)
        }
    }

    private func upsertTodos(_ incoming: [TodoStep]) {
        // The mirror belongs to the turn that last wrote it, so a replayed or head event
        // carrying an old turn's list cannot clobber the panel of the turn running now.
        // With no current turn, a write falls back to accepting, as before.
        if let currentTurnID, let written = todosTurnID, written != currentTurnID { return }
        todosTurnID = currentTurnID
        // A list the provider keys by id is merged into the remembered one: a step it
        // updates keeps its row in place, an id it adds comes in provider order, and an
        // id that vanished from the resend goes — the provider's list stays the source of
        // truth. A list with no ids keys onto nothing and is taken whole, the overwrite
        // it always was.
        let merged: [TodoStep]
        if incoming.contains(where: { $0.id != nil }) {
            var indexByID: [String: Int] = [:]
            for (index, step) in todos.items.enumerated() where step.id != nil {
                indexByID[step.id!] = index
            }
            var result: [TodoStep] = []
            for step in incoming {
                // The step the provider's list still carries: its remembered row, updated
                // in place, or the new step as it came.
                if let id = step.id, let index = indexByID[id] {
                    var updated = todos.items[index]
                    updated.status = step.status
                    updated.activeForm = step.activeForm
                    updated.error = step.error
                    updated.duration = step.duration
                    result.append(updated)
                } else {
                    result.append(step)
                }
            }
            // Ids that vanished from the resend drop, the overwrite they were; the ones
            // without an id cannot be tracked against the resend and stay, in place.
            let resent = Set(incoming.compactMap(\.id))
            for step in todos.items where step.id == nil || resent.contains(step.id!) {
                if step.id == nil { result.append(step) }
            }
            merged = result
        } else {
            merged = incoming
        }
        var list = todos
        list.items = merged
        list.settled = false
        list.revision += 1
        todos = list
        // The row is remembered rather than searched for: a turn rewrites its list many
        // times, and the timeline behind it can hold thousands of rows. Without it, the
        // running turn's entries are the last ones, and an earlier turn ends the walk.
        if let id = todosEntryID, let entry = entryIndex[id], entry.item.turnID == currentTurnID {
            entry.item.content = .todos(list)
            saveRevision += 1
            return
        }
        var existing: TimelineEntry?
        for entry in entries.reversed() {
            if let turnID = entry.item.turnID, turnID != currentTurnID { break }
            if entry.item.turnID == currentTurnID, case .todos = entry.item.content { existing = entry; break }
        }
        if let entry = existing {
            todosEntryID = entry.id
            entry.item.content = .todos(list)
            saveRevision += 1
        } else if !merged.isEmpty {
            let item = TimelineItem(turnID: turnIDForNewRows, content: .todos(list))
            todosEntryID = item.id
            append(item)
        }
        scheduleSave()
    }

    /// Closes the turn's to-do list the way the turn did: a completion lands the steps that
    /// were still under way, and a stop or failure puts them back to pending, so neither
    /// leaves a step frozen at `active`. Fires only when the settled turn is the one the
    /// remembered list and its row belong to: a settle of an older turn finds a mismatched
    /// row id and leaves the newer list alone.
    private func settleTodos(_ status: TurnStatus, turnID: UUID) {
        guard let id = todosEntryID, let entry = entryIndex[id], entry.item.turnID == turnID else { return }
        guard !todos.settled else { return }
        var list = todos
        for index in list.items.indices where list.items[index].status == .active {
            list.items[index].status = status == .completed ? .done : .pending
        }
        list.settled = true
        list.revision += 1
        todos = list
        entry.item.content = .todos(list)
        saveRevision += 1
        scheduleSave()
    }

    private func upsertArtifact(_ artifact: Artifact) {
        // One remembered row for the whole turn, rewritten in place as the agent
        // produces and updates its files, so a turn shows one latest card, not a
        // stack of them — the same walk `upsertTodos` takes when the row moves.
        if let id = artifactEntryID, let entry = entryIndex[id], entry.item.turnID == currentTurnID {
            entry.item.content = .artifact(artifact)
            saveRevision += 1
            return
        }
        var existing: TimelineEntry?
        for entry in entries.reversed() {
            if let turnID = entry.item.turnID, turnID != currentTurnID { break }
            if entry.item.turnID == currentTurnID, case .artifact = entry.item.content { existing = entry; break }
        }
        if let entry = existing {
            artifactEntryID = entry.id
            entry.item.content = .artifact(artifact)
            saveRevision += 1
        } else {
            let item = TimelineItem(turnID: turnIDForNewRows, content: .artifact(artifact))
            artifactEntryID = item.id
            append(item)
        }
        scheduleSave()
    }

    private func appendNotice(_ level: Notice.Level, _ message: String) {
        append(TimelineItem(turnID: turnIDForNewRows, content: .notice(Notice(level: level, message: message))))
        scheduleSave()
    }

    private func updateTurn(_ id: UUID, _ change: (inout TurnRecord) -> Void) {
        guard let index = turns.firstIndex(where: { $0.id == id }) else { return }
        change(&turns[index])
        saveRevision += 1
    }

    /// Names the chat the moment its first message goes in, so the row never sits at
    /// 'New thread' while a session starts. Only a chat with no name of its own is ever
    /// named here, so a later turn cannot overwrite a title.
    private func generateTitle(from text: String, attachments: [Attachment]) {
        guard let app, let thread = app.thread(threadID), !thread.hasCustomTitle else { return }
        guard turns.count == 1 || thread.title == ChatThread.untitled else { return }
        let names = attachments.map(\.name)
        let input = names.isEmpty ? text : text + "\nAttached: " + names.joined(separator: ", ")
        app.updateThread(threadID) { $0.title = TextCleanup.singleLine(text, limit: 48) }
        guard let engine = app.textEngine(preferring: thread.provider) else { return }
        let threadID = threadID
        Task {
            guard let title = await TextGeneration.threadTitle(for: input, engine: engine) else { return }
            app.updateThread(threadID) { thread in
                if !thread.hasCustomTitle { thread.title = title }
            }
        }
    }

    // MARK: - Persistence

    private func observeAccountFailure(_ message: String) {
        if UsageLimitSignal.requiresSignIn(message) {
            if let accountID = thread?.providerAccountID, let account = app?.providers.accounts.account(accountID) {
                app?.providers.refreshUsageIfNeeded(account, force: true)
            }
        } else if hydraAllowsAutomaticContinuation, !UsageLimitSignal.workspaceDepleted(message), UsageLimitSignal.explicitRefusal(message) {
            app?.autoContinue.noteLimit(threadID, resetsAt: UsageLimitSignal.resetTime(in: message),
                                        workspaceDepleted: false)
        }
    }

    /// প্রথম অনুরোধ প্রত্যাখ্যাত হলে এই স্থানীয় পরিচয় শুধু হস্তান্তরের জন্য। CLI-তে এটি দিয়ে resume চলে না।
    var limitOwner: ContinuationCheckpoint.Owner? {
        if let continuationOwner { return continuationOwner }
        guard let thread, thread.providerSessionID == nil, let accountID = thread.providerAccountID,
              turns.last?.dispatchedToProvider == true else { return nil }
        return .init(provider: thread.provider, accountID: accountID,
                     providerSessionID: "pre-session-\(threadID.uuidString.lowercased())", principal: thread.providerAccountPrincipal)
    }

    var continuationOwner: ContinuationCheckpoint.Owner? {
        guard let thread, let sessionID = thread.providerSessionID, !sessionID.isEmpty,
              !thread.provider.supportsAccounts || thread.providerAccountID != nil else { return nil }
        return .init(provider: thread.provider, accountID: thread.providerAccountID, providerSessionID: sessionID,
                     principal: thread.providerAccountPrincipal)
    }

    var continuationSourceTurnID: UUID? { currentTurnID }

    private func acceptsContinuation(_ id: UUID, starting: Bool = false) -> Bool {
        guard hydraAllowsAutomaticContinuation, !holdsFollowUpsForRecovery, !isRecoveringProviderTurn,
              let checkpoint = continuationCheckpoint, checkpoint.state == .claimed(continuationTurnID: id),
              checkpoint.principal != nil, checkpoint.owner == continuationOwner, let app, app.settings.autoContinueAfterLimit,
              let accountID = checkpoint.accountID, let account = app.providers.accounts.account(accountID),
              account.provider == checkpoint.provider, app.providers.isLiveAccount(account),
              app.providers.accountState(accountID).auth != .signedOut else { return false }
        if starting { return currentTurnID == id }
        return turns.last?.id == checkpoint.sourceTurnID
    }

    func sendClaimedContinuation(_ id: UUID) async {
        guard hydraAllowsAutomaticContinuation else { return }
        await startTurn(text: AutoContinue.continueMessage, attachments: [], continuationTurnID: id)
    }

    /// Retires the exhausted account's event generation before publishing the replacement binding.
    func bindAutomaticHandoff(_ intent: ContinuationHandoffIntent) -> Bool {
        guard let app, let thread, intent.continuesInSourceThread, intent.sourceThreadID == threadID,
              let checkpoint = continuationCheckpoint, checkpoint.pendingHandoff == intent,
              turns.last?.id == checkpoint.sourceTurnID, turns.last?.status == .failed,
              phase == .idle, !isReverting, !isRecoveringProviderTurn, !thread.isArchived,
              !thread.isHydraHead, !app.autoContinue.hasActiveHydraTeam(threadID),
              thread.provider == intent.destinationProvider,
              let account = app.providers.accounts.account(intent.destinationAccountID),
              account.provider == thread.provider, app.providers.isLiveAccount(account) else { return false }
        if limitOwner == checkpoint.owner {
            releaseSession(stop: true)
            app.updateThread(threadID) {
                $0.providerAccountID = intent.destinationAccountID
                $0.providerAccountPrincipal = intent.destinationPrincipal
                $0.providerSessionID = nil
                $0.providerResumeAt = nil
            }
            usage = nil
        } else {
            // Recovery can find the library already rebound and the draft still pending.
            guard thread.providerAccountID == intent.destinationAccountID,
                  thread.providerAccountPrincipal == intent.destinationPrincipal,
                  thread.providerSessionID == nil else { return false }
        }
        stageHandoffDraft(intent)
        handoffVisitedAccountIDs = intent.visitedAccountIDs
        return true
    }

    private func stageHandoffDraft(_ intent: ContinuationHandoffIntent, requiresManualSend: Bool = false) {
        guard persistedHandoffDraft != intent else { return }
        persistedHandoffDraft = intent
        stagedHandoffDraft = nil
        handoffRequiresManualSend = requiresManualSend
        guard !requiresManualSend else { return }
        // একই চ্যাটে আগে থেকেই থাকা ব্যক্তিগত খসড়াটি হ্যান্ডঅফের অংশ নয়।
        guard draft == ComposerDraft(id: draft.id), !isDictating else { return }
        draft = ComposerDraft(text: intent.draftText)
        stagedHandoffDraft = draft
    }

    // প্রথম সম্পাদনায় শুধু ম্যানুয়াল পাঠানোর সিদ্ধান্তটি রাখি। Undo করলে পুরোনো অনুমতি ফিরবে না।
    private func holdEditedHandoff() {
        guard let intent = persistedHandoffDraft, intent.autoStart else { return }
        stagedHandoffDraft = nil
        handoffRequiresManualSend = true
        if !DiskWriter.shared.requireManualHandoffSend(intent) {
            scheduleSave()
            app?.showToast("Could not save the manual send setting. Discard the recovered handoff before quitting.")
        }
    }

    func canSendHandoffTurn(_ intent: ContinuationHandoffIntent, automatic: Bool = true) -> Bool {
        if automatic {
            guard !handoffRequiresManualSend, !isDictating,
                  stagedHandoffDraft.map({ $0 == draft }) ?? intent.continuesInSourceThread else { return false }
        }
        guard phase == .idle, !isReverting, !isRecoveringProviderTurn, !historyWriteBlocked,
              persistedHandoffDraft == intent, intent.autoStart, intent.destinationThreadID == threadID,
              let thread, !thread.isArchived, thread.provider == intent.destinationProvider,
              thread.providerAccountID == intent.destinationAccountID else { return false }
        if intent.continuesInSourceThread {
            guard let checkpoint = continuationCheckpoint,
                  intent.destinationPrincipal == nil || thread.providerAccountPrincipal == intent.destinationPrincipal else { return false }
            return checkpoint.approvedHandoff == intent && checkpoint.pendingHandoff == nil
                && turns.last?.id == checkpoint.sourceTurnID && turns.last?.status == .failed
        }
        return turns.isEmpty && !hasSentPrompts
    }

    /// Commit the new local turn and consume its draft together, before the provider sees the prompt.
    private func claimHandoffTurn(_ turn: TurnRecord, userItem: TimelineItem,
                                  consuming intent: ContinuationHandoffIntent, automatic: Bool) -> Bool {
        saveRevision += 1
        var snapshot = snapshotForSave()
        snapshot.head.turns.append(turn)
        snapshot.head.items.append(userItem)
        snapshot.head.itemPositions?[userItem.id] = (itemPositions.values.max() ?? 0) + 1
        // ডিস্কে নতুন টার্ন আর তার সঙ্গে পাঠানো কিউ একসাথে বদলাই।
        snapshot.head.followUps = []
        guard DiskWriter.shared.claimHandoffTurn(snapshot, consuming: intent, automatic: automatic) else { return false }
        followUps.removeAll()
        acknowledgeSave(snapshot)
        let clearComposer = stagedHandoffDraft == draft
        stagedHandoffDraft = nil
        persistedHandoffDraft = nil
        handoffRequiresManualSend = false
        if clearComposer { draft = ComposerDraft() }
        continuationCheckpoint = nil
        return true
    }

    func sendHandoffTurnIfReady(attachments: [Attachment] = [], expected: ContinuationHandoffIntent? = nil,
                                mergedFollowUps: [FollowUpPrompt] = []) async {
        await ensureLoaded()
        guard let handoff = persistedHandoffDraft, expected == nil || expected == handoff,
              dispatchingHandoff != handoff, canSendHandoffTurn(handoff) else { return }
        guard followUps == mergedFollowUps, followUpEdit == nil else {
            appendNotice(.warning, "Review the queued work and unsent account handoff before continuing.")
            return
        }
        let outgoing = handoff.draftText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !outgoing.isEmpty || !attachments.isEmpty else { return }
        dispatchingHandoff = handoff
        defer { if dispatchingHandoff == handoff { dispatchingHandoff = nil } }
        await startTurn(text: outgoing, attachments: attachments, handoff: handoff, mergedFollowUps: mergedFollowUps)
    }

    private var hydraAllowsAutomaticContinuation: Bool {
        HydraGraphHeadLifecycle.allowsAutomaticContinuation(isGraphHead: thread?.hydra?.graphTaskID != nil)
    }

    private var nextAutomaticFollowUpIndex: Int? {
        guard !hasHandoffDraft else { return nil }
        if thread?.hydra?.graphTaskID != nil { return hydraGraphFollowUpPolicy.nextIndex(in: followUps) }
        return followUps.indices.first
    }

    private func hydraAllowsManualFollowUp(headID: UUID, batchID: UUID) -> Bool {
        guard let goal = persistedHydraGoal, goal.id == batchID else { return true }
        return goal.tasks.contains { task in
            !task.retainsLandingFence && task.attempts.contains { $0.binding.headID == headID && $0.result != nil }
        }
    }

    func writeContinuation(_ checkpoint: ContinuationCheckpoint, replacing expected: ContinuationCheckpoint?) async -> Bool {
        guard persistenceEnabled, !isLoadingHistory, !historyWriteBlocked, !writingContinuation,
              continuationCheckpoint == expected,
              let encoded = try? JSONEncoder.storage.encode(checkpoint),
              let intended = try? JSONDecoder.storage.decode(ContinuationCheckpoint.self, from: encoded) else { return false }
        writingContinuation = true
        defer { writingContinuation = false }
        continuationWriteUnconfirmed = true
        saveRevision += 1
        let revision = saveRevision
        var savedTurns: [ThreadTurnReference] = []
        let written: Bool
        if let expected {
            written = await DiskWriter.shared.compareAndUpdateContinuation(intended, threadID: threadID, replacing: expected)
        } else {
            var snapshot = snapshotForSave()
            snapshot.head.continuationCheckpoint = intended
            savedTurns = snapshot.head.turnIndex ?? []
            written = await DiskWriter.shared.compareAndWriteContinuation(snapshot, replacing: nil)
        }
        guard written, persistenceEnabled, continuationCheckpoint == expected else {
            continuationCheckpoint = await Storage.readContinuation(threadID)
            return false
        }
        continuationCheckpoint = intended
        continuationWriteUnconfirmed = false
        if expected == nil {
            lastSavedRevision = max(lastSavedRevision, revision)
            for reference in savedTurns {
                savedTurnRevisions[reference.id] = max(savedTurnRevisions[reference.id] ?? 0, reference.revision)
            }
        }
        return true
    }

    func scheduleSave() {
        guard persistenceEnabled, !historyWriteBlocked else { return }
        guard phase != .idle else {
            saveTask?.cancel()
            saveTask = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(800))
                guard !Task.isCancelled else { return }
                self?.saveNow()
            }
            return
        }
        // A running turn fires this after nearly every event it streams, and every save
        // rewrites the whole thread file, which runs to megabytes. While the turn runs its
        // events share one save every few seconds: the timer already running writes
        // whatever the thread holds by then, and `finishTurn` saves what is left. A long
        // thread waits longer, so no chat rewrites more than about 250 KB a second however
        // big it grows: five seconds up to a megabyte, twenty for five megabytes and more.
        guard saveTask == nil else { return }
        let bytes = DiskWriter.shared.lastWrittenSize(of: Storage.threadURL(threadID)) ?? 0
        let seconds = min(20, max(5, Double(bytes) / 250_000))
        saveTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            guard !Task.isCancelled else { return }
            self?.saveNow()
        }
    }

    private func commitProviderSnapshot() -> Bool {
        guard persistenceEnabled, !isLoadingHistory, !historyWriteBlocked else { return false }
        let snapshot = snapshotForSave()
        guard DiskWriter.shared.writeThreadSynchronously(snapshot) else { return false }
        acknowledgeSave(snapshot)
        return true
    }

    private func acknowledgeSave(_ snapshot: ThreadSave) {
        guard let revision = snapshot.head.saveRevision else { return }
        lastSavedRevision = max(lastSavedRevision, revision.sequence)
        for reference in snapshot.head.turnIndex ?? [] {
            savedTurnRevisions[reference.id] = max(savedTurnRevisions[reference.id] ?? 0, reference.revision)
        }
    }

    func saveNow() {
        // The timer that calls this is finished the moment it runs, so its handle goes
        // whatever happens below. Left standing across a skipped save, `scheduleSave` would
        // see a task already over and return, and nothing would be written until the turn
        // ended: the five-second bound on what a crash costs is exactly this handle.
        saveTask?.cancel()
        saveTask = nil
        // A save before the history is installed would write an empty thread over the file.
        guard persistenceEnabled, !isLoadingHistory, !historyWriteBlocked, saveRetryTask == nil else { return }
        flushDeltas(scheduleSave: false)
        // The periodic save fires every few seconds while a turn runs, even when the
        // turn's events changed nothing since the last write: skip the snapshot then.
        // `finishTurn` and friends still land on disk, as their mutations bump the
        // revision before the save below.
        guard saveRevision != lastSavedRevision else { return }
        let snapshot = snapshotForSave()
        let revision = snapshot.head.saveRevision?.sequence ?? saveRevision
        let url = Storage.threadURL(threadID)
        DiskWriter.shared.writeThread(snapshot) { [weak self] success in
            let reason = DiskWriter.shared.lastWriteError(of: url) ?? "the disk write failed"
            Task { @MainActor [weak self] in
                guard let self, self.persistenceEnabled else { return }
                if success {
                    self.acknowledgeSave(snapshot)
                    self.saveFailures = 0
                    self.saveRetryTask?.cancel()
                    self.saveRetryTask = nil
                    if let id = self.saveNoticeID {
                        self.remove(id)
                        self.saveNoticeID = nil
                        self.scheduleSave()
                    }
                } else if revision > self.lastSavedRevision {
                    if self.saveNoticeID == nil {
                        let item = TimelineItem(turnID: self.turnIDForNewRows, content: .notice(Notice(level: .warning, message: "Ensembyte couldn't save this chat to disk (\(reason)). It keeps trying.")))
                        self.saveNoticeID = item.id
                        self.append(item)
                    }
                    guard self.saveRetryTask == nil else { return }
                    let delay = [2, 5, 15, 60][min(self.saveFailures, 3)]
                    self.saveFailures += 1
                    self.saveRetryTask = Task { [weak self] in
                        try? await Task.sleep(for: .seconds(delay))
                        guard !Task.isCancelled, let self else { return }
                        self.saveRetryTask = nil
                        self.saveNow()
                    }
                }
            }
        }
    }

    /// The current document, or nil when the last save already holds it: quit writes
    /// only the threads that changed.
    func unsavedSnapshot() -> ThreadSave? {
        guard !isLoadingHistory, !historyWriteBlocked else { return nil }
        flushDeltas(scheduleSave: false)
        guard saveRevision != lastSavedRevision else { return nil }
        return snapshotForSave()
    }

    /// The shared "no in-flight work" core — the one list a new pending flag goes in.
    /// It is the exact set of conditions every quiescence check on this runtime
    /// hand-maintained, and each such check is this core plus its own small extras:
    /// `holdsOnlyPersistedState` adds what a fresh runtime would be missing (the
    /// session, the typed or mid-edit text, the commands in flight, the landing and
    /// merge), `isReadyForHydraMerge` adds that the last turn completed and no head
    /// is at work, and `canArchiveCompletedHeadHistory` adds the user-authored queues
    /// and the working heads. A flag added here is picked up by all three at once.
    var isQuiescent: Bool {
        phase == .idle && !isReverting && pendingSend == nil && !isLoadingHistory && !isRecoveringProviderTurn
            && hydraPendingReports.isEmpty && hydraBatches.isEmpty && hydraWaiting.isEmpty
            && !hydraFlushScheduled
    }

    /// Whether dropping this runtime loses nothing the saved document does not hold: no
    /// turn or session, nothing typed or mid-edit, nothing queued or owed to the lead,
    /// no landing under way or Hydra project fence to retain. Panel geometry and the head links of old tool rows are UI
    /// conveniences a fresh runtime starts without, as it does after a relaunch.
    var holdsOnlyPersistedState: Bool {
        isQuiescent
            && session == nil
            && continuationCheckpoint?.approvedHandoff?.continuesInSourceThread != true
            && draft.isEmpty && followUpEdit == nil && messageEdit == nil
            && approvals.isEmpty && questions.isEmpty
            && hydraLanding == nil && !isHydraMerging && headBudget == nil
            && !hydraGoalJournal.retainsEffectOwnership
            && streamBuffer.isEmpty
            && commandTrees.isEmpty && foreignCommandBases.isEmpty && commandSettles.isEmpty
    }

    func cancelPersistence() {
        hydraPublicationLaunchGate?.revoke()
        persistenceEnabled = false
        historyLoad?.cancel()
        historyLoad = nil
        saveRetryTask?.cancel()
        saveRetryTask = nil
        saveTask?.cancel()
        saveTask = nil
        flushDeltas(scheduleSave: false)
    }

    private func snapshotForSave() -> ThreadSave {
        flushDeltas(scheduleSave: false)
        // Positions remain stable when a row is deleted or inserted, so editing one
        // turn never makes all the following turn files dirty just to renumber them.
        itemPositions = RuntimeTranscriptPositions.filling(entries.map(\.id), existing: itemPositions)
        var head = ThreadDocument(threadID: threadID)
        let finished = turns.filter { $0.status != .running && $0.id != currentTurnID && $0.id != finishingTurnID }
        let finishedIDs = Set(finished.map(\.id))
        var dirty: [UUID: StoredTurn] = [:]
        head.turnIndex = finished.map { turn in
            if turnRevisions[turn.id] == nil { markTurnDirty(turn.id) }
            let revision = turnRevisions[turn.id] ?? 0
            if savedTurnRevisions[turn.id] != revision {
                dirty[turn.id] = StoredTurn(turn: turn, items: [], itemPositions: [:])
            }
            return ThreadTurnReference(id: turn.id, revision: revision)
        }
        head.itemPositions = [:]
        for entry in entries {
            if let id = entry.turnID, finishedIDs.contains(id) {
                if dirty[id] != nil {
                    dirty[id]?.items.append(entry.item)
                    dirty[id]?.itemPositions[entry.id] = itemPositions[entry.id]
                }
            } else {
                head.items.append(entry.item)
                head.itemPositions?[entry.id] = itemPositions[entry.id]
            }
        }
        head.turns = turns.filter { !finishedIDs.contains($0.id) }
        head.usage = usage
        head.continuation = continuation
        head.continuationCheckpoint = continuationCheckpoint
        head.handoffDraft = persistedHandoffDraft
        head.handoffRequiresManualSend = handoffRequiresManualSend ? true : nil
        head.handoffVisitedAccountIDs = handoffVisitedAccountIDs.isEmpty ? nil : handoffVisitedAccountIDs
        head.followUps = followUps
        head.hydraMerges = hydraMerges
        head.saveRevision = .init(writerID: saveWriterID, sequence: saveRevision)
        return ThreadSave(head: head, dirtyTurns: dirty, baseRevision: baseSaveRevision)
    }

    func snapshotForPersistence() -> ThreadDocument {
        flushDeltas(scheduleSave: false)
        var document = ThreadDocument(threadID: threadID)
        document.items = entries.map(\.item)
        document.turns = turns
        document.usage = usage
        document.continuation = continuation
        document.handoffVisitedAccountIDs = handoffVisitedAccountIDs.isEmpty ? nil : handoffVisitedAccountIDs
        document.followUps = followUps
        document.hydraMerges = hydraMerges
        return document
    }
}

private extension TimelineItem.Content {
    /// Appends streamed text to the payload in place, and says whether the payload took it.
    /// Binding the payload out of the enum while the enum still holds it left two
    /// references, so every flush copied the whole message before appending; releasing
    /// the enum's reference first keeps the string unique and the append amortized
    /// O(delta). Written through the entry's `item`, this is still one observed mutation.
    mutating func appendStreamed(_ text: String, kind: RuntimeStreamBuffer.Kind) -> Bool {
        switch (kind, self) {
        case (.message, .assistant(var message)):
            self = .todos(TodoList())
            message.text += text
            self = .assistant(message)
        case (.reasoning, .reasoning(var block)):
            self = .todos(TodoList())
            block.text += text
            self = .reasoning(block)
        case (.toolOutput, .tool(var call)):
            self = .todos(TodoList())
            call.appendOutput(text)
            self = .tool(call)
        case (.plan, .plan(var plan)):
            self = .todos(TodoList())
            plan.markdown += text
            self = .plan(plan)
        default:
            return false
        }
        return true
    }
}

// MARK: - Rehearsal

// MARK: - Voice

extension ThreadRuntime {
    /// The Codex session a voice call attaches to, started if it is not running yet.
    func codexSessionForVoice() async throws -> CodexSession {
        guard let app, let thread = app.thread(threadID), thread.provider == .codex else { throw VoiceRejection.wrongProvider }
        guard let project = app.project(thread.projectID) else { throw VoiceRejection.noProject }
        if let warmup { await warmup.value }
        await ensureModel(thread)
        let session = try await ensureSession(directory: thread.worktreePath ?? project.path)
        guard let codex = session as? CodexSession else { throw VoiceRejection.wrongProvider }
        return codex
    }

    /// A finished transcript segment of the call, kept in the timeline as the user's or the
    /// assistant's words: the chat is the call's transcript. One row per segment, so a
    /// repeated final replaces its row rather than adding another.
    func recordVoiceTranscript(itemID: String, role: VoiceRole, text: String) {
        let text = role == .assistant ? TextCleanup.withoutEmDashes(text.trimmed) : text.trimmed
        guard !text.isEmpty else { return }
        let id = "voice-" + itemID
        let content: TimelineItem.Content = switch role {
        case .user: .user(UserMessage(text: text))
        case .assistant: .assistant(AssistantMessage(text: text))
        }
        if let entry = entryIndex[id] {
            entry.item.content = content
            saveRevision += 1
        } else {
            append(TimelineItem(id: id, turnID: turnIDForNewRows, content: content))
        }
        app?.updateThread(threadID) { $0.updatedAt = .now }
        scheduleSave()
    }
}

extension ThreadRuntime {
    /// Starts a turn with no provider behind it, for the website captures: the user message
    /// lands, the working line appears, and `rehearse(_:)` then feeds the events a provider
    /// would. `touchedPaths` and `providerDiff` give the turn a diff for the changes tab.
    func rehearseTurn(_ text: String?, touchedPaths: [String] = [], providerDiff: String? = nil) {
        let turnIndex = (turns.map(\.index).max() ?? -1) + 1
        var turn = TurnRecord(index: turnIndex)
        turn.touchedPaths = touchedPaths.isEmpty ? nil : touchedPaths
        turn.providerDiff = providerDiff
        if let text {
            let userItem = TimelineItem(turnID: turn.id, content: .user(UserMessage(text: text)))
            turn.userItemID = userItem.id
            turns.append(turn)
            saveRevision += 1
            append(userItem)
        } else {
            turns.append(turn)
            saveRevision += 1
        }
        currentTurnID = turn.id
        // A new turn is a new plan, as `startTurn`'s: the mirror and its owner start fresh
        // and a late rewrite of the finished turn's list is dropped against the new owner.
        todos = .init()
        todosTurnID = nil
        planApprovalAnnouncedTurnID = nil
        hydraCurrentTurnTouchedPaths = Set(touchedPaths)
        phase = .running
        turnStartedAt = .now
        app?.updateThread(threadID) {
            $0.updatedAt = .now
            $0.lastStatus = .running
        }
    }

    /// The brief a head was given, once the provider says what it was: a user message at
    /// the top of a timeline that started without one.
    func rehearseBrief(_ text: String) {
        guard let turn = turns.last, turn.userItemID == nil else { return }
        let userItem = TimelineItem(turnID: turn.id, content: .user(UserMessage(text: text)))
        updateTurn(turn.id) { $0.userItemID = userItem.id }
        let entry = TimelineEntry(userItem)
        entries.insert(entry, at: 0)
        entryIndex[userItem.id] = entry
        saveRevision += 1
        scheduleSave()
    }

    func markLastTurnDispatchedForTesting() {
        guard let turnID = turns.last?.id else { return }
        updateTurn(turnID) { $0.dispatchedToProvider = true }
    }

    func simulateLostResumeRaceForTesting() async {
        // Flip phase to running before invoking startTurn with `isPausedResume: true`, verifying
        // synthetic resume markers never get pushed onto `followUps` when a race steals idle state.
        let savedPhase = phase
        phase = .running
        defer { phase = savedPhase }
        await startTurn(
            text: PausedTurnResumeBuilder.syntheticDisplayTitle,
            attachments: [],
            explicitGraphFollowUp: true,
            providerPromptOverride: "Continue task",
            isPausedResume: true
        )
    }

    func seedTurnForHydraTesting(
        baseCheckpoint: String?,
        endCheckpoint: String?,
        completedAt: Date? = .now,
        touchedPaths: [String] = [],
        editedPaths: [String]? = nil
    ) {
        var turn = TurnRecord(index: (turns.map(\.index).max() ?? -1) + 1)
        turn.status = .completed
        turn.completedAt = completedAt
        turn.baseCheckpoint = baseCheckpoint
        turn.endCheckpoint = endCheckpoint
        turn.touchedPaths = touchedPaths
        turns.append(turn)

        let toolPaths = editedPaths ?? touchedPaths
        if !toolPaths.isEmpty {
            let edits = toolPaths.map { FileEdit(path: $0, additions: 1, deletions: 0) }
            let item = TimelineItem(
                id: "hydra-seed-\(turn.id.uuidString)",
                turnID: turn.id,
                content: .tool(ToolCall(kind: .edit, title: "Seeded edits", edits: edits))
            )
            let entry = TimelineEntry(item)
            entries.append(entry)
            entryIndex[item.id] = entry
        }
    }

    func seedCompletedEntriesForTesting(count: Int) {
        guard count > 0 else { return }
        var turn = TurnRecord(index: (turns.map(\.index).max() ?? -1) + 1)
        turn.status = .completed
        turn.completedAt = .now
        turns.append(turn)
        for index in 0..<count {
            let item = TimelineItem(
                id: "seed-\(index)",
                turnID: turn.id,
                content: .assistant(AssistantMessage(text: "Seeded entry \(index)"))
            )
            let entry = TimelineEntry(item)
            entries.append(entry)
            entryIndex[item.id] = entry
        }
    }

    /// Attaches a synthetic session for test rehearsal through the live event pipeline.
    func rehearseSession(_ provider: any ProviderSession, identity: String? = nil) {
        session = provider
        sessionIdentity = identity ?? thread?.providerSessionID
        if let app, let thread = app.thread(threadID), let project = app.project(thread.projectID) {
            let directory = thread.worktreePath ?? project.path
            let account = try? app.providers.accounts.accountForSession(
                thread.provider, boundAccountID: thread.providerAccountID, resuming: thread.providerSessionID != nil
            )
            let hydra = Self.keepsHydraPolicyInSystemPrompt(thread.provider) ? app.hydraLaunch(for: thread) : nil
            let copilotLaunchMode: RuntimeMode? = thread.provider == .copilot && thread.runtimeMode == .auto ? .auto : nil
            sessionSignature = SessionSignature(
                provider: thread.provider,
                directory: directory,
                launchRuntimeMode: thread.provider == .cursor || thread.provider == .grok || thread.provider == .devin || thread.provider == .antigravity || thread.provider == .omp ? thread.runtimeMode : copilotLaunchMode,
                launchEffort: thread.provider == .claude || thread.provider == .antigravity ? app.providerEffort(for: thread) : nil,
                launchFast: thread.provider == .claude ? thread.fastMode : nil,
                launchModel: thread.provider == .antigravity ? thread.model : nil,
                launchInteraction: thread.provider == .antigravity || thread.provider == .omp ? thread.interactionMode : nil,
                hydra: hydra,
                antiSlopEnabled: app.settings.antiSlopEnabled,
                accountID: account?.id,
                credentialRevision: app.providers.credentialRevision(for: thread.provider)
            )
        }
        observe(provider)
    }

    /// One provider event, through the same path a live session's events take.
    func rehearse(_ event: ProviderEvent) {
        handle(event)
    }

    /// Tells the changes tab and the diff panel that the turn's diff changed.
    func noteDiffChanged() {
        diffRevision += 1
    }

    /// A summary computed for a turn recorded before summaries were stored with the turn
    /// (see `TurnFinishedBlock`): kept on the turn-end entry, so the thread's next open reads
    /// it instead of running git for every historical card again.
    func storeLegacyChanges(_ changes: FileChangeSummary, turnID: UUID) {
        guard let entry = entries.last(where: { $0.turnID == turnID && $0.kind == .turnEnd }),
              case .turnEnd(var summary) = entry.item.content, summary.changes == nil else { return }
        summary.changes = changes
        entry.item.content = .turnEnd(summary)
        scheduleSave()
    }
}
