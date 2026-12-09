/**
 * [INPUT]: Uses provider routes, thread runtimes, goal checkpoints, and Git worktrees.
 * [OUTPUT]: Prepares heads, resolves handoff ancestor unmerged teams, records landing intent and pre/post-landing checkpoints, gates graph worktree and patch effects, validates Mission Control worktree reveal ownership, and excludes recovery-owned copies from startup cleanup.
 * [POS]: Connects the lead's thread to its heads and owns their checkout preparation.
 * [PROTOCOL]: Update this header on change, then check AGENTS.md
 */
import SwiftUI
import Foundation

// Hydra's heads are threads: each one has a timeline of its own, sits in its lead's
// floating panel while it works, and drops under the lead in the sidebar once dismissed,
// like any helper. Every head is Ensembyte-run, whatever the lead's provider: it has a
// session of its own, in a copy of the checkout made for it, and its work lands in the
// lead's checkout the moment it reports. No head runs inside the lead's provider session.

/// What a head changed in its copy since the tree it started from: the patch itself, the
/// files it touches, and the tree the copy holds now, which becomes the head's new base
/// once the patch lands.
private struct HydraPatch: Sendable {
    var text: String
    var files: [HydraLanding.File]
    var droppedBuildOutputFiles: Int
    var after: String
}

private enum HydraCopyError: LocalizedError {
    case missingProject
    case invalidCheckout(String)
    case missingCommit(String)
    case checkpointRefused
    case creationFailed(path: String, reason: String)

    var errorDescription: String? {
        switch self {
        case .missingProject:
            "Select an existing project for the head."
        case .invalidCheckout(let path):
            "Open an accessible Git checkout at \(path) or select another project."
        case .missingCommit(let path):
            "Create an initial commit in \(path) before retrying."
        case .checkpointRefused:
            "The goal journal did not authorize the worktree. Inspect the checkpoint before resuming."
        case .creationFailed(let path, let reason):
            "Git could not prepare the worktree at \(path). Check the worktrees directory and Git error before retrying. \(reason)"
        }
    }
}

/// One capture of a checkout's working tree, shared by the heads sent out together.
/// The heads of one delegation block ask for it within milliseconds of each other:
/// without this each head would pay for its own capture and the last one would start
/// half a minute after the first. The capture is `Git.currentTree`, so after the first
/// head of a session the tree is the checkout's watch snapshot, walked only where git
/// saw it change rather than over the whole project. A capture stands for a few seconds
/// only, and a landing into the checkout throws it away, so no head ever starts from a
/// stale tree.
@MainActor
private enum HydraTreeCache {
    private struct Capture {
        var tree: String
        var commit: String
        var capturedAt: Date
        /// The generation the checkout was in when this was taken: a capture from before
        /// a landing stands for nothing now, however recently it was made.
        var generation: UInt64
    }

    /// How long a capture stands in for the checkout: long enough for one batch to go out
    /// on it, short enough that the next head sees the checkout as it is.
    private static let lifetime: TimeInterval = 3

    private static var captures: [String: Capture] = [:]
    /// Bumped by every invalidation: a capture that began in an earlier generation is
    /// neither stored nor joined, so a landing cannot be undone in the cache by a walk
    /// that was already under way when it happened.
    private static var generations: [String: UInt64] = [:]
    /// Captures under way with the generation they began in, so heads asking at the same
    /// moment wait for the one running rather than each starting another.
    private static var inFlight: [String: (generation: UInt64, task: Task<(tree: String, commit: String), any Error>)] = [:]

    static func capture(of checkout: String, with git: Git) async throws -> (tree: String, commit: String) {
        while true {
            try Task.checkCancellation()
            let generation = generations[checkout] ?? 0
            if let ready = captures[checkout], ready.generation == generation, Date.now.timeIntervalSince(ready.capturedAt) < lifetime {
                let current = try await git.currentTree()
                try Task.checkCancellation()
                guard (generations[checkout] ?? 0) == generation else { continue }
                if current == ready.tree { return (ready.tree, ready.commit) }
            }
            if let running = inFlight[checkout], running.generation == generation {
                let made = try await running.task.value
                try Task.checkCancellation()
                guard (generations[checkout] ?? 0) == generation else { continue }
                return made
            }
            let task = Task { () async throws -> (tree: String, commit: String) in
                // The incremental snapshot path: the watch hands back the tree already
                // captured when nothing was written since, and otherwise walks only the
                // directories that changed, with the event fence and the full-walk
                // fallback it keeps (see `WorkingTreeWatch`). It is the same tree a full
                // `captureTree` makes — untracked files, deletions, index changes and
                // worktree roots included — for a fraction of the cost on a big checkout.
                let tree = try await git.currentTree()
                // The commit is the heads' starting point and no branch ever sees it, so it
                // carries no head's name: several heads share this one.
                let commit = try await git.commitTree(tree, message: "Ensembyte: a Hydra head's starting point")
                return (tree, commit)
            }
            inFlight[checkout] = (generation, task)
            let made: (tree: String, commit: String)
            do {
                made = try await task.value
            } catch {
                // A capture that failed or was cancelled leaves nothing behind: the next
                // head starts one of its own rather than waiting on a dead task.
                if inFlight[checkout]?.task == task { inFlight[checkout] = nil }
                throw error
            }
            if inFlight[checkout]?.task == task { inFlight[checkout] = nil }
            // A landing moved the checkout on while this walked: the tree is not the one
            // the head was sent for, so it is neither stored nor returned and the walk is
            // simply made again. Landings are one at a time, so this does not spin.
            guard (generations[checkout] ?? 0) == generation else { continue }
            captures[checkout] = Capture(tree: made.tree, commit: made.commit, capturedAt: .now, generation: generation)
            return made
        }
    }

    /// The checkout changed under the capture: the next head captures it afresh, and a
    /// capture already under way is not trusted, whatever it comes back with.
    static func invalidate(_ checkout: String) {
        captures[checkout] = nil
        generations[checkout] = (generations[checkout] ?? 0) + 1
    }
}

/// What the watchdog over the Ensembyte-run heads remembers between looks (see
/// `AppModel.startHydraWatchdog`): its one loop, each head's tool count at the last
/// look, the heads it has labelled as thinking, and the heads it stopped, whose reports
/// open with why.
@MainActor
private enum HydraWatchdog {
    /// Drops remembered state for the heads that are not in `ids` (the running roster at
    /// the last look): a head that finished, was stopped or was deleted would otherwise sit
    /// in every table for the rest of the app's life, and each table would grow with the
    /// team's work instead of staying bounded by the heads at work.
    static func prune(ids: Set<UUID>) {
        toolCounts = toolCounts.filter { ids.contains($0.key) }
        labelled.formIntersection(ids)
        stalledHeadIDs.formIntersection(ids)
    }

    /// How often it looks.
    static let tick: Duration = .seconds(30)
    /// How long a head is quiet before it is called thinking, then stalled.
    static let thinkingAfter: TimeInterval = 180
    static let stalledAfter: TimeInterval = 600

    static var loop: Task<Void, Never>?
    static var toolCounts: [UUID: Int] = [:]
    static var labelled: Set<UUID> = []
    static var stalledHeadIDs: Set<UUID> = []

    static let stalledNote = "Stalled: no edits for 10 minutes; stopped by Ensembyte. Resend with a sharper brief."
}

extension AppModel {
    /// Whether a chat leads a team right now: Hydra on for the app (the master) and on
    /// for this chat's own switch, in a permission mode its provider suits (see
    /// `ProviderKind.suitsHydra`) or one the user switched it on in anyway. Helpers lead no
    /// team of their own.
    func hydraIsOn(_ thread: ChatThread) -> Bool {
        settings.hydraEnabled && thread.hydraEnabled && !thread.isHelper
            && (thread.provider.suitsHydra(in: thread.runtimeMode) || thread.hydraIgnoresPermissions)
    }

    /// A chat whose Hydra switch is on but that leads no team, because its provider's heads
    /// do not respect the chat's permission mode and the user has not said they do not mind.
    func hydraIsHeldByMode(_ thread: ChatThread) -> Bool {
        settings.hydraEnabled && thread.hydraEnabled && !thread.isHelper && !hydraIsOn(thread)
    }

    /// Why Hydra is off with a permission mode.
    static func hydraModeReason(_ provider: ProviderKind) -> String {
        "\(provider.displayName)'s heads run without asking permission."
    }

    /// Why Hydra went off with a permission mode, and that it need not stay off.
    static func hydraModeNote(_ provider: ProviderKind) -> String {
        "Hydra is off: \(hydraModeReason(provider)) You can still turn it on from the Hydra button."
    }

    /// Whether the provider defines the lead's Hydra policy at launch, in its system
    /// prompt, and switches its own sub-agent tool off there (Claude's Agent, Codex's
    /// collab agents, Copilot's task, omp's task via its gate), so a lead never runs heads
    /// inside its session. Every head is Ensembyte-run all the same; the other CLIs take the
    /// policy per message.
    static func hydraDefinesPolicyAtLaunch(_ provider: ProviderKind) -> Bool {
        provider == .claude || provider == .codex || provider == .copilot || provider == .omp
    }

    /// The pair a chat leads with: the one picked for it in the composer's model picker,
    /// for as long as the chat stays on that pair's provider. A chat with none leads its
    /// heads on its own model and effort; no pair applies to a chat on its own.
    func hydraPair(for thread: ChatThread) -> HydraPair? {
        guard let pair = settings.hydraPair(thread.hydraPairID), pair.provider == thread.provider else { return nil }
        return pair
    }

    /// The provider a pair's heads go out on, as far as this Mac can run it: a heads'
    /// provider that is not installed or is switched off would only fail every head, so the
    /// heads stay on the lead's provider until it is.
    func hydraHeadsProvider(of pair: HydraPair) -> ProviderKind {
        guard let provider = pair.workerProvider, provider != pair.provider,
              providers.countsAsInstalled(provider), settings.isEnabled(provider) else { return pair.provider }
        return provider
    }

    /// Why a pair's heads are not on the provider the pair names, in a sentence for the
    /// lead's timeline, or nil when they are. Read when heads go out, so the user hears
    /// once per job rather than never (the fallback used to be silent).
    func hydraHeadsFallbackNote(of pair: HydraPair) -> String? {
        guard let provider = pair.workerProvider, provider != pair.provider, hydraHeadsProvider(of: pair) == pair.provider else { return nil }
        let reason = providers.status(provider).isInstalled ? "is switched off in Settings" : "is not installed on this Mac"
        return "The pair's heads run on \(pair.provider.displayName) for now: \(provider.displayName) \(reason)."
    }

    /// The effort heads inherit from a lead when the pair leaves it open: a working
    /// effort when the lead thinks above it, since a head's brief is a bounded task and
    /// the lead keeps the judgement; the lead's own effort at the working rung or below,
    /// or on a scale the lead's word is not on; nil when the lead has none. The working
    /// rung is a literal medium when the model's scale has one, else the scale's own
    /// middle rung — Z.ai's low/high/max works out at high, which its API counts as the
    /// medium effort (see `ZaiSession.reasoningEffort`).
    static func hydraHeadsEffort(leadEffort: String?, scale: [String]) -> String? {
        guard let leadEffort, !leadEffort.isEmpty else { return nil }
        guard let lead = scale.firstIndex(of: leadEffort) else { return leadEffort }
        let working = scale.firstIndex(of: "medium") ?? (scale.isEmpty ? nil : (scale.count - 1) / 2)
        guard let working else { return leadEffort }
        return lead > working ? scale[working] : leadEffort
    }

    /// What the heads run on while the chat leads, or nil with Hydra off. Without a pair
    /// the heads inherit the chat's own model, and the effort as `hydraHeadsEffort`
    /// tempers it, and go out without a cap.
    func hydraLaunch(for thread: ChatThread) -> HydraLaunch? {
        guard hydraIsOn(thread) else { return nil }
        let refs = projects.map { HydraProjectRef(name: $0.name, path: $0.path) }
        let ownRefs = refs.filter { $0.path == project(thread.projectID)?.path } + refs.filter { $0.path != project(thread.projectID)?.path }
        let pair = hydraPair(for: thread)
        let headsProvider = pair.map(hydraHeadsProvider) ?? thread.provider
        let elsewhere = headsProvider != thread.provider
        // A pair's heads' model and effort are its heads' provider's words: with the heads
        // kept on the lead's provider because that one cannot run here, they mean nothing,
        // and the heads inherit the chat's own model and effort instead.
        let keepsModel = pair.map { !$0.sendsHeadsElsewhere || elsewhere } ?? true
        var label: String?
        if elsewhere {
            let model = providers.model(pair?.workerModel, for: headsProvider) ?? providers.defaultModel(for: headsProvider)
            label = "\(model?.shortName ?? pair?.workerModel ?? "the default model") on \(headsProvider.displayName)"
        }
        let pairEffort = keepsModel ? pair?.workerEffort : nil
        let workerEffort: String?
        if let pairEffort {
            workerEffort = pairEffort
        } else if settings.hydraTempersHeadEffort, !elsewhere {
            workerEffort = Self.hydraHeadsEffort(leadEffort: thread.effort, scale: providers.model(thread.model, for: thread.provider)?.efforts ?? [])
        } else {
            workerEffort = nil
        }
        // The heads' speed, when the pair picks one past the standard: kept only while the
        // model the heads run on still lists that tier (or its catalog has not loaded yet).
        let headsModel = keepsModel ? pair?.workerModel : nil
        let headsOption = providers.model(headsModel ?? (elsewhere ? nil : thread.model), for: headsProvider)
            ?? (elsewhere ? providers.defaultModel(for: headsProvider) : nil)
        let workerSpeed = (keepsModel ? pair?.workerSpeed : nil).flatMap { speed -> String? in
            guard speed != ModelSpeedTier.standardID else { return nil }
            guard let headsOption else { return speed }
            return headsOption.speeds.contains { $0.id == speed } ? speed : nil
        }
        return HydraLaunch(
            headsProvider: headsProvider,
            headsLabel: label,
            workerModel: headsModel,
            workerEffort: workerEffort,
            workerSpeed: workerSpeed,
            // The lower of the pair's cap and the Hydra page's; with neither, the heads run uncapped.
            maxHeads: [pair?.maxHeads, settings.hydraMaxHeads].compactMap { $0 }.min(),
            headProfiles: pair?.headProfiles ?? [],
            isolatesHeads: settings.hydraIsolateHeads,
            autoMerges: settings.hydraAutoMerge,
            reviewsHeads: settings.hydraReviewHeads,
            solo: thread.singleAgentMode,
            projects: ownRefs
        )
    }

    /// The per-chat Hydra switch: off kills heads for that chat only, on restores them
    /// (with the app-wide switch on). Each flip also saves the choice as the default
    /// new threads start with.
    func setHydra(_ on: Bool, for id: UUID) {
        guard let thread = thread(id) else { return }
        guard on else {
            updateThread(id) {
                $0.hydraEnabled = false
                $0.hydraIgnoresPermissions = false
            }
            settings.hydraDefaultEnabled = false
            existingRuntime(for: id)?.cancelWaitingHydraWork()
            return
        }
        let pair = settings.hydraPair(for: thread.provider, model: thread.model)
        updateThread(id) {
            $0.hydraEnabled = true
            $0.hydraPairID = pair?.id
            // Asked for in a mode that Hydra is off in by default: the user does not mind.
            $0.hydraIgnoresPermissions = !$0.provider.suitsHydra(in: $0.runtimeMode)
        }
        settings.hydraDefaultEnabled = true
        guard let pair else { return }
        if let lead = pair.orchestratorModel, lead != thread.model, providers.model(lead, for: thread.provider) != nil {
            updateThread(id) {
                $0.model = lead
                $0.effort = pair.orchestratorEffort ?? $0.effort
            }
        } else if let effort = pair.orchestratorEffort {
            updateThread(id) { $0.effort = effort }
        }
        if let thread = self.thread(id), let speed = hydraLeadSpeed(of: pair, option: providers.model(thread.model, for: thread.provider)) {
            updateThread(id) {
                $0.fastMode = speed.fastMode
                $0.speedTier = speed.tier
            }
        }
    }

    /// The heads a lead sent out, in the order they were sent out, in the panel or not:
    /// room limits, stop/clear and the running-head counts are about the team, not the
    /// panel, and in thread mode the heads never carry the panel flag. Read through the
    /// parent index and the heads' own cells, so the chat showing them is left alone when
    /// any other thread changes.
    func hydraHeads(of parentID: UUID) -> [ChatThread] {
        hydraTeam(of: parentID)
    }

    /// How many of a lead's Ensembyte-run heads are still at work.
    func runningEnsembyteHeads(of parentID: UUID) -> Int {
        hydraHeads(of: parentID).count { $0.hydra?.kind == .ensembyte && $0.hydra?.status == .running }
    }

    /// How many of a lead's heads are still at work, whatever their kind.
    func runningHydraHeads(of parentID: UUID) -> Int {
        hydraHeads(of: parentID).count { $0.hydra?.status == .running }
    }

    /// Bounds the continuation ancestor chain walked when carrying unmerged Hydra heads across handoffs.
    func handoffAncestors(of threadID: UUID) -> Set<UUID> {
        var visited = Set<UUID>()
        var current = thread(threadID)?.handoffSourceThreadID
        while let ancestorID = current,
              ancestorID != threadID,
              visited.count < ContinuationHandoffIntent.maxVisitedAccounts,
              visited.insert(ancestorID).inserted {
            current = thread(ancestorID)?.handoffSourceThreadID
        }
        return visited
    }

    /// The thread's own Hydra heads plus any unmerged finished heads inherited from exhausted
    /// ancestor chats that handed off work into this continuation thread.
    func hydraUnmergedTeam(of leadID: UUID) -> [ChatThread] {
        var heads = hydraTeam(of: leadID)
        var seenIDs = Set(heads.map(\.id))
        let ancestors = handoffAncestors(of: leadID)
        if !ancestors.isEmpty {
            for candidate in threads where !candidate.isArchived && candidate.isHydraHead && !seenIDs.contains(candidate.id) {
                guard let parentID = candidate.parentThreadID,
                      ancestors.contains(parentID),
                      let info = candidate.hydra,
                      info.mergedAt == nil,
                      info.status != .running,
                      info.landing?.patchPath == nil,
                      info.landing?.error == nil else { continue }
                heads.append(candidate)
                seenIDs.insert(candidate.id)
            }
        }
        return heads.sorted { ($0.hydra?.index ?? 0) < ($1.hydra?.index ?? 0) }
    }

    /// How many distinct files a merge could still send for this lead: the lead's
    /// own unmerged turns and every head (including unmerged heads inherited across handoffs)
    /// whose landing no merge has taken yet.
    /// Build output, paths under no sidebar project, and heads whose work was
    /// kept as a patch are left out. Feeds the merge-state note in front of
    /// the lead's messages, so it never says nothing changed while heads'
    /// files sit in the checkout.
    func hydraUnmergedFileCount(of leadID: UUID) -> Int {
        var paths = Set(
            existingRuntime(for: leadID)?.hydraUnmergedTurns
                .filter { $0.status != .running }
                .flatMap { $0.touchedPaths ?? [] } ?? []
        )
        for head in hydraUnmergedTeam(of: leadID) {
            // Only the head's own `mergedAt` says a merge took its work; a lead turn's
            // `hydraMerged` flag is not evidence of one, so no timestamp shortcut here.
            guard let info = head.hydra, info.mergedAt == nil, !(info.landing?.patchPath != nil || info.landing?.error != nil) else { continue }
            for file in info.landing?.files ?? [] { paths.insert(file.path) }
        }
        paths = paths.filter { path in !TouchedPaths.isBuildOutput(path) && projects.contains { TouchedPaths.relative(path, root: $0.path) != nil } }
        return paths.count
    }

    /// Every head a lead has sent out, in the panel or not, in the order they went.
    func hydraTeam(of parentID: UUID) -> [ChatThread] {
        children(of: parentID)
            .filter { !$0.isArchived && $0.isHydraHead }
            .sorted { ($0.hydra?.index ?? 0) < ($1.hydra?.index ?? 0) }
    }

    /// One group of the Agent Activity overview: a lead thread and the ids of the heads it
    /// has sent out, in the order they went. The overview's view builds a head's record
    /// from the id, so a write to one head costs that head's cell, not the library.
    struct HydraActivityGroup: Identifiable {
        let threadID: UUID
        let threadTitle: String
        let headIDs: [UUID]
        /// Whether one of the heads is at work, for the sort: working groups stand ahead.
        let anyHeadRunning: Bool

        var id: UUID { threadID }
    }

    /// The overview's groups, the way the overview shows them: leads with at least one
    /// head, working ones first, then title. The scan of the library is done once per
    /// revision of it and cached; re-renders on one head's write read the cache instead
    /// of walking every thread and team again.
    func hydraActivityGroups() -> [HydraActivityGroup] {
        let revision = threadsRevision
        if let cached = hydraActivityGroupsCache, cached.revision == revision {
            return cached.groups
        }
        var groups: [HydraActivityGroup] = []
        for thread in threads {
            guard !thread.isHydraHead else { continue }
            let heads = hydraTeam(of: thread.id).filter { $0.hydra != nil }
            guard !heads.isEmpty else { continue }
            groups.append(HydraActivityGroup(
                threadID: thread.id,
                threadTitle: thread.title.isEmpty ? "Untitled thread" : thread.title,
                headIDs: heads.map(\.id),
                anyHeadRunning: heads.contains { $0.hydra?.status == .running }
            ))
        }
        groups.sort { a, b in
            if a.anyHeadRunning != b.anyHeadRunning { return a.anyHeadRunning }
            return a.threadTitle.localizedStandardCompare(b.threadTitle) == .orderedAscending
        }
        hydraActivityGroupsCache = (revision, groups)
        return groups
    }

    /// The names of a lead's Ensembyte-run heads still at work, other than `excluding`.
    func workingHydraHeadNames(of parentID: UUID, excluding: Set<Int> = []) -> [String] {
        hydraHeads(of: parentID)
            .filter { $0.hydra?.kind == .ensembyte && $0.hydra?.status == .running && !excluding.contains($0.hydra?.index ?? -1) }
            .compactMap { $0.hydra?.persona.name }
    }

    /// The checkout a lead works in: its worktree, else the project folder.
    private func hydraCheckout(of lead: ChatThread) -> String? {
        lead.worktreePath ?? project(lead.projectID)?.path
    }

    /// The project a delegation entry sends its head to: the chat's own with no name, a
    /// sidebar project by name or by path (the path itself or one inside it), or any
    /// folder on this Mac inside a git repository, which joins the sidebar. Nil when the
    /// name matches nothing.
    func hydraProject(named reference: String?, for lead: ChatThread, allowsRegistration: Bool = true) -> Project? {
        guard let reference, !reference.trimmed.isEmpty else { return project(lead.projectID) }
        let expanded = (reference as NSString).expandingTildeInPath
        if let named = projects.first(where: { $0.name.caseInsensitiveCompare(expanded) == .orderedSame }) { return named }
        let standard = (expanded as NSString).standardizingPath
        let inside = projects.filter {
            TouchedPaths.relative(expanded, root: $0.path) != nil
                || ($0.path as NSString).standardizingPath == standard
        }
        if let best = inside.max(by: { $0.path.count < $1.path.count }) { return best }
        guard allowsRegistration, expanded.hasPrefix("/") else { return nil }
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: expanded, isDirectory: &isDir), isDir.boolValue else { return nil }
        var dir = (expanded as NSString).standardizingPath
        while true {
            if FileManager.default.fileExists(atPath: dir + "/.git") {
                return addProject(at: URL(fileURLWithPath: dir, isDirectory: true))
            }
            if dir == "/" { return nil }
            dir = (dir as NSString).deletingLastPathComponent
            if dir.isEmpty { dir = "/" }
        }
    }

    /// The checkout a head's copy is made from and its work lands in: the lead's own for
    /// a head in the lead's project, else the head's project folder.
    private func hydraCheckout(of head: ChatThread, lead: ChatThread) -> String? {
        head.projectID == lead.projectID ? hydraCheckout(of: lead) : project(head.projectID)?.path
    }

    // MARK: - Sending heads out

    /// Sends out a head with a session of its own, on the pair's model and effort. With
    /// isolation on and a git repository to copy, the head first gets a worktree of its
    /// own, made as it is from the checkout of the project the delegation names (the
    /// lead's own when it names none); otherwise it works in that checkout itself.
    /// `brief` writes the prompt once it is known where the head works. A `profile`
    /// naming one of the pair's head profiles runs the head on that profile's model,
    /// effort and provider instead of the pair's shared worker fields.
    @discardableResult

    /// Returns true when the given thread uses the nested-thread mode for Hydra heads
    /// (no floating panel) rather than the default floating panel.
    func isThreadMode(for threadID: UUID) -> Bool {
        thread(threadID)?.hydraThreadMode ?? false
    }

    /// Switches a thread between floating-panel mode and nested-thread mode.
    /// In thread mode the panel stays hidden and heads appear as child threads
    /// in the sidebar.
    func setHydraThreadMode(_ threadMode: Bool, for threadID: UUID) {
        let previous = isThreadMode(for: threadID)
        guard previous != threadMode else { return }
        withAnimation(.spring(response: 0.38, dampingFraction: 0.78)) {
            updateThread(threadID) {
                $0.hydraThreadMode = threadMode
                // In thread mode, always show helpers expanded so heads are visible
                // in the sidebar. Leave the user's folding preference alone when
                // switching back to floating mode.
                if threadMode { $0.foldsHelpers = false }
            }
            // A panel hidden by the eye button stays out of the chrome row in thread
            // mode; without a reset it would be unreopenable once the mode flips back.
            if threadMode { runtime(for: threadID).isHydraPanelHidden = false }
        }
    }

    /// Returns true when the given thread is in single-agent mode: no Hydra heads ever
    /// go out for it, even if the lead writes a delegation block. The work stays in the
    /// thread, like a plain chat.
    func isSingleAgentMode(for threadID: UUID) -> Bool {
        thread(threadID)?.singleAgentMode ?? false
    }

    /// Switches a thread between ordinary Hydra mode and single-agent mode. In single-agent
    /// mode no heads go out for the thread; the panel visibility is reset so the heads
    /// surface is shown (a solo thread keeps a panel it simply never fills).
    func setSingleAgentMode(_ on: Bool, for threadID: UUID) {
        let previous = isSingleAgentMode(for: threadID)
        guard previous != on else { return }
        withAnimation(.spring(response: 0.38, dampingFraction: 0.78)) {
            updateThread(threadID) { $0.singleAgentMode = on }
            if on {
                let lead = runtime(for: threadID)
                lead.isHydraPanelHidden = false
                lead.cancelWaitingHydraWork()
            }
        }
    }

    /// The same provider route insertion uses, resolved before a caller reserves capacity.
    func plannedHydraHeadProvider(from parentID: UUID, profile: String?) -> ProviderKind? {
        guard let parent = thread(parentID) else { return nil }
        return hydraHeadRoute(from: parent, profile: profile).provider
    }

    private func hydraHeadRoute(from parent: ChatThread, profile: String?) -> (launch: HydraLaunch?, profile: HydraHeadProfile?, provider: ProviderKind) {
        let launch = hydraLaunch(for: parent)
        let routed = profile.flatMap { launch?.profile(named: $0) }
        return (launch, routed, routed?.provider ?? launch?.headsProvider ?? parent.provider)
    }

    @discardableResult
    func spawnEnsembyteHead(
        from parentID: UUID,
        task: String,
        origin: HydraHeadInfo.Origin,
        attachments: [Attachment] = [],
        batchID: UUID? = nil,
        preferredIndex: Int? = nil,
        project: String? = nil,
        profile: String? = nil,
        expectedProvider: ProviderKind? = nil,
        graphTaskID: String? = nil,
        graphHeadID: UUID? = nil,
        brief: @escaping @Sendable (HydraPersona, HydraPrompts.Workplace) -> String
    ) -> ChatThread? {
        guard !isSingleAgentMode(for: parentID) else {
            runtime(for: parentID).appendHydraNote("This thread is in single-agent mode, so no heads go out: the work stays in this thread.")
            return nil
        }
        // A capture run is recorded with its defaults wiped, and nothing on the head-launch
        // path reads CaptureRun: ungated, a lead whose capture state has hydra on would
        // spawn real heads, run real worktrees and land real patches into the capture's
        // storage folder. So a capture never launches a real head; the head's place in the
        // lead's timeline is a note, and this is the one point every launch goes through.
        guard !CaptureRun.isEnabled else {
            runtime(for: parentID).appendHydraNote("This app is in a capture run, so no heads go out: the work stays in this thread.")
            return nil
        }
        guard let head = insertHydraHead(
            from: parentID, task: task, origin: origin, batchID: batchID, preferredIndex: preferredIndex,
            project: project, profile: profile, expectedProvider: expectedProvider,
            graphTaskID: graphTaskID, graphHeadID: graphHeadID
        ) else { return nil }
        Task {
            await startEnsembyteHead(head.id, attachments: attachments, brief: brief)
        }
        return head
    }

    private func insertHydraHead(
        from parentID: UUID,
        task: String,
        origin: HydraHeadInfo.Origin,
        batchID: UUID?,
        preferredIndex: Int?,
        project: String?,
        profile: String?,
        expectedProvider: ProviderKind?,
        graphTaskID: String?,
        graphHeadID: UUID?
    ) -> ChatThread? {
        let requiresIsolatedWorktree = graphTaskID != nil
        if requiresIsolatedWorktree {
            guard let graphHeadID, batchID != nil, thread(graphHeadID) == nil else { return nil }
        }
        guard let parent = thread(parentID) else { return nil }
        let (launch, routed, headsProvider) = hydraHeadRoute(from: parent, profile: profile)
        if requiresIsolatedWorktree, launch == nil {
            runtime(for: parentID).appendHydraNote("Hydra: this chat no longer allows Hydra heads. Check its Hydra and permission settings before retrying.")
            return nil
        }
        if let expectedProvider, expectedProvider != headsProvider {
            runtime(for: parentID).appendHydraNote("Hydra: the head's provider changed from \(expectedProvider.displayName) to \(headsProvider.displayName). Resolve the provider route before retrying.")
            return nil
        }
        let resolved = hydraProject(named: project, for: parent, allowsRegistration: !requiresIsolatedWorktree)
        if requiresIsolatedWorktree, let reference = project, !reference.trimmed.isEmpty, resolved == nil {
            runtime(for: parentID).appendHydraNote("Hydra: no project named \(reference) is authorized in the sidebar. Open the project before retrying.")
            return nil
        }
        // A lead with no heads left starts the roster over. The count would otherwise
        // climb for the life of the chat, and a lead that has sent out twenty-five heads
        // over a morning would name its next one "Hank 2" with one head in the panel.
        let sequential = hydraTeam(of: parentID).isEmpty ? 0 : parent.hydraSpawnCount
        // A delegation that announced its head by name is authoritative: the spawned head
        // carries exactly the announced roster name, so "Sent Gus" never spawns Otto.
        // Two heads sharing one index would merge each other's reports, so a name a
        // finished head of the team already carries goes to the next round of that name
        // ("Tova" is done, so this one is "Tova 2"), and a name a head still at work
        // carries, or an unknown one, falls back to the next free head in order. The team
        // counts finished heads too, so the fallback skips every index a pinned head ever
        // took: the counter alone would name a second Tova. The spawn count moves past
        // the index the fallback used, and by one for a pin, so ordering and future
        // names never shift for a pin: "Gus" on a fresh team does not make the next head
        // "Ezra 2".
        let team = hydraTeam(of: parentID)
        let taken = Set(team.compactMap { $0.hydra?.index })
        let rounds = HydraRoster.personas.count
        var pinned: Int?
        if let base = preferredIndex, base >= 0 {
            var candidate = base
            while taken.contains(candidate), team.contains(where: { $0.hydra?.index == candidate && $0.hydra?.isFinished == true }) {
                candidate += rounds
            }
            if !taken.contains(candidate) { pinned = candidate }
        }
        var fallback = sequential
        while taken.contains(fallback) { fallback += 1 }
        let index = pinned ?? fallback
        updateThread(parentID) { $0.hydraSpawnCount = max((pinned == nil ? index : sequential) + 1, parent.hydraSpawnCount + 1) }
        let persona = HydraRoster.persona(at: index)
        let target = resolved ?? self.project(parent.projectID)
        let sameProject = target?.id == parent.projectID
        if let reference = project, !reference.trimmed.isEmpty, resolved == nil {
            let fallback = self.project(parent.projectID)?.name ?? "this chat's project"
            runtime(for: parentID).appendHydraNote("Hydra: no project named \(reference) is in the sidebar or on this Mac, so \(persona.name) works in \(fallback).")
        }

        // A head goes out on the pair's heads' provider, which may not be the lead's: there
        // it runs the pair's model or that provider's default, and the lead's model and
        // effort mean nothing to it.
        let elsewhere = headsProvider != parent.provider
        var head = ChatThread(
            projectID: target?.id ?? parent.projectID,
            provider: headsProvider,
            model: routed?.model ?? launch?.workerModel ?? (elsewhere ? providers.defaultModel(for: headsProvider)?.id : parent.model),
            effort: routed?.effort ?? launch?.workerEffort ?? (elsewhere ? nil : parent.effort),
            // ChatThread resolves the inherited mode to one the head's provider supports.
            runtimeMode: requiresIsolatedWorktree ? parent.runtimeMode : .fullAccess,
            fastMode: false
        )
        if let graphHeadID { head.id = graphHeadID }
        // A Ensembyte-run head runs at the pair's heads' speed, when its model has that tier:
        // its own session launches and sends its turns on it, like any chat's fast mode.
        if let speed = launch?.workerSpeed,
           providers.model(head.model, for: headsProvider)?.speeds.contains(where: { $0.id == speed }) ?? false {
            head.fastMode = true
            head.speedTier = speed
        }
        head.parentThreadID = parentID
        // In thread mode a head is a nested thread, never a panel member: the panel
        // surfaces stay out of the lead's chat entirely.
        head.isInPanel = !isThreadMode(for: parentID)
        if sameProject, !requiresIsolatedWorktree {
            head.worktreePath = parent.worktreePath
            head.branch = parent.branch
        }
        if task.isEmpty {
            head.title = persona.name
        } else if !sameProject, let target {
            head.title = "\(persona.name) · \(TextCleanup.singleLine(task, limit: 60)) · \(target.name)"
        } else {
            head.title = "\(persona.name) · \(TextCleanup.singleLine(task, limit: 60))"
        }
        // A routed head wears its profile in the title: "Hank · audit the parser · deep".
        if let routed { head.title += " · \(routed.name)" }
        head.hasCustomTitle = true
        var info = HydraHeadInfo(index: index, task: task, kind: .ensembyte, origin: origin)
        info.tracksProviderHistory = true
        info.profile = routed?.name
        info.batchID = batchID
        info.graphTaskID = graphTaskID
        info.canStop = true
        head.hydra = info
        insertThread(head)

        // A new head brings the panel back and takes the stage, unless the lead
        // thread is in thread mode (heads appear as nested child threads).
        let leadRuntime = runtime(for: parentID)
        if !isThreadMode(for: parentID) {
            leadRuntime.isHydraPanelHidden = false
            leadRuntime.hydraSelectedHeadID = head.id
        }
        return head
    }

    /// Prepares the checkout before sending the head its brief.
    private func startEnsembyteHead(
        _ id: UUID,
        attachments: [Attachment],
        brief: @Sendable (HydraPersona, HydraPrompts.Workplace) -> String
    ) async {
        guard let head = thread(id), let info = head.hydra, info.status == .running else { return }
        let requiresIsolatedWorktree = info.graphTaskID != nil
        let isolationDisabled = "Isolated worktrees are disabled. Select Own copy in Hydra settings before retrying."
        if requiresIsolatedWorktree, !settings.hydraIsolateHeads {
            finishHydraHead(id, status: .failed, summary: isolationDisabled)
            return
        }
        guard let parentID = head.parentThreadID, let lead = thread(parentID),
              let checkout = hydraCheckout(of: head, lead: lead) else {
            if requiresIsolatedWorktree {
                finishHydraHead(id, status: .failed, summary: "The head has no project checkout. Select an existing project before retrying.")
            }
            return
        }
        // A head on another provider than its lead, with no model chosen for it, runs that
        // provider's default: the catalogue it comes from may not have loaded yet.
        if head.provider != lead.provider, head.model == nil {
            await providers.loadCatalog(head.provider)
            if thread(id)?.hydra?.status == .running, let model = providers.defaultModel(for: head.provider)?.id {
                updateThread(id) { $0.model = model }
            }
        }
        guard thread(id)?.hydra?.status == .running else { return }
        var workplace = HydraPrompts.Workplace.shared(path: checkout)
        do {
            try checkHydraPreparation(id)
            if settings.hydraIsolateHeads {
                let copy = try await makeHydraCopy(for: head, of: checkout, requiresIsolatedWorktree: requiresIsolatedWorktree)
                guard thread(id) != nil else {
                    if !requiresIsolatedWorktree { try? await Git(checkout).removeWorktree(at: copy.path) }
                    return
                }
                // A stop during Git creation still leaves the copy attached for normal cleanup.
                updateThread(id) {
                    $0.worktreePath = copy.path
                    $0.branch = nil
                }
                updateHydraHead(id) { $0.baseTree = copy.tree }
                workplace = .ownCopy(path: copy.path)
            }
            try checkHydraPreparation(id)
        } catch HydraCopyError.checkpointRefused {
            finishHydraHead(id, status: .failed, summary: HydraCopyError.checkpointRefused.localizedDescription)
            return
        } catch is CancellationError {
            finishHydraHead(id, status: .interrupted, summary: "The head was stopped before its brief was sent.")
            return
        } catch {
            guard thread(id)?.hydra?.status == .running else { return }
            if requiresIsolatedWorktree {
                finishHydraHead(id, status: .failed, summary: "The head could not start in an isolated worktree. \(error.localizedDescription)", retryPreparation: true)
                return
            }
        }
        if requiresIsolatedWorktree, !settings.hydraIsolateHeads {
            finishHydraHead(id, status: .failed, summary: isolationDisabled)
            return
        }
        if requiresIsolatedWorktree {
            guard let batchID = info.batchID, let currentLead = thread(parentID), hydraIsOn(currentLead),
                  !currentLead.isArchived, !isSingleAgentMode(for: parentID),
                  currentLead.runtimeMode == lead.runtimeMode,
                  let leadRuntime = existingRuntime(for: parentID),
                  await leadRuntime.startOwnedHydraAttempt(headID: id, batchID: batchID),
                  !Task.isCancelled, thread(id)?.hydra?.status == .running,
                  let latestLead = thread(parentID), hydraIsOn(latestLead), !latestLead.isArchived,
                  !isSingleAgentMode(for: parentID), latestLead.runtimeMode == currentLead.runtimeMode else {
                finishHydraHead(id, status: .interrupted, summary: "The task is no longer owned by an active graph.")
                return
            }
        }
        let headRuntime = runtime(for: id)
        // The brief goes out now, so the head's execution begins now: whatever it waited
        // for before this (a slot, a queue, a copy of the checkout) is not its work. An
        // earlier interval is cleared, so a head steered on for another turn is timed on
        // this one.
        updateHydraHead(id) {
            $0.executionStartedAt = .now
            $0.executionFinishedAt = nil
        }
        let headBrief = brief(info.persona, workplace)
        headRuntime.sendHydraBrief(headBrief, attachments: attachments)
    }

    private func checkHydraPreparation(_ id: UUID) throws {
        try Task.checkCancellation()
        guard thread(id)?.hydra?.status == .running else { throw CancellationError() }
    }

    /// Creates a detached worktree from the checkout's current tree, including local edits.
    private func makeHydraCopy(
        for head: ChatThread,
        of checkout: String,
        requiresIsolatedWorktree: Bool
    ) async throws -> (path: String, tree: String) {
        guard let info = head.hydra, let project = project(head.projectID) else { throw HydraCopyError.missingProject }
        // A head's work landing in the checkout right now finishes first, so the copy
        // starts from the checkout whole rather than half-way through a patch.
        if let parentID = head.parentThreadID { await existingRuntime(for: parentID)?.hydraLanding?.value }
        try checkHydraPreparation(head.id)
        let git = Git(checkout)
        guard await git.isRepository() else { throw HydraCopyError.invalidCheckout(checkout) }
        guard await git.hasCommits() else { throw HydraCopyError.missingCommit(checkout) }
        try checkHydraPreparation(head.id)
        let folder = project.name.replacingOccurrences(of: " ", with: "-").lowercased()
        let name = info.persona.name.replacingOccurrences(of: " ", with: "-").lowercased()
        let identity = head.id.uuidString.lowercased()
        let directory = requiresIsolatedWorktree ? "hydra-\(identity)" : "\(folder)-\(name)-\(identity.prefix(8))"
        let url = Storage.worktreesDirectory.appendingPathComponent(directory, isDirectory: true)
        var createdReservation = false
        do {
            let target: GitLandingTarget?
            if requiresIsolatedWorktree {
                target = try await git.hydraLandingTarget()
            } else {
                target = nil
            }
            // Heads share a capture of the same checkout, but each worktree is created separately.
            let capture = try await HydraTreeCache.capture(of: checkout, with: git)
            try checkHydraPreparation(head.id)
            if requiresIsolatedWorktree {
                guard let target, let leadID = head.parentThreadID, let batchID = info.batchID,
                      let leadRuntime = existingRuntime(for: leadID),
                      let verified = try? await git.hydraLandingTarget(),
                      verified.reference == target.reference, verified.identity == target.identity,
                      verified.head == target.head,
                      await leadRuntime.recordHydraGraphBinding(
                        headID: head.id, batchID: batchID,
                        binding: .init(projectID: head.projectID, worktreePath: url.path, baseCommit: capture.commit,
                                       landingDestination: Self.hydraCanonicalCheckout(checkout), landingReference: target.reference,
                                       landingIdentity: target.identity, landingHead: target.head)
                      ) else { throw HydraCopyError.checkpointRefused }
                try checkHydraPreparation(head.id)
                try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
                createdReservation = true
            }
            try await git.addDetachedWorktree(at: url.path, commit: capture.commit)
            return (url.path, capture.tree)
        } catch {
            if createdReservation {
                HydraGraphHeadLifecycle.discardEmptyWorktreeReservation(at: url)
            }
            if error is CancellationError { throw CancellationError() }
            if case HydraCopyError.checkpointRefused = error { throw error }
            if !createdReservation || !FileManager.default.fileExists(atPath: url.path) {
                try checkHydraPreparation(head.id)
            }
            throw HydraCopyError.creationFailed(path: url.path, reason: error.localizedDescription)
        }
    }

    func updateHydraHead(_ id: UUID, _ change: (inout HydraHeadInfo) -> Void) {
        updateThread(id) { thread in
            guard var info = thread.hydra else { return }
            change(&info)
            thread.hydra = info
        }
    }

    // MARK: - Reporting back

    /// A head is done: its status and report land on it, and its lead hears about it. The
    /// report is relayed by the lead's runtime, which waits for the rest of a batch.
    func finishHydraHead(
        _ id: UUID, status: TurnStatus, summary: String?, landing: HydraLanding? = nil,
        retryPreparation: Bool = false
    ) {
        guard let head = thread(id), let info = head.hydra, !info.isFinished else { return }
        // A head the watchdog stopped tells its lead why, ahead of whatever it had said.
        var summary = summary
        let watchdogStopped = HydraWatchdog.stalledHeadIDs.remove(id) != nil
        if watchdogStopped {
            summary = [HydraWatchdog.stalledNote, summary ?? ""].filter { !$0.isEmpty }.joined(separator: "\n\n")
        }
        let outcome: HydraHeadInfo.Status = switch status {
        case .completed: .completed
        case .failed: .failed
        case .interrupted: .stopped
        case .running: .running
        }
        // The progress the head reported while it ran lands on the record now, once.
        let live = existingRuntime(for: id)
        let stopReason: HydraGoalCheckpoint.StopReason?
        if status != .interrupted {
            stopReason = nil
        } else if watchdogStopped {
            stopReason = .watchdog
        } else if live?.hydraGraphHeadLifecycle.isReportingInterruptedWork == true {
            stopReason = .budget
        } else {
            stopReason = live?.hydraGraphStopReason ?? .cancelled
        }
        updateHydraHead(id) {
            $0.status = outcome
            $0.summary = summary ?? $0.summary
            $0.finishedAt = .now
            if info.graphTaskID != nil { $0.canStop = false }
            if let landing { $0.landing = landing }
            if let live {
                // The clock that actually stopped the head wins: its reason lands on
                // the record instead of the other clock's "Thinking for N min…" label,
                // which may still be showing. A head that finished on its own carries
                // only the live label, as before.
                if let reason = live.hydraLastStopReason ?? live.hydraActivity { $0.activity = reason }
                $0.toolCalls = max($0.toolCalls, live.hydraToolCalls)
                $0.tokens = max($0.tokens, live.hydraTokens)
                // The reason has landed; a next turn of this head's starts without it.
                live.hydraLastStopReason = nil
            }
        }
        if info.graphTaskID != nil { live?.hydraGraphHeadLifecycle.settle() }
        // Opt-in: a finished head leaves the panel on its own, for the sidebar under its
        // lead, instead of waiting for "Clear finished heads". Running heads stay put. It
        // goes once its panel has played the head's finish (see `HydraPanel.finishHold`),
        // not the instant it is done, and only if it is still there to clear.
        if settings.hydraAutoClearFinished {
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(HydraPanel.finishHold + 0.2))
                guard let self, let head = self.thread(id), head.isInPanel, head.hydra?.isFinished == true else { return }
                self.updateThread(id) { $0.isInPanel = false }
                if let parentID = head.parentThreadID {
                    let leadRuntime = self.runtime(for: parentID)
                    if leadRuntime.hydraSelectedHeadID == id { leadRuntime.hydraSelectedHeadID = nil }
                    if leadRuntime.hydraPoppedHeadID == id { leadRuntime.hydraPoppedHeadID = nil }
                    leadRuntime.hydraAutoPopHeld.remove(id)
                    leadRuntime.hydraAutoPanelDocks[id] = nil
                    leadRuntime.panelStackOrder.removeAll { $0 == .auto(id) }
                }
            }
        }
        guard let parentID = head.parentThreadID, let finished = thread(id)?.hydra else { return }
        let leadRuntime = runtime(for: parentID)
        let copyPath = info.hasOwnCopy ? head.worktreePath : nil
        leadRuntime.hydraHeadFinished(
            head.id, info: finished, status: outcome, summary: summary, landing: landing,
            copyPath: copyPath, retryPreparation: retryPreparation, graphStopReason: stopReason
        )
        // The copy goes back only once the lead has the report, and only from a head that
        // finished: a head that was stopped or that failed hands its report the path to
        // its copy, where its half-done work is, and that folder has to still be there
        // when the lead reads it. Those copies go when the heads are cleared by hand, or
        // when the head is steered on for another turn.
        if settings.hydraAutoClearFinished, outcome == .completed, info.graphTaskID == nil {
            releaseHydraCopy(of: id)
        }
    }

    /// A Ensembyte-run head's turn ended: its last reply is its report, and the work in its
    /// copy lands in the lead's checkout before the lead hears of it.
    func hydraHeadTurnFinished(_ head: ChatThread, status reportStatus: TurnStatus) {
        guard let info = head.hydra, info.kind == .ensembyte else { return }
        // The turn is over, whatever it did: the time its execution took is readable now,
        // apart from the wait in front of the landing that follows.
        updateHydraHead(head.id) { $0.executionFinishedAt = .now }
        let headRuntime = existingRuntime(for: head.id)
        let status = headRuntime?.hydraGraphHeadLifecycle.workOutcome(reportStatus: reportStatus) ?? reportStatus
        // The turn that just closed. A failure is read against it alone, so an error an
        // earlier turn left behind can never be reported as this one's cause.
        let turnID = headRuntime?.turns.last(where: { $0.completedAt != nil })?.id
        // The error this turn itself recorded. Only an error-level notice in the current
        // turn counts: a warning, a note, or tool output is no failure cause.
        let error: String? = if let headRuntime, let turnID {
            headRuntime.entries.last(where: { entry in
                guard entry.turnID == turnID, case .notice(let note) = entry.item.content else { return false }
                return note.level == .error
            }).flatMap { entry -> String? in
                guard case .notice(let note) = entry.item.content else { return nil }
                return note.message
            }
        } else { nil }
        // A completed turn's report is its last reply, as ever. A failed turn's prose is
        // output it did not finish, so it is read from this turn alone.
        let spoken = headRuntime?.entries.last(where: { entry in
            guard case .assistant(let message) = entry.item.content else { return false }
            return status != .failed || (turnID != nil && entry.turnID == turnID && !message.text.trimmed.isEmpty)
        })
            .flatMap { entry -> String? in
                guard case .assistant(let message) = entry.item.content else { return nil }
                return message.text
            } ?? ""
        let report = status == .failed ? Self.failedTurnReport(error: error, partial: spoken) : spoken
        if let headRuntime {
            let tools = headRuntime.entries.count { $0.kind == .tool }
            updateHydraHead(head.id) { $0.toolCalls = tools }
        }
        // An API session is memory only, and keeping it is what lets the head be steered
        // on with its brief and its work still in mind. Normally a process goes now;
        // an eligible Codex completion keeps its exact session through landing/archive.
        // Setting off, failed turns and retry paths retain the immediate-stop behavior.
        let historySession = status == .completed ? headRuntime?.retainCodexHeadSessionForHistory() : nil
        if !head.provider.isAPIKeyBased, historySession == nil { headRuntime?.stopHeadSessionAfterProviderHistory() }
        // A head that died at the door, before a tool ran (the agent's own store locked
        // while several started at once, or its process gone before a word), is started
        // again on its brief after a short pause rather than reported as failed: the lead
        // never hears of a head that only stumbled on the way out. Two more goes, then it
        // reports the failure.
        // Classified on the turn's error, never on the prose it left behind: a head that
        // did say something before it fell over is past the door, and partial output is
        // no launch failure.
        if info.graphTaskID == nil, status == .failed, Self.isLaunchFailure(error ?? ""), let headRuntime,
           headRuntime.entries.contains(where: { $0.kind == .tool }) == false,
           hydraHeadRetries[head.id, default: 0] < 2,
           let brief = headRuntime.entries.first(where: { $0.kind == .user }).flatMap({ entry -> String? in
               guard case .user(let message) = entry.item.content else { return nil }
               return message.text
           }) {
            hydraHeadRetries[head.id, default: 0] += 1
            let attempt = hydraHeadRetries[head.id, default: 0]
            let pause = Double(attempt) * 2 + Double(info.index % 4) * 0.5
            Task {
                try? await Task.sleep(for: .seconds(pause))
                // Stopped from the panel, or steered on by hand, meanwhile: leave it.
                guard let headRuntime = existingRuntime(for: head.id), !headRuntime.isRunning,
                      thread(head.id)?.hydra?.status == .running else { return }
                headRuntime.draft = ComposerDraft(text: brief, attachments: [])
                headRuntime.send()
            }
            return
        }
        Task {
            defer {
                if let headRuntime, let historySession {
                    Task { await headRuntime.stopCompletedCodexHeadSession(historySession) }
                }
            }
            if info.graphTaskID != nil, let parentID = head.parentThreadID, let batchID = info.batchID,
               let current = thread(head.id), current.providerAccountID != nil || current.providerSessionID != nil {
                guard let leadRuntime = existingRuntime(for: parentID),
                      await leadRuntime.recordHydraGraphBinding(
                        headID: head.id, batchID: batchID,
                        binding: .init(providerAccountID: current.providerAccountID, providerSessionID: current.providerSessionID)
                      ) else {
                    finishHydraHead(head.id, status: .failed, summary: "The provider identity could not be saved. The head's worktree was retained.")
                    return
                }
            }
            // Only finished work lands: a stopped or failed head keeps its half-done edits
            // in its copy, where a later turn can carry on from them.
            var landing: HydraLanding?
            if status == .completed, info.hasOwnCopy { landing = await landHydraHead(head.id) }
            // Landing takes seconds, and minutes behind a queue or a lead mid-turn. The
            // user may have steered the head on from the panel in that time: it is at work
            // again, so it is not finished. Marking it so would hand the lead a report for
            // a turn still running and give back the copy the head's tools are writing
            // into. It reports again when this new turn ends.
            guard !Task.isCancelled, existingRuntime(for: head.id)?.isRunning != true else { return }
            // The head reported; a report arriving on an already-finished head (the user
            // steered it on from the panel) goes to the lead as a fresh one.
            if thread(head.id)?.hydra?.isFinished == true {
                guard info.graphTaskID == nil else { return }
                updateHydraHead(head.id) { $0.status = .running }
            }
            let failedLanding = info.graphTaskID != nil && status == .completed && landing?.settledCleanly != true
            let outcome: TurnStatus = failedLanding ? .failed : status
            let summary = !failedLanding ? report : ["The graph head did not land cleanly.", report]
                .filter { !$0.isEmpty }.joined(separator: "\n\n")
            finishHydraHead(head.id, status: outcome, summary: summary, landing: landing)
            if outcome == .completed, let headRuntime, let historySession {
                headRuntime.archiveCodexHeadHistory(completion: historySession)
            }
        }
    }

    /// What the lead hears of a head's failed turn: the error the turn recorded, ahead of
    /// anything the head managed to say. Its prose is named as partial output rather than
    /// passed off as the finished report, and a turn that recorded no error says so.
    private static func failedTurnReport(error: String?, partial: String) -> String {
        var parts = [error ?? "The turn failed without a recorded error."]
        let partial = partial.trimmed
        if !partial.isEmpty { parts.append("Partial output before the failure:\n\n\(partial)") }
        return parts.joined(separator: "\n\n")
    }

    /// Whether a head's failure report is the agent failing to get going at all, rather
    /// than anything about the task: its store locked, no session, or the process gone.
    private static func isLaunchFailure(_ report: String) -> Bool {
        let text = report.lowercased()
        return ["database is locked", "database locked", "sqlite_busy", "did not start a session", "the agent exited", "stopped unexpectedly"]
            .contains { text.contains($0) }
    }

    /// Carries what changed in a head's copy since its base into the lead's checkout: the
    /// patch between the two trees, applied there, three-way where the checkout has moved
    /// on. What lands moves the base forward, so a head steered on later lands only what
    /// is new; a patch that will not apply is kept as a file and the base stays.
    ///
    /// The patch is read from the head's own copy, which nothing else is touching, so
    /// heads finishing together prepare theirs side by side. Writing into the checkout is
    /// the part that goes one at a time: two patches at once would leave the later one
    /// judged against files the earlier was still changing. A patch over a file the lead
    /// is editing this very turn waits for the lead to come to rest first (see
    /// `waitForSettledCheckout`); the others do not wait for it.
    private func landHydraHead(_ id: UUID) async -> HydraLanding {
        var landing = HydraLanding()
        guard let head = thread(id), let parentID = head.parentThreadID else {
            landing.error = "The lead for this head is unavailable."
            return landing
        }
        if head.hydra?.graphTaskID != nil,
           head.hydra?.hasOwnCopy != true || head.worktreePath.map({ FileManager.default.fileExists(atPath: $0) }) != true {
            landing.error = "The head's owned worktree is unavailable."
            return landing
        }
        let snapshot: HydraPatch?
        do {
            snapshot = try await prepareHydraPatch(id)
        } catch {
            landing.error = error.localizedDescription
            return landing
        }
        guard let prepared = snapshot else {
            if let info = head.hydra, info.graphTaskID != nil,
               await recordHydraLandingIntent(for: id, parentID: parentID, info: info) == nil {
                landing.error = "The goal journal did not authorize the no-change landing."
            }
            return landing
        }
        landing.files = prepared.files
        landing.droppedBuildOutputFiles = prepared.droppedBuildOutputFiles
        await waitForSettledCheckout(parentID, paths: prepared.files.map(\.path))
        let leadRuntime = runtime(for: parentID)
        let previous = leadRuntime.hydraLanding
        let applied = Task<HydraLanding, Never> {
            await previous?.value
            return await self.applyHydraHead(id, landing: landing, patch: prepared)
        }
        leadRuntime.hydraLanding = Task { _ = await applied.value }
        return await applied.value
    }

    /// A head's work as a patch against the tree its copy started from, with the files it
    /// touches. Nil where the head changed nothing or has no copy to compare.
    private func prepareHydraPatch(_ id: UUID) async throws -> HydraPatch? {
        guard let head = thread(id), let info = head.hydra, let base = info.baseTree, let copy = head.worktreePath else { return nil }
        let copyGit = Git(copy)
        let after = try await copyGit.captureTree()
        guard after != base else { return nil }
        let work = try await Self.hydraWork(in: copyGit, from: base, to: after)
        guard !work.paths.isEmpty else { return nil }
        let text = try await copyGit.diff(from: base, to: after, binary: true, paths: work.paths)
        guard !text.isEmpty else { return nil }
        // A binary patch runs to megabytes, and parsing it counts every line: off the
        // main actor, so the chat keeps streaming while a head lands.
        return await Task.detached(priority: .utility) {
            let files = DiffParser.parse(text).map {
                HydraLanding.File(path: $0.path, additions: $0.additions, deletions: $0.deletions)
            }
            return HydraPatch(
                text: text,
                files: files,
                droppedBuildOutputFiles: work.droppedBuildOutputFiles,
                after: after
            )
        }.value
    }

    private static func hydraCanonicalCheckout(_ path: String) -> String {
        URL(fileURLWithPath: path).resolvingSymlinksInPath().standardizedFileURL.path
    }

    static func hydraLandingMatches(
        _ binding: HydraGoalCheckpoint.AttemptBinding, projectID: UUID, worktreePath: String?, checkout: String
    ) -> Bool {
        worktreePath != nil && projectID == binding.projectID && worktreePath == binding.worktreePath
            && hydraCanonicalCheckout(checkout) == binding.landingDestination
    }

    private func recordHydraLandingIntent(for id: UUID, parentID: UUID, info: HydraHeadInfo) async -> GitLandingTarget? {
        guard let batchID = info.batchID, let leadRuntime = existingRuntime(for: parentID),
              let goal = leadRuntime.persistedHydraGoal, goal.id == batchID,
              let binding = goal.tasks.first(where: { $0.id == info.graphTaskID })?.attempts.last?.binding,
              binding.headID == id, let base = binding.baseCommit, let destination = binding.landingDestination,
              let reference = binding.landingReference, let identity = binding.landingIdentity,
              let head = binding.landingHead,
              isCurrentHydraLandingDestination(id: id, parentID: parentID, binding: binding),
              (try? await Git(destination).commitHash(of: base)) == base,
              let target = try? await Git(destination).hydraLandingTarget(),
              target.reference == reference, target.identity == identity, target.head == head,
              !Task.isCancelled, thread(id)?.hydra?.status == .running,
              await leadRuntime.recordHydraGraphLanding(headID: id, batchID: batchID),
              isCurrentHydraLandingDestination(id: id, parentID: parentID, binding: binding) else { return nil }
        return target
    }

    private func isCurrentHydraLandingDestination(
        id: UUID, parentID: UUID, binding: HydraGoalCheckpoint.AttemptBinding
    ) -> Bool {
        guard let head = thread(id), let lead = thread(parentID), let current = hydraCheckout(of: head, lead: lead) else {
            return false
        }
        return Self.hydraLandingMatches(binding, projectID: head.projectID, worktreePath: head.worktreePath, checkout: current)
    }

    /// The files a head changed in its copy between two trees that are its work: build
    /// output and tool caches (see `TouchedPaths.isBuildOutput`) are left out, and
    /// counted. They are cut from the list before any patch is made rather than from the
    /// patch afterwards: a copy that built the app holds hundreds of megabytes of them
    /// where the project's .gitignore missed them, which was minutes of git, and as much
    /// memory, for a patch of a few source files. A Command Code head writes its taste
    /// file into its copy on every run, so without this every one of them "changed
    /// something".
    private static func hydraWork(in copyGit: Git, from base: String, to after: String) async throws -> (paths: [String], droppedBuildOutputFiles: Int) {
        let changes = try await copyGit.output(["diff", "--no-renames", "--name-only", "-z", base, after, "--"])
        let changed = changes.split(separator: "\0").map(String.init)
        let paths = changed.filter { !TouchedPaths.isBuildOutput($0) }
        return (paths, changed.count - paths.count)
    }

    /// Waits for the lead's checkout to be a safe place to write: the lead is not in the
    /// middle of a turn that has already edited one of `paths` (a three-way merge would
    /// leave conflict markers in a file the lead is still writing), and the team's work is
    /// not on its way to the remote. Gives up after half an hour and lands anyway, so a
    /// head's work is never lost to a lead that never comes to rest.
    private func waitForSettledCheckout(_ parentID: UUID, paths: [String]) async {
        guard let leadRuntime = existingRuntime(for: parentID) else { return }
        // The runtime keeps the files the lead's current turn has touched, so the check is
        // a set intersection rather than a walk of the turn's timeline on every look: the
        // landing waits here up to half an hour, at four looks a second.
        let wanted = Set(paths)
        let deadline = Date.now.addingTimeInterval(30 * 60)
        while Date.now < deadline {
            let busy = leadRuntime.phase != .idle && !wanted.isEmpty
                && !wanted.isDisjoint(with: leadRuntime.hydraCurrentTurnTouchedPaths)
            guard busy || leadRuntime.isHydraMerging else { return }
            // A cancelled task's sleep throws at once, without suspending: swallowing
            // that would turn this into a tight loop on the main actor for the rest of
            // the half hour, with the whole app frozen behind it. The landing goes ahead
            // instead, as it does at the deadline.
            guard (try? await Task.sleep(for: .milliseconds(250))) != nil else { return }
        }
    }

    private func applyHydraHead(_ id: UUID, landing: HydraLanding, patch: HydraPatch) async -> HydraLanding {
        var landing = landing
        guard let head = thread(id), let info = head.hydra,
              let parentID = head.parentThreadID, let lead = thread(parentID), let checkout = hydraCheckout(of: head, lead: lead) else {
            landing.error = "The checkout for this head is unavailable."
            return landing
        }
        if info.graphTaskID != nil, info.status != .running {
            landing.error = "This graph head was stopped before landing its work."
            return landing
        }
        // The application begins here, after the queue in front of it has cleared (the
        // caller waits for the previous landing first), and ends when this returns, however
        // it goes. A landing that never got this far keeps neither stamp, so an unreadable
        // interval is not mistaken for a fast one.
        updateHydraHead(id) { $0.landingStartedAt = .now; $0.landingFinishedAt = nil }
        defer { updateHydraHead(id) { $0.landingFinishedAt = .now } }
        let checkoutGit = Git(checkout)
        // A rebase or a merge is half done in the checkout: a patch laid on top of that
        // would be impossible to tell from the operation's own conflicts, and resolving
        // either would lose the other. The work waits as a patch file instead.
        guard !(await checkoutGit.hasOperationInProgress()) else {
            landing.patchPath = keepHydraPatch(patch.text, of: info, headID: head.id)
            landing.error = "a rebase or merge is underway in the checkout, or its git state cannot be read"
            noteHydraLanding(landing, of: info, to: parentID)
            return landing
        }
        var protectedTarget: GitLandingTarget?
        var expectedTree: String?
        if info.graphTaskID != nil {
            guard let target = await recordHydraLandingIntent(for: id, parentID: parentID, info: info),
                  let refreshedHead = thread(id), let refreshedLead = thread(parentID),
                  let refreshedCheckout = hydraCheckout(of: refreshedHead, lead: refreshedLead),
                  Self.hydraCanonicalCheckout(refreshedCheckout) == Self.hydraCanonicalCheckout(checkout),
                  !Task.isCancelled, thread(id)?.hydra?.status == .running,
                  let originalTree = try? await checkoutGit.captureTree(),
                  let predictedTree = try? await checkoutGit.expectedHydraLandingTree(from: originalTree,
                                                                                      patch: patch.text, target: target),
                  (try? await checkoutGit.captureTree()) == originalTree,
                  (try? target.validate()) != nil,
                  !Task.isCancelled, thread(id)?.hydra?.status == .running,
                  existingRuntime(for: id)?.hydraGraphHeadLifecycle.beginLanding() == true else {
                landing.error = "The graph head could not confirm ownership before applying its patch."
                return landing
            }
            protectedTarget = target
            expectedTree = predictedTree
            updateHydraHead(id) { $0.canStop = false }
        }
        let patchPaths = patch.files.map(\.path)
        let preDirtyPaths: [String]?
        if patchPaths.isEmpty {
            preDirtyPaths = []
        } else if await checkoutGit.hasCommits() {
            if let preTree = try? await checkoutGit.captureTree(paths: patchPaths),
               let dirty = try? await checkoutGit.changedPaths(from: "HEAD", to: preTree) {
                let patchSet = Set(patchPaths)
                preDirtyPaths = dirty.filter { patchSet.contains($0) }.sorted()
            } else {
                // Fail closed when pre-landing checkout dirtiness cannot be determined.
                preDirtyPaths = nil
            }
        } else {
            let checkoutURL = URL(fileURLWithPath: checkout)
            preDirtyPaths = patchPaths.filter {
                FileManager.default.fileExists(atPath: checkoutURL.appendingPathComponent($0).path)
            }.sorted()
        }
        var verifiedResultTree: String?
        do {
            landing.conflicts = try await checkoutGit.apply(patch.text, landingTarget: protectedTarget)
            if let protectedTarget, let expectedTree, let batchID = info.batchID,
               let leadRuntime = existingRuntime(for: parentID),
               landing.conflicts.isEmpty {
                guard let tree = try? await checkoutGit.hydraLandingResult(expected: expectedTree, target: protectedTarget),
                      await leadRuntime.recordHydraGraphBinding(headID: id, batchID: batchID, binding: .init(resultTree: tree))
                else {
                    _ = await leadRuntime.markHydraGraphLandingUncertain(headID: id, batchID: batchID)
                    landing.error = "The patch outcome could not be checkpointed. Inspect the retained worktree."
                    HydraTreeCache.invalidate(checkout)
                    return landing
                }
                verifiedResultTree = tree
            }
            // Only a clean landing moves the base. With conflict markers in the checkout
            // the work is not settled, so the head keeps its whole diff: steered on, it
            // offers all of it again rather than leaving the unresolved part to nobody.
            if landing.conflicts.isEmpty {
                updateHydraHead(id) { $0.baseTree = patch.after }
                if !patchPaths.isEmpty {
                    landing.preLandingDirtyPaths = preDirtyPaths
                    landing.landedAt = .now
                    if let verifiedResultTree {
                        landing.landedCheckpoint = verifiedResultTree
                    } else {
                        landing.landedCheckpoint = try? await checkoutGit.captureTree(paths: patchPaths)
                    }
                }
            }
        } catch let rejected as GitLandingTarget.Rejected {
            landing.error = rejected.localizedDescription
        } catch {
            if info.graphTaskID != nil, let batchID = info.batchID, let leadRuntime = existingRuntime(for: parentID) {
                _ = await leadRuntime.markHydraGraphLandingUncertain(headID: id, batchID: batchID)
            }
            landing.patchPath = keepHydraPatch(patch.text, of: info, headID: head.id)
            landing.error = error.localizedDescription
        }
        // The checkout has moved, so the next head captures it afresh rather than starting
        // from the tree this patch just changed.
        HydraTreeCache.invalidate(checkout)
        // The lead's changes tab and diff panel now show the head's work too.
        existingRuntime(for: parentID)?.noteDiffChanged()
        noteHydraLanding(landing, of: info, to: parentID)
        return landing
    }

    /// Keeps a patch that could not be applied as a file beside the others, and hands back
    /// where it went; nil when even that failed.
    private func keepHydraPatch(_ text: String, of info: HydraHeadInfo, headID: UUID) -> String? {
        let slug = info.persona.name.replacingOccurrences(of: " ", with: "-").lowercased()
        let url = Storage.patchesDirectory.appendingPathComponent("\(slug)-\(headID.uuidString.lowercased().prefix(8)).patch")
        guard (try? text.write(to: url, atomically: true, encoding: .utf8)) != nil else { return nil }
        return url.path
    }

    /// A landing that did not go cleanly says so in the lead's timeline: conflict markers
    /// and kept patches are otherwise only a few words in a head's row, and the lead is
    /// told not to look at git status, so nobody would see them.
    private func noteHydraLanding(_ landing: HydraLanding, of info: HydraHeadInfo, to parentID: UUID) {
        guard let leadRuntime = existingRuntime(for: parentID) else { return }
        let name = info.persona.name
        if !landing.conflicts.isEmpty {
            let files = landing.conflicts.map { "`\($0)`" }.joined(separator: ", ")
            // Worded as what happens next, not as damage: the lead settles the markers
            // before anything goes out, so the reader has nothing to do.
            leadRuntime.appendHydraNote("""
            \(name)'s work landed; the lead is settling a conflict in \(landing.conflicts.count == 1 ? "1 file" : "\(landing.conflicts.count) files").
            \(files)

            The checkout had moved on where \(name) was working, so the merge was three-way and left markers in \(landing.conflicts.count == 1 ? "this file" : "these files"). The lead resolves them before the work goes out; nothing to do on your side.
            """)
        }
        if let path = landing.patchPath {
            let files = landing.files.map { "`\($0.path)`" }.joined(separator: ", ")
            leadRuntime.appendHydraNote("""
            \(name)'s work did not land and was kept as a patch.
            \(files)

            \(landing.error.map { "Why it did not land: \($0).\n\n" } ?? "")Apply it with `git apply --3way \(path)` and settle what conflicts.
            """)
        }
    }

    // MARK: - Stopping and clearing

    /// Stops a head where it runs: its own turn. A native head from an older version is
    /// long gone with the session it ran in, and is only marked stopped.
    func stopHydraHead(_ id: UUID) {
        guard let head = thread(id), let info = head.hydra, !info.isFinished else { return }
        guard existingRuntime(for: id)?.hydraGraphHeadLifecycle.canStop != false else {
            if let parentID = head.parentThreadID {
                existingRuntime(for: parentID)?.appendHydraNote("\(info.persona.name) is applying its patch. The result will be recorded when Git finishes.")
            }
            return
        }
        switch info.kind {
        case .ensembyte:
            if let headRuntime = existingRuntime(for: id), headRuntime.isRunning {
                headRuntime.interrupt()
            } else {
                // Not started yet, its copy still being made: it never will.
                finishHydraHead(id, status: .interrupted, summary: nil)
            }
        case .native:
            finishHydraHead(id, status: .interrupted, summary: nil)
        }
    }

    /// Stops every head of a lead's still at work.
    func stopAllHydraHeads(of parentID: UUID) {
        existingRuntime(for: parentID)?.cancelWaitingHydraWork()
        for head in hydraHeads(of: parentID) where head.hydra?.status == .running {
            stopHydraHead(head.id)
        }
    }

    /// Clears the panel: finished heads move under the lead in the sidebar, and the panel
    /// stays out of the way until the next head starts. Running heads keep working.
    func dismissHydraHeads(of parentID: UUID) {
        clearFinishedHydraHeads(of: parentID)
        let leadRuntime = runtime(for: parentID)
        leadRuntime.isHydraPanelHidden = true
        leadRuntime.hydraSelectedHeadID = nil
        leadRuntime.hydraPoppedHeadID = nil
        leadRuntime.hydraAutoPopHeld.removeAll()
        leadRuntime.hydraAutoPanelDocks.removeAll()
        leadRuntime.panelStackOrder.removeAll { if case .auto = $0 { return true }; return false }
    }

    /// Finished heads leave the panel for the sidebar, and give their copies back.
    func clearFinishedHydraHeads(of parentID: UUID) {
        for head in hydraHeads(of: parentID) where head.hydra?.isFinished == true {
            updateThread(head.id) { $0.isInPanel = false }
            releaseHydraCopy(of: head.id)
        }
    }

    /// Removes the copy of the checkout a head worked in. Its work has landed, or its
    /// patch is kept; a head talked to afterwards works in the checkout itself.
    func releaseHydraCopy(of id: UUID) {
        // Every caller, including manual panel clearing, must keep the session and
        // its working directory alive until provider history has finished changing.
        Task { [weak self] in
            guard let self else { return }
            await existingRuntime(for: id)?.waitForProviderHistory()
            releaseHydraCopyAfterHistory(of: id)
        }
    }

    private func releaseHydraCopyAfterHistory(of id: UUID) {
        guard let head = thread(id), let info = head.hydra, info.hasOwnCopy, let copy = head.worktreePath,
              info.graphTaskID == nil, let project = project(head.projectID) else { return }
        // A head back at work keeps its copy: `git worktree remove --force` on the folder
        // its tools are writing into would take the work with it.
        let runtime = existingRuntime(for: id)
        guard runtime?.isRunning != true, runtime?.hydraGraphHeadLifecycle.canStop != false else { return }
        // Work that never landed lives only in the copy, and the head's report points the
        // lead at it. It is kept as a patch before the folder goes.
        let unlanded = info.status != .completed || info.landing == nil
        let base = info.baseTree
        let name = info.persona.name
        // The session's tools are rooted in the copy; the next turn starts a fresh one.
        existingRuntime(for: id)?.stopSession()
        updateThread(id) {
            $0.worktreePath = nil
            $0.branch = nil
        }
        updateHydraHead(id) { $0.baseTree = nil }
        Task {
            if unlanded, let base { await self.keepHydraCopyAsPatch(id, name: name, copy: copy, base: base) }
            try? await Git(project.path).removeWorktree(at: copy)
        }
    }

    /// Writes what a head changed in its copy but never landed to a patch file, and tells
    /// the lead where it went. Nothing to keep where the copy holds no changes of its own.
    private func keepHydraCopyAsPatch(_ id: UUID, name: String, copy: String, base: String) async {
        let copyGit = Git(copy)
        // A copy that differs from its base only by build output, or by the cache the
        // head's own tool wrote there, holds no work of the head's: nothing to keep, and
        // nothing to tell the lead. Sixteen heads cleared together once put sixteen of
        // these notes into the lead's chat over five minutes, for 4 GB of build output.
        guard let after = try? await copyGit.captureTree(), after != base,
              let work = try? await Self.hydraWork(in: copyGit, from: base, to: after), !work.paths.isEmpty,
              let patch = try? await copyGit.diff(from: base, to: after, binary: true, paths: work.paths), !patch.isEmpty else { return }
        let slug = name.replacingOccurrences(of: " ", with: "-").lowercased()
        let url = Storage.patchesDirectory.appendingPathComponent("\(slug)-\(id.uuidString.lowercased().prefix(8))-unlanded.patch")
        guard (try? patch.write(to: url, atomically: true, encoding: .utf8)) != nil else { return }
        guard let parentID = thread(id)?.parentThreadID, let leadRuntime = existingRuntime(for: parentID) else { return }
        leadRuntime.appendHydraNote("""
        \(name)'s unfinished work was kept as a patch before its copy was cleared.
        \(url.path)

        Nothing of it had landed in your checkout. Apply it with `git apply --3way \(url.path)` if you still want it.
        """)
    }

    // MARK: - Watchdog

    /// Keeps an eye on the Ensembyte-run heads at work, every half minute. One quiet for
    /// three minutes (no tool, no word of a reply) says so in its row, "Thinking for 3
    /// min…", rather than sitting on its last tool; one quiet for ten with nothing edited
    /// and no tool since the last look has stalled, and is stopped the way the panel's
    /// Stop stops it, with a report that opens by telling the lead why (see
    /// `finishHydraHead`). One loop for the app; calling this again does nothing.
    func startHydraWatchdog() {
        guard HydraWatchdog.loop == nil else { return }
        HydraWatchdog.loop = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: HydraWatchdog.tick)
                guard let self else { return }
                self.watchHydraHeads()
            }
        }
    }

    /// One look at the heads: the label goes on and comes off, a stalled head is stopped.
    private func watchHydraHeads() {
        var toolCounts: [UUID: Int] = [:]
        var running: Set<UUID> = []
        for head in threads where head.isHydraHead && head.hydra?.kind == .ensembyte && head.hydra?.status == .running {
            guard let headRuntime = existingRuntime(for: head.id), headRuntime.isRunning else { continue }
            let idle = headRuntime.hydraIdleSeconds
            let tools = headRuntime.hydraToolCalls
            toolCounts[head.id] = tools
            running.insert(head.id)
            if idle >= HydraWatchdog.stalledAfter, headRuntime.hydraEditCount == 0, HydraWatchdog.toolCounts[head.id] == tools {
                HydraWatchdog.stalledHeadIDs.insert(head.id)
                HydraWatchdog.labelled.remove(head.id)
                // The watchdog clock is what stopped this head: it writes the shared stop
                // reason and pulls the "Thinking for N min…" label it had put on, so the
                // row and the finished record show the stall, not the budget clock.
                headRuntime.hydraLastStopReason = HydraWatchdog.stalledNote
                if let activity = headRuntime.hydraActivity, activity.hasPrefix("Thinking for ") { headRuntime.hydraActivity = nil }
                stopHydraHead(head.id)
                continue
            }
            if idle >= HydraWatchdog.thinkingAfter {
                // Written only when the minute changes, so the row is not redrawn each look.
                let label = "Thinking for \(Int(idle / 60)) min…"
                if headRuntime.hydraActivity != label { headRuntime.hydraActivity = label }
                HydraWatchdog.labelled.insert(head.id)
            } else if HydraWatchdog.labelled.remove(head.id) != nil, headRuntime.hydraActivity?.hasPrefix("Thinking for ") == true {
                // Back at work: the label comes off, and the row says "working" again.
                headRuntime.hydraActivity = nil
            }
        }
        HydraWatchdog.toolCounts = toolCounts
        // Heads that stopped running between looks (finished, stopped, deleted) leave
        // every table with the roster this look measured.
        HydraWatchdog.prune(ids: running)
    }

    /// Cleans eligible legacy copies only after goal recovery, leaving graph copies and their references intact.
    func sweepHydraCopies() {
        startHydraWatchdog()
        guard hydraStartupRecoveryAllowsMaintenance else { return }
        // Copies deleted from disk still hold their names in the registry until pruned:
        // only the projects that ever had a copy, one git process at a time.
        let projects = self.projects
        let graphProjects = Set(threads.filter { $0.hydra?.graphTaskID != nil }.map(\.projectID))
        let projectsWithCopies = Set(threads.filter { $0.hydra?.hasOwnCopy == true }.map(\.projectID))
            .subtracting(graphProjects)
            .subtracting(orphanedHydraEffectProjects)
        Task {
            for project in projects where projectsWithCopies.contains(project.id) { await Git(project.path).pruneWorktrees() }
            await sweepOrphanHydraCopies(of: projects)
        }
        for head in threads where head.hydra?.hasOwnCopy == true && head.hydra?.graphTaskID == nil {
            guard let copy = head.worktreePath,
                  !orphanedHydraWorktreeNames.contains(URL(fileURLWithPath: copy).lastPathComponent),
                  !FileManager.default.fileExists(atPath: copy) else { continue }
            updateThread(head.id) {
                $0.worktreePath = nil
                $0.branch = nil
            }
            updateHydraHead(head.id) { $0.baseTree = nil }
        }
    }

    func authorizedHydraWorktreeURL(
        for checkpoint: HydraGoalCheckpoint,
        taskID: String,
        attemptID: UUID,
        authoritativeCheckpoint: HydraGoalCheckpoint?,
        worktreesDirectory: URL = Storage.worktreesDirectory
    ) -> URL? {
        HydraMissionControlSnapshot.validatedWorktreeURL(
            for: checkpoint,
            taskID: taskID,
            attemptID: attemptID,
            authority: .init(
                authoritativeCheckpoint: authoritativeCheckpoint,
                projects: projects,
                threads: threads,
                worktreesDirectory: worktreesDirectory
            )
        )
    }

    @discardableResult
    func revealAuthorizedHydraWorktree(
        for checkpoint: HydraGoalCheckpoint,
        taskID: String,
        attemptID: UUID,
        worktreesDirectory: URL = Storage.worktreesDirectory,
        reveal: @MainActor (URL) -> Void = { NSWorkspace.shared.activateFileViewerSelecting([$0]) }
    ) async -> Bool {
        let leadID = checkpoint.leadThreadID
        if let runtime = existingRuntime(for: leadID), runtime.hydraGoalJournalFailure != nil {
            showToast("This Hydra checkpoint cannot be verified. Refresh goals before continuing.")
            return false
        }
        let storeCheckpoint = try? await hydraGoalStore.load(leadThreadID: leadID)
        let currentRuntime = existingRuntime(for: leadID)
        if let currentRuntime, currentRuntime.hydraGoalJournalFailure != nil {
            showToast("This Hydra checkpoint cannot be verified. Refresh goals before continuing.")
            return false
        }
        let authoritativeCheckpoint: HydraGoalCheckpoint?
        if let currentRuntime, let live = currentRuntime.persistedHydraGoal {
            guard storeCheckpoint == live else {
                showToast("The Hydra checkpoint changed. Refresh goals before continuing.")
                return false
            }
            authoritativeCheckpoint = live
        } else {
            authoritativeCheckpoint = storeCheckpoint
        }
        guard let url = authorizedHydraWorktreeURL(
            for: checkpoint,
            taskID: taskID,
            attemptID: attemptID,
            authoritativeCheckpoint: authoritativeCheckpoint,
            worktreesDirectory: worktreesDirectory
        ) else {
            showToast("This worktree could not be authorized for reveal. Refresh goals before continuing.")
            return false
        }
        reveal(url)
        return true
    }

    nonisolated static func isHydraGraphWorktree(named name: String) -> Bool {
        let prefix = "hydra-"
        guard name.hasPrefix(prefix) else { return false }
        let suffix = name.dropFirst(prefix.count)
        return suffix.count == 36 && UUID(uuidString: String(suffix)) != nil
    }

    /// Removes the folders in the worktrees root that were made for heads of `projects`
    /// and that no thread names. Only a head's copy goes: its folder is named for its
    /// project, its persona and its thread ("ensembyte-gus-daa2ebed", see
    /// `makeHydraCopy`), and nothing else in that root matches. A chat's own worktree
    /// (kept on purpose when the chat was deleted) and folders other tools made there are
    /// never touched, nor is a folder a thread names, nor one young enough to be a copy
    /// still being made.
    private func sweepOrphanHydraCopies(of projects: [Project]) async {
        let root = Storage.worktreesDirectory
        guard let folders = try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: [.creationDateKey], options: [.skipsHiddenFiles]) else { return }
        let named = Set(threads.compactMap { $0.worktreePath.map { URL(fileURLWithPath: $0).lastPathComponent } })
            .union(orphanedHydraWorktreeNames)
        let slugs = projects.map { (project: $0, slug: $0.name.replacingOccurrences(of: " ", with: "-").lowercased()) }
        let personas = Set(HydraRoster.personas.map { $0.name.replacingOccurrences(of: " ", with: "-").lowercased() })
        for folder in folders where !named.contains(folder.lastPathComponent) {
            let name = folder.lastPathComponent
            guard !Self.isHydraGraphWorktree(named: name) else { continue }
            // The longest project slug that opens the name is its project.
            guard let owner = slugs.filter({ name.hasPrefix($0.slug + "-") }).max(by: { $0.slug.count < $1.slug.count }) else { continue }
            // What follows the slug is "<persona>-<8 hex>", or "<persona>-<round>-<8 hex>".
            var parts = name.dropFirst(owner.slug.count + 1).split(separator: "-").map(String.init)
            guard parts.count >= 2, let suffix = parts.popLast(), suffix.count == 8, suffix.allSatisfy(\.isHexDigit) else { continue }
            if parts.count == 2, Int(parts[1]) != nil { parts.removeLast() }
            guard parts.count == 1, personas.contains(parts[0]) else { continue }
            if let born = try? folder.resourceValues(forKeys: [.creationDateKey]).creationDate, Date.now.timeIntervalSince(born) < 600 { continue }
            // A failed or unregistered removal can leave recoverable files in the directory.
            try? await Git(owner.project.path).removeWorktree(at: folder.path)
        }
    }

    /// What a head sent out from the queue is told about the main chat: the user's last
    /// request, the lead's latest reply and the files it has touched this turn. Read from
    /// the timeline, so it costs no model call.
    func hydraChatContext(for parentID: UUID) -> HydraPrompts.ChatContext {
        guard let leadRuntime = existingRuntime(for: parentID) else { return HydraPrompts.ChatContext() }
        var context = HydraPrompts.ChatContext()
        for entry in leadRuntime.entries.reversed() {
            switch entry.item.content {
            case .user(let message) where context.lastUserPrompt == nil && !message.isFromHydra:
                context.lastUserPrompt = message.text
            case .assistant(let message) where context.lastReply == nil:
                context.lastReply = message.text
            default:
                break
            }
            if context.lastUserPrompt != nil, context.lastReply != nil { break }
        }
        let currentTurn = leadRuntime.turns.last?.id
        var touched: [String] = []
        var seen: Set<String> = []
        for entry in leadRuntime.entries where entry.kind == .tool && entry.item.turnID == currentTurn {
            guard case .tool(let call) = entry.item.content else { continue }
            for edit in call.edits where !edit.path.isEmpty && seen.insert(edit.path).inserted {
                touched.append(edit.path)
            }
        }
        context.touchedPaths = touched
        return context
    }
}
