/**
 * [INPUT]: Uses the local library, provider services, settings, Hydra landing ownership and goal journals, and isolated host modes.
 * [OUTPUT]: Coordinates projects, thread effort inheritance, user-defined sidebar groups, per-project chat restoration, committed search scope, startup, persistence, and recovery for library and orphaned Hydra journals. Persists replacement account bindings on the originating chat. Publishes idle runtime evictions and delivers fixed-copy native thread notifications.
 * [POS]: Startup keeps the library read-only until storage returns a valid revision. Startup and refresh reconcile the Hydra inventory before maintenance.
 * [PROTOCOL]: Update this header on change, then check AGENTS.md
 */
import AppKit
import SwiftUI
import UserNotifications
import UniformTypeIdentifiers

struct AppAlert: Identifiable {
    let id = UUID()
    var title: String
    var message: String
}

/// A short notice floated over the window for a few seconds.
struct AppToast: Identifiable {
    let id = UUID()
    var message: String
}

struct LocalSearchFileRequest: Identifiable {
    let id = UUID()
    let threadID: UUID
    let scope: LocalSearchService.Scope
    let target: LocalSearchCorpus.ArtifactTarget
}

/// The app's library of projects and threads, plus everything that spans threads.
@MainActor
@Observable
final class AppModel {
    let settings: AppSettings
    let providers: ProviderRegistry
    /// The user's MCP connections, handed to every provider session at launch.
    let mcp: MCPStore
    let terminals: TerminalStore
    let localSearch = LocalSearchService.shared
    var localSearchFileRequest: LocalSearchFileRequest?
    /// The app's browser: its open tabs, which one is front, and the commands that move them.
    let browser: BrowserStore
    let sidebar: SidebarLayout
    /// The IDE pane's editor: the open file buffers and selection, surviving the pane toggling.
    let ideEditor = IDEEditorStore()
    /// Picks chats back up once a spent usage limit resets, with the setting on.
    @ObservationIgnored private(set) var autoContinue: AutoContinue!
    /// The voice agent mode's call, one for the app: independent of the selected chat.
    @ObservationIgnored private(set) var voice: VoiceController!
    /// How often each Ensembyte-run head has been started again after failing at the door
    /// (see `hydraHeadTurnFinished`); a head gets two more goes.
    @ObservationIgnored var hydraHeadRetries: [UUID: Int] = [:]

    /// The lists are the source of truth for anything that shows several items at once. Single
    /// lookups go through the cells below, so the timeline rows, composer and chat header of one
    /// thread are left alone when another thread's title, status or unread flag changes.
    private(set) var projects: [Project] = [] {
        didSet { Self.write(Self.sync(&projectCells, with: projects)) }
    }
    private(set) var sidebarGroups: [SidebarGroup] = [] {
        didSet { Self.write(Self.sync(&sidebarGroupCells, with: sidebarGroups)) }
    }
    @ObservationIgnored private var threadStorage: [ChatThread] = []
    private(set) var threadsRevision: UInt64 = 0
    /// The overview's agent-activity groups, cached per library revision (`AppModel+Hydra`
    /// computes and stores them; a stored slot lives here because extensions may not carry
    /// storage).
    @ObservationIgnored var hydraActivityGroupsCache: (revision: UInt64, groups: [HydraActivityGroup])?
    private(set) var threads: [ChatThread] {
        get {
            _ = threadsRevision
            return threadStorage
        }
        set {
            threadStorage = newValue
            synchronizeThreads()
            announceLoweredPermissions()
        }
    }

    private func synchronizeThreads() {
        // Finish storage/index borrows before any observed write can rebuild Commands.
        threadIndex = ThreadIndex(threadStorage)
        let writes = Self.sync(&threadCells, with: threadStorage)
        Self.write(writes)
        syncChildCells()
        threadsRevision &+= 1
    }
    private var threadIndex = ThreadIndex([])

    /// Where each thread sits in `threads`, and each project's threads by position, so a
    /// lookup or an update never scans the list.
    private struct ThreadIndex {
        var positions: [UUID: Int] = [:]
        var projects: [UUID: [Int]] = [:]

        init(_ threads: [ChatThread]) {
            positions.reserveCapacity(threads.count)
            for (index, thread) in threads.enumerated() {
                if positions[thread.id] == nil { positions[thread.id] = index }
                projects[thread.projectID, default: []].append(index)
            }
        }
    }
    @ObservationIgnored private var projectCells: [UUID: ObservedValue<Project?>] = [:]
    @ObservationIgnored private var sidebarGroupCells: [UUID: ObservedValue<SidebarGroup?>] = [:]
    @ObservationIgnored private var threadCells: [UUID: ObservedValue<ChatThread?>] = [:]
    /// The children of one thread, by that thread's id: the ids alone, so a view showing a
    /// chat's panels depends on which children it has and on each of those children, never
    /// on the rest of the library. A head's status write leaves every other chat alone.
    @ObservationIgnored private var childCells: [UUID: ObservedValue<[UUID]>] = [:]
    /// Whether one thread is the selected one, observed on its own: a sidebar row reads its
    /// flag here rather than `selectedThreadID`, so a selection change re-renders the row
    /// that lost it and the row that gained it, not every row in the list.
    @ObservationIgnored private var selectionCells: [UUID: ObservedValue<Bool>] = [:]
    var selectedThreadID: UUID? {
        get { activeThreadID }
        set {
            if let newValue, let thread = thread(newValue),
               Self.isMainWorkspaceChat(thread), project(thread.projectID) != nil {
                settings.rememberProjectThread(newValue, in: thread.projectID)
            }
            activeThreadID = newValue
        }
    }

    // Automatic selections keep the last explicit choice available for later restoration.
    private var activeThreadID: UUID? {
        didSet {
            if oldValue != activeThreadID {
                if let oldValue { selectionCells[oldValue]?.value = false }
                if let activeThreadID { selectionCell(activeThreadID).value = true }
                SwitchLatency.noteSwitch(to: activeThreadID.flatMap(thread)?.title ?? "none")
            }
            if let activeThreadID {
                // A helper or head under the selected thread is on screen with it, so
                // reading the thread reads them too; otherwise their unread mark would
                // stick on the dock after the thread that set it is back in view.
                // The write waits for the selection to paint, so the click itself
                // never rewrites the library.
                let ids = [activeThreadID] + children(of: activeThreadID).map(\.id)
                Task { @MainActor [weak self] in self?.markRead(ids) }
            }
            if oldValue != activeThreadID {
                scheduleIdleSessionStop(leaving: oldValue)
                if let id = activeThreadID {
                    Task { @MainActor [weak self] in self?.warmNeighbors(of: id) }
                }
            }
            if let activeThreadID, let thread = thread(activeThreadID) {
                rememberLastProject(thread.projectID)
            }
        }
    }

    /// The thread the sidebar should bring into view on its next pass, set when a thread
    /// lands somewhere new (moved to another project from the new-thread prompt, say): the
    /// list scrolls to that row and clears this. Never persisted, and nil at rest.
    var sidebarRevealThreadID: UUID?

    var isCommandPalettePresented = false
    var isHydraMissionControlPresented = false
    var createSidebarGroupRequest = false
    var alert: AppAlert?
    /// The notice floating over the window, if any (see `showToast`).
    var toast: AppToast?
    @ObservationIgnored private var toastTask: Task<Void, Never>?

    @ObservationIgnored private var runtimes: [UUID: ThreadRuntime] = [:]
    private(set) var runtimeEvictionRevision: UInt64 = 0
    @ObservationIgnored private var runtimeLastAccess: [UUID: ContinuousClock.Instant] = [:]
    @ObservationIgnored private var runtimeCapacityScheduled = false
    @ObservationIgnored private var idleSessionStops: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored private var saveTask: Task<Void, Never>?
    @ObservationIgnored private var lastLibrarySave: ContinuousClock.Instant?
    /// The observer behind the browser commands: a token, not the handler that captures
    /// `self` — with the class as the object, removing the observer at the last release
    /// is all it takes for the loop to end; the token outlives nothing.
    @ObservationIgnored nonisolated(unsafe) private var browserCommandsObserver: NSObjectProtocol?
    /// The repeating merge sweep started at bootstrap. A chat whose automatic merge never
    /// got its moment while the app stayed open (a report batch left half-finished, a
    /// dialog never answered, a turn that ended in a way the trigger skipped) would sit on
    /// its files forever, with the merge note still promising they go out. The sweep asks
    /// again every few minutes; it skips anything still running, so a busy chat is left alone.
    @ObservationIgnored private var hydraMergeSweepTask: Task<Void, Never>?
    @ObservationIgnored private(set) var hydraStartupRecoveryAllowsMaintenance = false
    @ObservationIgnored private var hydraInventoryTask: Task<Bool, Never>?
    @ObservationIgnored private var hydraInventoryRequest: UUID?
    let hydraGoalStore: HydraGoalStore
    struct OrphanHydraRecovery: Identifiable {
        let id: UUID
        let checkpoint: HydraGoalCheckpoint?
        let status: String?
    }

    var orphanHydraRecoveries: [OrphanHydraRecovery] {
        orphanHydraRecoveryByLead.values.sorted { $0.id.uuidString < $1.id.uuidString }
    }

    private var orphanHydraRecoveryByLead: [UUID: OrphanHydraRecovery] = [:]
    private(set) var orphanHydraActionsInProgress: Set<UUID> = []
    private(set) var hydraInventoryFailure: String?
    @ObservationIgnored private(set) var orphanedHydraWorktreeNames: Set<String> = []
    private struct HydraEffectIdentity: Hashable {
        let leadID: UUID
        let goalID: UUID
    }

    @ObservationIgnored private var orphanedHydraEffectFences: [HydraEffectIdentity: (projects: Set<UUID>, repositories: Set<String>)] = [:]

    var orphanedHydraEffectProjects: Set<UUID> {
        Set(orphanedHydraEffectFences.values.flatMap { $0.projects })
    }
    private(set) var isLibraryLoaded = false
    private(set) var libraryRecovery: LibraryStore.Recovery?
    private(set) var libraryStartupError: String?
    private(set) var isRecoveringLibrary = false
    private(set) var isTransferringWorkspace = false
    @ObservationIgnored private var isCommittingWorkspaceArchive = false
    @ObservationIgnored private var libraryLoad: Task<LibraryStore.LoadResult, Never>?
    @ObservationIgnored private var restoreSelectionAfterLoad = false
    @ObservationIgnored private var pendingNotificationThreadID: UUID?
    @ObservationIgnored private var persistenceEnabled = true
    @ObservationIgnored private var didRequestNotifications = false

    init(hydraGoalStore: HydraGoalStore = .init(), settings: AppSettings? = nil) {
        self.hydraGoalStore = hydraGoalStore
        let settings = settings ?? AppSettings()
        self.settings = settings
        providers = ProviderRegistry(settings: settings)
        mcp = MCPStore(startServices: !EnsembyteApp.isUnitTestHost)
        terminals = TerminalStore()
        browser = BrowserStore()
        sidebar = SidebarLayout()
        autoContinue = AutoContinue(app: self)
        voice = VoiceController(app: self)
        observeBrowserCommands()
        BrowserLinkRouter.shared.handler = { url in
            BrowserCoordinator.shared.requestOpen(url)
            return true
        }
    }

    deinit {
        hydraMergeSweepTask?.cancel()
        toastTask?.cancel()
        saveTask?.cancel()
        for task in idleSessionStops.values { task.cancel() }
        if let observer = browserCommandsObserver {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    /// The commands the browser's own chrome posts: take them up on the front tab.
    private func observeBrowserCommands() {
        browserCommandsObserver = NotificationCenter.default.addObserver(
            forName: .browserCommand,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard let command = notification.userInfo?["command"] as? String,
                  let parsed = BrowserCommand(rawValue: command) else { return }
            MainActor.assumeIsolated {
                // The commands act on the open thread's front tab.
                guard let self, let thread = self.selectedThreadID else { return }
                self.browser.perform(parsed, in: thread)
            }
        }
    }

    /// Mirrors a list into its cells: values that changed are written to their cell (and only
    /// those, so an untouched item's observers never fire), new items get a cell, and a removed
    /// item's cell is emptied as it goes, so whoever was showing it re-renders to nothing.
    ///
    /// Only the dictionary is settled here; the cell writes are handed back for `write` to make
    /// once the caller's exclusive access to the dictionary is over. A cell write is observed,
    /// and inside `withAnimation` SwiftUI rebuilds the menu bar's commands on the spot, from
    /// within the write: they read the selected thread back through `thread(_:)`, which traps
    /// on exclusivity if the dictionary is still borrowed then.
    private static func sync<Value: Identifiable & Equatable>(
        _ cells: inout [Value.ID: ObservedValue<Value?>],
        with values: [Value]
    ) -> [(cell: ObservedValue<Value?>, value: Value?)] {
        var writes: [(cell: ObservedValue<Value?>, value: Value?)] = []
        var seen = Set<Value.ID>(minimumCapacity: values.count)
        for value in values {
            seen.insert(value.id)
            if let cell = cells[value.id] {
                if cell.value != value { writes.append((cell, value)) }
            } else {
                cells[value.id] = ObservedValue(value)
            }
        }
        guard cells.count != seen.count else { return writes }
        for (id, cell) in cells where !seen.contains(id) {
            writes.append((cell, nil))
            cells[id] = nil
        }
        return writes
    }

    /// Makes the writes `sync` handed back, with no access to the cell dictionaries open.
    private static func write<Value>(_ writes: [(cell: ObservedValue<Value?>, value: Value?)]) {
        for (cell, value) in writes { cell.value = value }
    }

    /// Mirrors who hangs under whom into the child cells, with the same no-op-write
    /// discipline as the item cells: a parent whose children are unchanged is not written,
    /// so the chat showing them is left alone. A parent that still exists keeps its cell
    /// even with nothing under it, because that is exactly the cell a chat with no heads
    /// yet is watching for its first one; only a parent that is gone loses its cell.
    private func syncChildCells() {
        var children: [UUID: [UUID]] = [:]
        for thread in threads {
            guard let parent = thread.parentThreadID else { continue }
            children[parent, default: []].append(thread.id)
        }
        for (parent, cell) in childCells {
            let ids = children[parent] ?? []
            if cell.value != ids { cell.value = ids }
        }
        for (parent, ids) in children where childCells[parent] == nil {
            childCells[parent] = ObservedValue(ids)
        }
        guard childCells.count != children.count else { return }
        let live = Set(threads.map(\.id))
        for parent in childCells.keys where !live.contains(parent) && children[parent] == nil {
            childCells[parent] = nil
        }
    }

    /// The ids under a thread, observed on their own. A thread with nothing under it yet
    /// gets its cell here, on the first read, so the caller hears about the first child
    /// that arrives; the cell is not observed state, so making it re-renders nothing.
    private func childIDs(of parentID: UUID) -> [UUID] {
        if let cell = childCells[parentID] { return cell.value }
        let cell = ObservedValue<[UUID]>([])
        childCells[parentID] = cell
        return cell.value
    }

    /// A thread's selection cell, made on the first ask; the cell is not observed state, so
    /// making it re-renders nothing.
    private func selectionCell(_ id: UUID) -> ObservedValue<Bool> {
        if let cell = selectionCells[id] { return cell }
        let cell = ObservedValue(selectedThreadID == id)
        selectionCells[id] = cell
        return cell
    }

    /// Whether the thread is selected, depending on this thread's flag alone.
    func isSelected(_ id: UUID) -> Bool {
        selectionCell(id).value
    }

    /// The threads under a thread, each read through its own cell: the caller depends on
    /// which children this thread has and on those children alone.
    func children(of parentID: UUID) -> [ChatThread] {
        childIDs(of: parentID).compactMap(thread)
    }

    /// Loads the local library and restores in-memory workspace state before service startup.
    func loadLocalLibrary() async -> Bool {
        guard !isLibraryLoaded else { return false }
        if let libraryLoad {
            _ = await libraryLoad.value
            return false
        }
        let load = Task.detached(priority: .userInitiated) { Storage.loadLibrary() }
        libraryLoad = load
        let result = await load.value
        var library: Library
        switch result {
        case .firstLaunch:
            library = Library()
            do {
                try await DiskWriter.shared.writeOrThrow(library, to: Storage.libraryURL)
            } catch {
                libraryStartupError = "Ensembyte could not create the first library revision."
                libraryLoad = nil
                return false
            }
        case .loaded(let stored):
            library = stored
        case .recoveryRequired(let recovery):
            libraryRecovery = recovery
            libraryStartupError = nil
            libraryLoad = nil
            return false
        }
        libraryRecovery = nil
        libraryStartupError = nil
        for index in library.threads.indices {
            if library.threads[index].lastStatus == .running {
                library.threads[index].lastStatus = .interrupted
            }
            if library.threads[index].hydra?.status == .running {
                library.threads[index].hydra?.status = .stopped
                library.threads[index].hydra?.finishedAt = .now
            }
        }
        // Anything made in the moments before the library landed (a project opened from
        // the Finder, a chat from the menu) joins it rather than being written over.
        let knownProjects = Set(library.projects.map(\.id))
        let knownGroups = Set(library.sidebarGroups.map(\.id))
        let knownThreads = Set(library.threads.map(\.id))
        projects = library.projects + projects.filter { !knownProjects.contains($0.id) }
        sidebarGroups = library.sidebarGroups + sidebarGroups.filter { !knownGroups.contains($0.id) }
        threads = library.threads + threads.filter { !knownThreads.contains($0.id) }
        isLibraryLoaded = true
        libraryLoad = nil
        if let lastID = settings.lastProjectID, project(lastID) == nil {
            settings.lastProjectID = nil
        }
        let openedNotification = pendingNotificationThreadID.map { navigateToWorkspaceThread($0) } ?? false
        pendingNotificationThreadID = nil
        if openedNotification {
            WindowManager.shared.hideSettings()
            restoreSelectionAfterLoad = false
        } else if restoreSelectionAfterLoad {
            openThreadOnLaunch()
        }
        // The threads most likely to be opened first decode in the background from the start,
        // so the first click into a conversation never parses its history on the main thread.
        let recent = threads.filter { !$0.isArchived && !$0.isInPanel }.sorted { $0.updatedAt > $1.updatedAt }.prefix(12).map(\.id)
        warmDocuments(recent)
        return true
    }

    func bootstrap() async {
        guard await loadLocalLibrary() else { return }
        #if DEBUG
        if let fixture = InteractivePerformanceFixture.active {
            _ = await reconcileHydraStartup()
            await autoContinue.reconcile(threads.map(\.id))
            await fixture.startLocalServices()
            return
        }
        #endif
        await settings.loadKeychainInBackground()
        await LoginEnvironment.load()
        // Needs the login PATH for gh and gives every later process the account's token.
        GitHubConnection.shared.start()
        await reconcileHydraStartup()
        let deferredHydraCopySweep = !hydraStartupRecoveryAllowsMaintenance
        if deferredHydraCopySweep {
            showToast("Hydra paused worktree cleanup and automatic merges. A goal journal needs inspection.")
        }
        sweepHydraCopies()
        await resumeHydraMerges()
        // The launch sweep alone is not enough: a merge can also be missed while the app
        // stays up, and then nothing asks again until the next launch. This task asks every
        // five minutes for as long as the app runs; the sweep itself skips chats with a turn
        // or a head still running, so it is safe to repeat.
        hydraMergeSweepTask?.cancel()
        hydraMergeSweepTask = Task { [weak self] in
            var needsCopySweep = deferredHydraCopySweep
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(300))
                guard !Task.isCancelled, let self else { return }
                if needsCopySweep, self.hydraStartupRecoveryAllowsMaintenance {
                    self.sweepHydraCopies()
                    needsCopySweep = false
                }
                await self.resumeHydraMerges()
            }
        }
        await providers.refreshAll()
        await autoContinue.reconcile(threads.map(\.id))
        // The catalogs a fresh install starts without, or with only a seed of: one CLI and
        // two HTTPS calls, overlapped. Claude's brings its slash commands too, so the picker
        // and the composer are complete before any turn.
        await withTaskGroup(of: Void.self) { group in
            for provider in [ProviderKind.claude, .codex, .deepseek, .meta] where providers.status(provider).isInstalled {
                group.addTask { await self.providers.loadCatalog(provider) }
            }
        }
        if providers.status(.zai).isInstalled {
            await providers.loadCatalog(.zai)
        }
        // Installed against latest for every monitored CLI, for the Providers page; a turn
        // running on a provider holds its update until it ends.
        providers.isProviderBusy = { [weak self] provider in
            self?.runtimes.values.contains { $0.isRunning && $0.thread?.provider == provider } ?? false
        }
        providers.startCLIUpdateChecks()
        // The CLIs Ensembyte runs headless never update themselves, and a model newer
        // than the installed CLI fails outright. Their own updaters run here, in the
        // background, at most every twelve hours; a newer version reloads its catalog.
        Task { [providers] in
            for provider in ProviderKind.allCases where ProviderRegistry.updatesOwnCLI(provider) && providers.status(provider).isInstalled {
                await providers.updateCLIIfDue(provider)
            }
        }
        // Last, once nothing the first click needs is waiting on the disk: the attachment
        // files no thread refers to any more go, a day after they were written.
        guard !CaptureRun.isEnabled else { return }
        await Storage.sweepOrphanedAttachments()
    }

    @discardableResult
    func reconcileHydraStartup() async -> Bool {
        await reconcileHydraInventory(refreshing: nil)
    }

    private func reconcileHydraInventory(refreshing refreshedLeadID: UUID?) async -> Bool {
        let request = UUID()
        let previous = hydraInventoryTask
        hydraInventoryRequest = request
        hydraStartupRecoveryAllowsMaintenance = false
        // Serialize journal ownership and publish a decision only for the newest request.
        let task = Task {
            _ = await previous?.value
            let result = await readHydraInventory(refreshing: refreshedLeadID)
            guard hydraInventoryRequest == request else { return false }
            hydraInventoryFailure = result.failure
            hydraStartupRecoveryAllowsMaintenance = result.complete
            hydraInventoryRequest = nil
            hydraInventoryTask = nil
            return result.complete
        }
        hydraInventoryTask = task
        return await task.value
    }

    private func readHydraInventory(refreshing refreshedLeadID: UUID?) async -> (complete: Bool, failure: String?) {
        let leads: [UUID]
        do {
            leads = try await hydraGoalStore.leadThreadIDs()
        } catch {
            if let refreshedLeadID { _ = await loadOrphanHydraGoal(refreshedLeadID) }
            return (false, "Hydra goal journals are unavailable. \(error.localizedDescription)")
        }
        var complete = true
        if let refreshedLeadID, !leads.contains(refreshedLeadID) {
            _ = await loadOrphanHydraGoal(refreshedLeadID)
            complete = false
        }
        for leadID in leads {
            let checkpoint: HydraGoalCheckpoint?
            if let lead = thread(leadID), !lead.isHelper {
                orphanHydraRecoveryByLead[leadID] = nil
                let runtime = runtime(for: leadID)
                checkpoint = await runtime.loadHydraGoal() ? runtime.persistedHydraGoal : nil
            } else {
                checkpoint = await loadOrphanHydraGoal(leadID)
            }
            guard let checkpoint else {
                complete = false
                if let saved = try? await hydraGoalStore.load(leadThreadID: leadID) {
                    preserveHydraEffectFences(saved)
                }
                continue
            }
            let needsUnscopedFence = checkpoint.tasks.contains { task in
                switch task.state {
                case .active:
                    return true
                case .recoveryRequired:
                    return task.attempts.last?.binding.projectID == nil
                default:
                    return task.retainsLandingFence && task.attempts.last?.binding.projectID == nil
                }
            }
            if needsUnscopedFence || checkpoint.publications.contains(where: { $0.outcome == .inProgress }) {
                complete = false
            }
        }
        guard complete else { return (false, nil) }
        do {
            guard try await hydraGoalStore.leadThreadIDs() == leads else {
                return (false, "The Hydra goal inventory changed during recovery. Refresh the checkpoints before continuing.")
            }
        } catch {
            return (false, "Hydra goal journals are unavailable. \(error.localizedDescription)")
        }
        return (true, nil)
    }

    func refreshOrphanHydraGoal(_ leadID: UUID) async {
        guard orphanHydraActionsInProgress.insert(leadID).inserted else { return }
        defer { orphanHydraActionsInProgress.remove(leadID) }
        _ = await reconcileHydraInventory(refreshing: leadID)
    }

    private func loadOrphanHydraGoal(_ leadID: UUID) async -> HydraGoalCheckpoint? {
        guard thread(leadID)?.isHelper != false else {
            orphanHydraRecoveryByLead[leadID] = nil
            return nil
        }
        let journal = HydraRuntimeGoalJournal(leadThreadID: leadID, store: hydraGoalStore)
        let checkpoint = await journal.load() ? journal.snapshot : nil
        if let checkpoint { preserveHydraEffectFences(checkpoint) }
        guard thread(leadID)?.isHelper != false else {
            orphanHydraRecoveryByLead[leadID] = nil
            return nil
        }
        setOrphanHydraRecovery(leadID, checkpoint: checkpoint,
                               status: checkpoint == nil ? journal.failure ?? "The Hydra goal journal is unavailable." : nil)
        return checkpoint
    }

    func inspectOrphanHydraGoal(_ checkpoint: HydraGoalCheckpoint) async -> Bool {
        await withOrphanHydraGoal(checkpoint) { _ in true }
    }

    func preserveOrphanHydraGoal(_ checkpoint: HydraGoalCheckpoint) async -> Bool {
        await withOrphanHydraGoal(checkpoint, success: "Checkpoint preserved. Worktrees and editor drafts remain available.") { _ in true }
    }

    func cancelOrphanHydraGoal(_ checkpoint: HydraGoalCheckpoint) async -> Bool {
        await withOrphanHydraGoal(checkpoint, success: "Goal cancelled. Worktrees and editor drafts remain available.",
                                 failure: "This checkpoint cannot be cancelled.") { journal in
            guard checkpoint.isPaused,
                  !checkpoint.tasks.contains(where: { $0.state == .active }),
                  !checkpoint.publications.contains(where: { $0.outcome == .inProgress }) else { return false }
            return await journal.update(goalID: checkpoint.id) {
                guard $0 == checkpoint else { return false }
                return $0.isCancelled || $0.cancel(at: max(.now, $0.createdAt))
            }
        }
    }

    func withOrphanHydraGoal(
        _ expected: HydraGoalCheckpoint, success: String? = nil, failure: String? = nil,
        perform: @MainActor (HydraRuntimeGoalJournal) async -> Bool
    ) async -> Bool {
        let leadID = expected.leadThreadID
        guard thread(leadID)?.isHelper != false else {
            orphanHydraRecoveryByLead[leadID] = nil
            return false
        }
        guard orphanHydraActionsInProgress.insert(leadID).inserted else { return false }
        defer { orphanHydraActionsInProgress.remove(leadID) }
        let journal = HydraRuntimeGoalJournal(leadThreadID: leadID, store: hydraGoalStore)
        let loaded = await journal.loadForInspection()
        guard thread(leadID)?.isHelper != false else {
            orphanHydraRecoveryByLead[leadID] = nil
            return false
        }
        guard loaded, let saved = journal.snapshot else {
            setOrphanHydraRecovery(leadID, checkpoint: nil,
                                   status: journal.failure ?? "The Hydra goal journal is unavailable.")
            return false
        }
        // Compare the whole checkpoint so an action cannot cross an attempt or operation revision.
        guard saved == expected else {
            preserveHydraEffectFences(saved)
            setOrphanHydraRecovery(leadID, checkpoint: nil,
                                   status: "The Hydra checkpoint changed on disk. Refresh it before continuing.")
            return false
        }
        let completed = await perform(journal)
        if let error = journal.failure {
            setOrphanHydraRecovery(leadID, checkpoint: nil, status: error)
            return false
        }
        if let current = journal.snapshot {
            preserveHydraEffectFences(current, observedPublication: completed && current.publications != expected.publications)
        }
        setOrphanHydraRecovery(leadID, checkpoint: journal.snapshot, status: completed ? success : failure)
        return completed
    }

    private func setOrphanHydraRecovery(_ leadID: UUID, checkpoint: HydraGoalCheckpoint?, status: String?) {
        orphanHydraRecoveryByLead[leadID] = .init(id: leadID, checkpoint: checkpoint, status: status)
    }

    static func hydraProjectsWithUnresolvedEffects(_ goal: HydraGoalCheckpoint) -> Set<UUID> {
        let confirmed = Set(goal.publications.compactMap { publication -> UUID? in
            guard case .finished(let commit?) = publication.outcome, !commit.isEmpty else { return nil }
            return publication.projectID
        })
        let known = Set(goal.tasks.flatMap { $0.attempts.compactMap(\.binding.projectID) })
            .union(goal.publications.map(\.projectID))
        return known.subtracting(confirmed)
    }

    private static func hydraRepositoriesWithUnresolvedPublication(_ goal: HydraGoalCheckpoint) -> Set<String> {
        Set(goal.publications.compactMap { publication in
            switch publication.outcome {
            case .inProgress, .recoveryRequired, .abandoned, .closedWithoutMerge:
                return publication.remote.flatMap { hydraPublicationRepository($0) }.map(hydraPublicationRepositoryKey)
            default:
                return nil
            }
        })
    }

    private static func hydraPublicationRepositoryKey(_ url: URL) -> String {
        url.host?.lowercased().contains("github") == true ? url.absoluteString.lowercased() : url.absoluteString
    }

    func hydraPublicationIsFenced(projectID: UUID, repository: URL? = nil, excluding leadID: UUID) -> Bool {
        let repositoryKey = repository.map(Self.hydraPublicationRepositoryKey)
        if orphanedHydraEffectFences.values.contains(where: { fence in
            fence.projects.contains(projectID) || repositoryKey.map(fence.repositories.contains) == true
        }) { return true }
        return liveRuntimes.contains { runtime in
            guard runtime.threadID != leadID, let goal = runtime.persistedHydraGoal else { return false }
            if let repositoryKey, Self.hydraRepositoriesWithUnresolvedPublication(goal).contains(repositoryKey) { return true }
            return goal.requiresRecovery && Self.hydraProjectsWithUnresolvedEffects(goal).contains(projectID)
        }
    }

    private func preserveHydraProjectFence(for leadID: UUID) {
        guard let goal = existingRuntime(for: leadID)?.persistedHydraGoal else { return }
        preserveHydraEffectFences(goal)
    }

    private func preserveHydraEffectFences(_ goal: HydraGoalCheckpoint, observedPublication: Bool = false) {
        orphanedHydraWorktreeNames.formUnion(goal.tasks.flatMap { task in
            task.attempts.compactMap { attempt in
                attempt.binding.worktreePath.map { URL(fileURLWithPath: $0).lastPathComponent }
            }
        })
        let identity = HydraEffectIdentity(leadID: goal.leadThreadID, goalID: goal.id)
        var projects = Self.hydraProjectsWithUnresolvedEffects(goal)
        var repositories = Self.hydraRepositoriesWithUnresolvedPublication(goal)
        if !observedPublication, let previous = orphanedHydraEffectFences[identity] {
            projects.formUnion(previous.projects)
            repositories.formUnion(previous.repositories)
        }
        orphanedHydraEffectFences[identity] = (projects, repositories)
    }

    func restoreLibraryBackup() async {
        guard let libraryRecovery, libraryRecovery.canRestore, !isRecoveringLibrary else { return }
        isRecoveringLibrary = true
        defer { isRecoveringLibrary = false }
        do {
            _ = try await Storage.restoreLibrary(libraryRecovery)
            await bootstrap()
        } catch {
            alert = AppAlert(title: "Could not restore the library", message: error.localizedDescription)
        }
    }

    func showLibraryFiles() {
        NSWorkspace.shared.activateFileViewerSelecting([Storage.root])
    }

    func exportCurrentWorkspace() async {
        guard isLibraryLoaded, !isTransferringWorkspace, let project = currentProject else { return }
        let selected = threads.filter { $0.projectID == project.id && !$0.isHelper }
        let panel = NSSavePanel()
        panel.title = "Export Workspace Conversations"
        panel.message = "Exports chat text with known credential patterns redacted. It skips attachments, tool output, session state, and local workspace settings."
        panel.allowedContentTypes = [.json]
        panel.nameFieldStringValue = "Ensembyte Workspace.json"
        guard panel.runModal() == .OK, let target = panel.url else { return }
        isTransferringWorkspace = true
        defer { isTransferringWorkspace = false }
        do {
            try await Task.detached(priority: .userInitiated) {
                var snapshots: [(ChatThread, ThreadDocument)] = []
                for thread in selected {
                    if let document = await Storage.readDocument(thread.id, recent: false)?.document {
                        snapshots.append((thread, document))
                    } else if thread.lastStatus != nil {
                        throw WorkspaceArchive.Invalid.incompleteHistory
                    }
                }
                let data = try WorkspaceArchive.encode(project: project, threads: snapshots)
                try LibraryStore.writeAtomically(data, to: target)
            }.value
            showToast("Workspace conversations exported")
        } catch {
            alert = AppAlert(title: "Workspace export failed", message: error.localizedDescription)
        }
    }

    func importCurrentWorkspace() async {
        guard isLibraryLoaded, !isTransferringWorkspace, let destination = currentProject else { return }
        let panel = NSOpenPanel()
        panel.title = "Import Workspace Conversations"
        panel.message = "Import text conversations into \(destination.name) with fresh session identities."
        panel.allowedContentTypes = [.json]
        guard panel.runModal() == .OK, let source = panel.url else { return }
        isTransferringWorkspace = true
        defer { isTransferringWorkspace = false }
        do {
            let imported = try await Task.detached(priority: .userInitiated) {
                try WorkspaceArchive.decode(WorkspaceArchive.read(source), into: destination)
            }.value
            guard project(destination.id) != nil, isLibraryLoaded, persistenceEnabled else {
                alert = AppAlert(title: "Workspace import failed", message: "The destination workspace is no longer available.")
                return
            }

            isCommittingWorkspaceArchive = true
            saveTask?.cancel()
            saveTask = nil
            defer {
                isCommittingWorkspaceArchive = false
                scheduleSave()
            }
            let added = imported.map(\.thread)
            var snapshot = buildLibrarySnapshot()
            snapshot.threads = threads + added
            try await DiskWriter.shared.commitWorkspaceImport(imported.map(\.document), library: snapshot, root: Storage.root)
            threads += added
            showToast("Imported \(added.count) conversations")
        } catch {
            alert = AppAlert(title: "Workspace import failed", message: error.localizedDescription)
        }
    }

    // MARK: - Lookup

    /// One project, observed on its own: only a change to this project re-renders the caller.
    func project(_ id: UUID) -> Project? {
        projectCells[id]?.value ?? nil
    }

    /// One user-defined sidebar group, observed on its own.
    func sidebarGroup(_ id: UUID) -> SidebarGroup? {
        sidebarGroupCells[id]?.value ?? nil
    }

    func requestCreateSidebarGroup(isSettingsPresented: Bool = SettingsNavigation.shared.isPresented) {
        guard !isSettingsPresented else { return }
        if !settings.sidebarOnlyFloats {
            sidebar.show()
        }
        createSidebarGroupRequest = true
    }

    /// User-defined groups ordered stably by `order`, then name.
    var orderedSidebarGroups: [SidebarGroup] {
        sidebarGroups.sorted { lhs, rhs in
            if lhs.order != rhs.order { return lhs.order < rhs.order }
            return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
        }
    }

    @discardableResult
    func createSidebarGroup(named rawName: String, assigningThread threadID: UUID? = nil) -> SidebarGroup? {
        guard libraryRecovery == nil, libraryStartupError == nil else { return nil }
        let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return nil }
        let nextOrder = (sidebarGroups.map(\.order).max() ?? -1) + 1
        let group = SidebarGroup(name: name, order: nextOrder, collapsed: false)
        sidebarGroups.append(group)
        if let threadID {
            _ = moveThread(threadID, toSidebarGroup: group.id)
        } else {
            saveLibrary()
        }
        return group
    }

    func renameSidebarGroup(_ id: UUID, to rawName: String) {
        let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, let index = sidebarGroups.firstIndex(where: { $0.id == id }) else { return }
        guard sidebarGroups[index].name != name else { return }
        sidebarGroups[index].name = name
        saveLibrary()
    }

    func toggleSidebarGroupCollapsed(_ id: UUID) {
        guard let index = sidebarGroups.firstIndex(where: { $0.id == id }) else { return }
        sidebarGroups[index].collapsed.toggle()
        saveLibrary()
    }

    func deleteSidebarGroup(_ id: UUID) {
        guard sidebarGroups.contains(where: { $0.id == id }) else { return }
        // Members always return ungrouped when a group is removed; threads are never deleted.
        let groupedIDs = threads.filter { $0.groupID == id }.map(\.id)
        if !groupedIDs.isEmpty {
            updateThreads(groupedIDs) { _, thread in
                thread.groupID = nil
            }
        }
        sidebarGroups.removeAll { $0.id == id }
        saveLibrary()
    }

    @discardableResult
    func moveThread(_ id: UUID, toSidebarGroup groupID: UUID?) -> Bool {
        if let groupID, sidebarGroup(groupID) == nil { return false }
        guard let moving = thread(id), !moving.isHelper else { return false }
        let previousGroupID = moving.groupID
        guard previousGroupID != groupID else { return true }
        var affectedIDs = [id]
        collectNestedForkIDs(of: id, matchingGroup: previousGroupID, visited: [id], into: &affectedIDs)
        updateThreads(affectedIDs) { _, entry in
            entry.groupID = groupID
            if entry.id == id { entry.sortOrder = nil }
        }
        saveLibrary()
        return true
    }

    private func collectNestedForkIDs(of sourceID: UUID, matchingGroup expectedGroupID: UUID?, visited: Set<UUID>, into result: inout [UUID]) {
        for candidate in threads where candidate.isStandaloneListCandidate && !candidate.isSettled && !candidate.isPinned
            && candidate.forkedFromThreadID == sourceID && candidate.groupID == expectedGroupID
            && !visited.contains(candidate.id) {
            result.append(candidate.id)
            var nextVisited = visited
            nextVisited.insert(candidate.id)
            collectNestedForkIDs(of: candidate.id, matchingGroup: expectedGroupID, visited: nextVisited, into: &result)
        }
    }

    /// One thread, observed on its own: only a change to this thread re-renders the caller.
    func thread(_ id: UUID) -> ChatThread? {
        threadCells[id]?.value ?? nil
    }

    var localSearchScope: [UUID: LocalSearchService.Scope] {
        guard isLibraryLoaded, !isTransferringWorkspace else { return [:] }
        let projectPaths = Dictionary(projects.map { ($0.id, $0.path) }, uniquingKeysWith: { first, _ in first })
        return threads.reduce(into: [:]) { scope, thread in
            guard !thread.isArchived, !thread.isInPanel, !thread.isVoiceSession,
                  let path = projectPaths[thread.projectID] else { return }
            let roots = [path] + (thread.worktreePath.map { [$0] } ?? [])
            scope[thread.id] = .init(projectID: thread.projectID, roots: roots)
        }
    }

    func workspaceNavigationThread(_ id: UUID, in projectID: UUID? = nil) -> ChatThread? {
        guard let thread = thread(id), !thread.isArchived, project(thread.projectID) != nil,
              projectID == nil || projectID == thread.projectID else { return nil }
        return thread
    }

    func workspaceNavigationProject(matching target: Project, requireCurrent: Bool = false) -> Project? {
        guard isLibraryLoaded, !isTransferringWorkspace,
              let project = project(target.id), project.path == target.path,
              !requireCurrent || currentProject?.id == target.id else { return nil }
        return project
    }

    @discardableResult
    func navigateToWorkspaceThread(_ id: UUID, in projectID: UUID? = nil) -> Bool {
        guard isLibraryLoaded, !isTransferringWorkspace, workspaceNavigationThread(id, in: projectID) != nil else { return false }
        selectedThreadID = id
        return true
    }

    func navigateToWorkspaceProject(_ id: UUID) {
        guard isLibraryLoaded, !isTransferringWorkspace, let project = project(id) else { return }
        if selectedThread?.projectID == id, selectedThread?.isArchived == false { return }
        let savedID = settings.lastThreadID(in: id)
        let restored = restoredProjectThreadID(savedID, in: project)
        if restored == nil { pruneInvalidSavedThread(savedID, in: project) }
        activeThreadID = restored
            ?? threads(in: project).first { $0.id != savedID && isValidMainCandidate($0, in: project) }?.id
        rememberLastProject(id)
    }

    private static func isMainWorkspaceChat(_ thread: ChatThread) -> Bool {
        thread.isStandaloneListCandidate && !thread.isHelper
    }

    private func isWorkspaceAccessible(_ thread: ChatThread, in project: Project) -> Bool {
        let workspace = WorkspaceFileAccess(root: thread.worktreePath ?? project.path)
        return (try? workspace.authorize(".", operation: .list)) != nil
    }

    private func isValidMainCandidate(_ thread: ChatThread, in project: Project) -> Bool {
        Self.isMainWorkspaceChat(thread) && isWorkspaceAccessible(thread, in: project)
    }

    private func pruneInvalidSavedThread(_ savedID: UUID?, in project: Project) {
        guard let savedID else { return }
        guard let thread = workspaceNavigationThread(savedID, in: project.id),
              Self.isMainWorkspaceChat(thread) else {
            settings.forgetProjectThread(in: project.id)
            return
        }
    }

    func restoredProjectThreadID(_ savedID: UUID?, in project: Project) -> UUID? {
        guard workspaceNavigationProject(matching: project) != nil,
              let id = savedID,
              let thread = workspaceNavigationThread(id, in: project.id),
              isValidMainCandidate(thread, in: project) else { return nil }
        return id
    }

    func navigateFromThreadNotification(_ id: UUID) {
        guard isLibraryLoaded else {
            pendingNotificationThreadID = id
            return
        }
        if navigateToWorkspaceThread(id) { WindowManager.shared.hideSettings() }
    }

    func openSearchResult(_ result: LocalSearchService.Match) {
        guard localSearchScope[result.threadID] == result.scope,
              navigateToWorkspaceThread(result.threadID, in: result.scope.projectID) else { return }
        WindowManager.shared.hideSettings()
        if let target = result.artifact, target.workspace == workingDirectory {
            localSearchFileRequest = .init(threadID: result.threadID, scope: result.scope, target: target)
            runtime(for: result.threadID).isIDESectionVisible = true
        }
        isCommandPalettePresented = false
    }

    private func invalidateSearchEntries(_ ids: Set<UUID>) {
        guard !ids.isEmpty else { return }
        Task {
            await localSearch.forgetThreads(ids)
            NotificationCenter.default.post(name: Storage.searchSourceDidChange, object: nil)
        }
    }

    var selectedThread: ChatThread? {
        selectedThreadID.flatMap(thread)
    }

    var currentProject: Project? {
        if let selectedThread, let current = project(selectedThread.projectID) { return current }
        if let lastID = settings.lastProjectID, let last = project(lastID) { return last }
        // No selection (for example after relaunch): stay in the folder you last worked in
        // instead of jumping back to the first project ever added.
        if let recent = threads.filter({ !$0.isArchived && !$0.isInPanel }).max(by: { $0.updatedAt < $1.updatedAt }),
           let recentProject = project(recent.projectID) { return recentProject }
        return projects.first
    }

    private func rememberLastProject(_ id: UUID) {
        guard project(id) != nil else { return }
        if settings.lastProjectID != id { settings.lastProjectID = id }
    }

    /// The project's top-level threads, in sidebar order: the settled ones last, latest
    /// settled first. A helper whose parent is among them sits under that parent instead
    /// (see `helpers(of:)`); an ordinary helper whose parent is gone or archived stands
    /// on its own. Hydra heads only appear under their lead, even across projects.
    func threads(
        in project: Project,
        excludingGrouped: Bool = false,
        extraAutoPinnedIDs: Set<UUID> = []
    ) -> [ChatThread] {
        let validGroupIDs = Set(sidebarGroups.map(\.id))
        let shown = (threadIndex.projects[project.id] ?? []).map { threads[$0] }
            .filter { thread in
                guard thread.isStandaloneListCandidate else { return false }
                if excludingGrouped, !thread.isSettled, let gid = thread.groupID, validGroupIDs.contains(gid) {
                    return false
                }
                return true
            }
        let shownIDs = Set(shown.map(\.id))
        let shownOpenIDs = Set(shown.filter { !$0.isSettled }.map(\.id))
        let visibleHeadIDs = visibleThreadModeHeadIDs(in: shown)
        let visibleForkSources = shownOpenIDs.union(visibleHeadIDs)
        let groupByID = Dictionary(uniqueKeysWithValues: shown.map { ($0.id, effectiveGroupID(of: $0, validGroupIDs: validGroupIDs)) })
        return shown
            .filter { thread in
                if let parent = thread.parentThreadID, shownIDs.contains(parent) { return false }
                if isNestedFork(thread, visibleSources: visibleForkSources, groupByID: groupByID, extraUnnestedIDs: extraAutoPinnedIDs) { return false }
                return true
            }
            .sorted { lhs, rhs in
                if lhs.isSettled != rhs.isSettled { return rhs.isSettled }
                if lhs.isSettled { return Self.settledFirst(lhs, rhs) }
                if lhs.isPinned != rhs.isPinned { return lhs.isPinned }
                let lhsAuto = extraAutoPinnedIDs.contains(lhs.id)
                let rhsAuto = extraAutoPinnedIDs.contains(rhs.id)
                if lhsAuto != rhsAuto { return lhsAuto }
                switch (lhs.sortOrder, rhs.sortOrder) {
                case let (left?, right?) where left != right: return left < right
                // Threads created after a reorder have no place yet and stay on top.
                case (nil, .some): return true
                case (.some, nil): return false
                default: return lhs.createdAt > rhs.createdAt
                }
            }
    }

    /// Open standalone threads assigned to user-defined sidebar group `groupID`, ordered for display.
    func threads(inSidebarGroup groupID: UUID, extraAutoPinnedIDs: Set<UUID> = []) -> [ChatThread] {
        guard sidebarGroup(groupID) != nil else { return [] }
        let shown = threads.filter { $0.isStandaloneListCandidate && !$0.isSettled && $0.groupID == groupID }
        let shownIDs = Set(shown.map(\.id))
        let visibleSources = shownIDs.union(visibleThreadModeHeadIDs(in: shown))
        let groupByID = Dictionary(uniqueKeysWithValues: shown.map { ($0.id, UUID?.some(groupID)) })
        return shown
            .filter { !isNestedFork($0, visibleSources: visibleSources, groupByID: groupByID, extraUnnestedIDs: extraAutoPinnedIDs) }
            .sorted { lhs, rhs in
                if lhs.isPinned != rhs.isPinned { return lhs.isPinned }
                let lhsAuto = extraAutoPinnedIDs.contains(lhs.id)
                let rhsAuto = extraAutoPinnedIDs.contains(rhs.id)
                if lhsAuto != rhsAuto { return lhsAuto }
                switch (lhs.sortOrder, rhs.sortOrder) {
                case let (left?, right?) where left != right: return left < right
                case (nil, .some): return true
                case (.some, nil): return false
                default: return lhs.createdAt > rhs.createdAt
                }
            }
    }

    private func effectiveGroupID(of thread: ChatThread, validGroupIDs: Set<UUID>) -> UUID? {
        guard let gid = thread.groupID, validGroupIDs.contains(gid) else { return nil }
        return gid
    }

    /// Standalone open, unpinned threads forked directly from `sourceID`, matching the source's group.
    func forks(of sourceID: UUID, extraUnnestedIDs: Set<UUID> = []) -> [ChatThread] {
        let validGroupIDs = Set(sidebarGroups.map(\.id))
        let sourceGroup: UUID? = thread(sourceID).flatMap { src in
            if let parentID = src.parentThreadID, let parent = thread(parentID) {
                return effectiveGroupID(of: parent, validGroupIDs: validGroupIDs)
            }
            return effectiveGroupID(of: src, validGroupIDs: validGroupIDs)
        }
        return threads
            .filter {
                $0.isStandaloneListCandidate && !$0.isSettled && !$0.isPinned
                    && !extraUnnestedIDs.contains($0.id)
                    && $0.forkedFromThreadID == sourceID
                    && effectiveGroupID(of: $0, validGroupIDs: validGroupIDs) == sourceGroup
            }
            .sorted { lhs, rhs in
                switch (lhs.sortOrder, rhs.sortOrder) {
                case let (left?, right?) where left != right: return left < right
                case (nil, .some): return true
                case (.some, nil): return false
                default: return lhs.createdAt > rhs.createdAt
                }
            }
    }

    /// Whether `thread` renders nested beneath one of `visibleSources` rather than top-level.
    func isNestedFork(_ thread: ChatThread, visibleSources: Set<UUID>, groupByID: [UUID: UUID?]? = nil, extraUnnestedIDs: Set<UUID> = []) -> Bool {
        guard thread.isStandaloneListCandidate, !thread.isSettled, !thread.isPinned,
              !extraUnnestedIDs.contains(thread.id),
              let sourceID = thread.forkedFromThreadID, visibleSources.contains(sourceID) else { return false }
        if let groupByID {
            let validGroupIDs = Set(sidebarGroups.map(\.id))
            let sourceGroup = groupByID[sourceID] ?? effectiveGroupID(of: self.thread(sourceID) ?? thread, validGroupIDs: validGroupIDs)
            return effectiveGroupID(of: thread, validGroupIDs: validGroupIDs) == sourceGroup
        }
        return true
    }

    /// IDs of Hydra heads visibly rendered as rows under an open thread-mode parent in `parents`.
    func visibleThreadModeHeadIDs(in parents: [ChatThread]) -> Set<UUID> {
        var visible = Set<UUID>()
        for parent in parents where !parent.isSettled && !parent.foldsHelpers && parent.hydraThreadMode {
            for helper in helpers(of: parent.id) where helper.isHydraHead {
                guard !settings.isSidebarGroupCollapsed(parent: parent.id, provider: helper.provider) else { continue }
                visible.insert(helper.id)
            }
        }
        return visible
    }

    /// Places a thread directly above or below another thread in the same project.
    /// Places a thread directly above or below another in its project. Returns whether the
    /// order changed, for a live drag that swaps one neighbour at a time.
    @discardableResult
    func moveThread(_ id: UUID, to targetID: UUID, placeAfter: Bool, extraAutoPinnedIDs: Set<UUID> = []) -> Bool {
        guard id != targetID, let moving = thread(id), let target = thread(targetID),
              !moving.isSettled, !target.isSettled else { return false }
        if !moving.isPinned, !target.isPinned,
           extraAutoPinnedIDs.contains(id) != extraAutoPinnedIDs.contains(targetID) {
            return false
        }
        let validGroupIDs = Set(sidebarGroups.map(\.id))
        let movingGroup = effectiveGroupID(of: moving, validGroupIDs: validGroupIDs)
        let targetGroup = effectiveGroupID(of: target, validGroupIDs: validGroupIDs)
        let before: [UUID]
        if let targetGroup, movingGroup == targetGroup {
            before = threads(inSidebarGroup: targetGroup, extraAutoPinnedIDs: extraAutoPinnedIDs).map(\.id)
        } else {
            guard movingGroup == nil, targetGroup == nil,
                  moving.projectID == target.projectID, let project = project(moving.projectID) else { return false }
            before = threads(in: project, excludingGrouped: true, extraAutoPinnedIDs: extraAutoPinnedIDs).filter { !$0.isSettled }.map(\.id)
        }
        var order = before
        order.removeAll { $0 == id }
        guard let index = order.firstIndex(of: targetID) else { return false }
        order.insert(id, at: placeAfter ? index + 1 : index)
        guard order != before else { return false }
        updateThreads(order) { position, thread in
            if thread.id == id { thread.isPinned = target.isPinned }
            thread.sortOrder = Double(position)
        }
        return true
    }

    /// Places a thread directly above or below another within the same group of the activity
    /// layout. Returns whether the order changed.
    @discardableResult
    func moveInActivity(_ id: UUID, to targetID: UUID, placeAfter: Bool, among peers: [UUID]) -> Bool {
        guard id != targetID, peers.contains(id), peers.contains(targetID) else { return false }
        var order = peers
        order.removeAll { $0 == id }
        guard let index = order.firstIndex(of: targetID) else { return false }
        order.insert(id, at: placeAfter ? index + 1 : index)
        guard order != peers else { return false }
        let calendar = Calendar.current
        updateThreads(order) { position, thread in
            thread.activityOrder = Double(position)
            thread.activityOrderDay = calendar.startOfDay(for: thread.updatedAt)
        }
        return true
    }

    var archivedThreads: [ChatThread] {
        threads.filter(\.isArchived).sorted { $0.updatedAt > $1.updatedAt }
    }

    /// The order among settled threads: the one settled last comes first.
    nonisolated static func settledFirst(_ lhs: ChatThread, _ rhs: ChatThread) -> Bool {
        (lhs.settledAt ?? lhs.updatedAt) > (rhs.settledAt ?? rhs.updatedAt)
    }

    /// Threads in the order the sidebar shows them, for keyboard navigation: expanded user groups first,
    /// then each expanded project's ungrouped threads, each followed by its helpers and un-folded nested forks.
    var sidebarThreads: [ChatThread] {
        var result: [ChatThread] = []
        let validGroupIDs = Set(sidebarGroups.map(\.id))
        for group in orderedSidebarGroups where !group.collapsed {
            let members = threads(inSidebarGroup: group.id)
            let visibleSources = Set(members.map(\.id)).union(visibleThreadModeHeadIDs(in: members))
            for member in members {
                result.append(member)
                if !member.foldsHelpers {
                    for helper in helpers(of: member.id) {
                        result.append(helper)
                        appendNestedForks(of: helper.id, visibleSources: visibleSources, visited: [member.id, helper.id], into: &result)
                    }
                }
                appendNestedForks(of: member.id, visibleSources: visibleSources, visited: [member.id], into: &result)
            }
        }
        for project in projects where project.isExpanded {
            let shown = (threadIndex.projects[project.id] ?? []).map { threads[$0] }
                .filter { $0.isStandaloneListCandidate && ($0.isSettled || $0.groupID.map { !validGroupIDs.contains($0) } ?? true) }
            let visibleSources = Set(shown.filter { !$0.isSettled }.map(\.id))
                .union(visibleThreadModeHeadIDs(in: shown))
            for thread in threads(in: project, excludingGrouped: true) {
                result.append(thread)
                guard !thread.isSettled else { continue }
                if !thread.foldsHelpers {
                    for helper in helpers(of: thread.id) {
                        result.append(helper)
                        appendNestedForks(of: helper.id, visibleSources: visibleSources, visited: [thread.id, helper.id], into: &result)
                    }
                }
                appendNestedForks(of: thread.id, visibleSources: visibleSources, visited: [thread.id], into: &result)
            }
        }
        return result
    }

    private func appendNestedForks(of sourceID: UUID, visibleSources: Set<UUID>, visited: Set<UUID>, into result: inout [ChatThread]) {
        guard visibleSources.contains(sourceID), !(thread(sourceID)?.foldsForks ?? false) else { return }
        for forked in forks(of: sourceID) where !visited.contains(forked.id) {
            result.append(forked)
            var nextVisited = visited
            nextVisited.insert(forked.id)
            appendNestedForks(of: forked.id, visibleSources: visibleSources, visited: nextVisited, into: &result)
        }
    }

    /// The helpers that sit under a thread in the sidebar: spawned from it and not archived.
    /// Heads are there from the moment they go out, still in the lead's panel or not, so a
    /// chat with a team at work shows it; a helper popped out into its own panel is the
    /// one kind that leaves the list. Newest first, like the threads around them.
    func helpers(of parentID: UUID) -> [ChatThread] {
        children(of: parentID)
            .filter { !$0.isArchived && (!$0.isInPanel || $0.isHydraHead) }
            .sorted { $0.createdAt > $1.createdAt }
    }

    /// The heads a lead still shows in its floating panel, in the order they were sent out.
    /// The same list as `hydraHeads(of:)`, read through this thread's own cells: a write to
    /// a head of some other chat never re-renders this one.
    func panelHeads(of parentID: UUID) -> [ChatThread] {
        children(of: parentID)
            .filter { $0.isInPanel && !$0.isArchived && $0.isHydraHead }
            // A head sits in its roster place, in the order they were sent out.
            .sorted {
                let places = ($0.hydra?.index ?? Int.max, $1.hydra?.index ?? Int.max)
                return places.0 == places.1 ? $0.createdAt < $1.createdAt : places.0 < places.1
            }
    }

    /// The helper a thread spawned and still shows in its floating panel, if any, read
    /// through this thread's own cells. Heads have a panel of their own (`panelHeads(of:)`).
    func panelSubagent(of parentID: UUID) -> ChatThread? {
        children(of: parentID).first { $0.isInPanel && !$0.isArchived && !$0.isHydraHead }
    }

    func toggleHelpersFold(_ parentID: UUID) {
        updateThread(parentID) { $0.foldsHelpers.toggle() }
    }

    func toggleForksFold(_ sourceID: UUID) {
        updateThread(sourceID) { $0.foldsForks.toggle() }
    }

    func runtime(for id: UUID) -> ThreadRuntime {
        runtimeLastAccess[id] = ContinuousClock.now
        if let runtime = runtimes[id] { return runtime }
        let runtime = ThreadRuntime(threadID: id, app: self)
        runtimes[id] = runtime
        if !runtimeCapacityScheduled {
            runtimeCapacityScheduled = true
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.runtimeCapacityScheduled = false
                self.releaseExcessIdleRuntimes()
            }
        }
        return runtime
    }

    private func releaseExcessIdleRuntimes() {
        guard runtimes.count > 12 else { return }
        let fallback = ContinuousClock.now
        let candidates = runtimes.keys.sorted {
            (runtimeLastAccess[$0] ?? fallback) < (runtimeLastAccess[$1] ?? fallback)
        }
        for id in candidates {
            guard runtimes.count > 12 else { break }
            releaseIdleRuntime(id)
        }
    }

    func existingRuntime(for id: UUID) -> ThreadRuntime? {
        runtimes[id]
    }

    /// Every runtime alive right now, for checks that span chats (a merge still in flight at quit).
    var liveRuntimes: [ThreadRuntime] { Array(runtimes.values) }

    /// Decodes threads' histories ahead of time, off the main thread, so opening one costs no
    /// parse on the click. Threads already open have their history in memory and are skipped.
    func warmDocuments(_ ids: [UUID]) {
        let cold = ids.filter { runtimes[$0] == nil }
        guard !cold.isEmpty else { return }
        DocumentPrefetch.shared.warm(cold)
    }

    /// The rows either side of the selection within the thread's project, for the
    /// arrow keys and the next click.
    private func warmNeighbors(of id: UUID?) {
        warmDocuments(neighbors(of: id))
    }

    /// The rows either side of a thread within its project: what the arrow keys and the
    /// next click are most likely to open.
    func neighbors(of id: UUID?) -> [UUID] {
        guard let id, let thread = thread(id), let project = project(thread.projectID) else { return [] }
        let order = threads(in: project)
        guard let index = order.firstIndex(where: { $0.id == id }) else { return [] }
        var neighbors: [UUID] = []
        if index > 0 { neighbors.append(order[index - 1].id) }
        if index + 1 < order.count { neighbors.append(order[index + 1].id) }
        return neighbors
    }

    /// A thread left alone for ten minutes gives its agent process back, and its history
    /// with it when nothing but the saved document would be lost: the runtime goes, and
    /// opening the thread again reads it back from disk, with the provider session id on
    /// the thread resuming the conversation. A thread with a draft, an edit under way, work
    /// still owed to it or a terminal keeps its runtime, session stopped.
    private func scheduleIdleSessionStop(leaving id: UUID?) {
        guard isLibraryLoaded else { return }
        if let selectedThreadID {
            idleSessionStops.removeValue(forKey: selectedThreadID)?.cancel()
        }
        guard let id, runtimes[id] != nil else { return }
        idleSessionStops[id]?.cancel()
        idleSessionStops[id] = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(600))
                guard !Task.isCancelled, let self, self.selectedThreadID != id, let runtime = self.runtimes[id] else { return }
                // A turn still working keeps its session, and so does a voice call;
                // check again after the next interval.
                guard !runtime.isRunning, self.voice.threadID != id else { continue }
                runtime.stopSession()
                self.idleSessionStops[id] = nil
                self.releaseIdleRuntime(id)
                return
            }
        }
    }

    /// Drops an idle thread's runtime once its document is on its way to disk. Returns
    /// whether it did; a runtime holding anything the document does not stays.
    @discardableResult
    func releaseIdleRuntime(_ id: UUID) -> Bool {
        guard let runtime = runtimes[id], selectedThreadID != id, voice.threadID != id, let thread = thread(id),
              // A thread shown beside the selection, in its panel, is on screen.
              thread.parentThreadID == nil || thread.parentThreadID != selectedThreadID,
              !thread.isInPanel, thread.hydra?.status != .running,
              // The idle phase and the empty draft are inside
              // `runtime.holdsOnlyPersistedState` (via `isQuiescent`), so only the
              // queue that no shared list carries is checked here.
              runtime.followUps.isEmpty,
              runtime.holdsOnlyPersistedState, !sessionsToRelease.contains(id),
              !autoContinue.hasPendingWork(for: id), terminals.sessions(for: id).isEmpty,
              !children(of: id).contains(where: {
                  $0.hydra?.status == .running || existingRuntime(for: $0.id)?.isRunning == true
              }) else { return false }
        // The save is queued before the runtime goes; a read that follows waits for it
        // (see `Storage.readDocument`), so the thread can never come back older than it left.
        runtime.saveNow()
        runtime.cancelPersistence()
        runtimes[id] = nil
        TimelineBlockCache.discard(for: id)
        runtimeLastAccess[id] = nil
        idleSessionStops.removeValue(forKey: id)?.cancel()
        runtimeEvictionRevision &+= 1
        return true
    }

    var workingDirectory: String? {
        guard let thread = selectedThread, let project = project(thread.projectID) else { return nil }
        return thread.worktreePath ?? project.path
    }

    // MARK: - Projects

    @discardableResult
    func addProject(at url: URL) -> Project {
        let path = url.standardizedFileURL.path
        if let existing = projects.first(where: { $0.path == path }) { return existing }
        var project = Project(name: url.lastPathComponent, path: path)
        project.scripts = ProjectFile.scripts(at: url)
        projects.append(project)
        scheduleSave()
        return project
    }

    func chooseProjectFolder() {
        guard let added = addProjectsFromPanel() else { return }
        newThread(in: added)
    }

    /// The folder panel: every chosen folder joins the sidebar as a project and the last
    /// one added comes back, or nil when the panel was cancelled. Nothing else is made
    /// here, so a caller that already has a thread on screen (the new-thread prompt) can
    /// move that thread into the folder instead of leaving a second empty thread behind.
    @discardableResult
    func addProjectsFromPanel() -> Project? {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = true
        panel.prompt = "Add project"
        panel.message = "Choose a folder for your agents to work in."
        guard panel.runModal() == .OK else { return nil }
        var added: Project?
        for url in panel.urls { added = addProject(at: url) }
        return added
    }

    func updateProject(_ id: UUID, _ change: (inout Project) -> Void) {
        guard let index = projects.firstIndex(where: { $0.id == id }) else { return }
        var project = projects[index]
        change(&project)
        guard project != projects[index] else { return }
        let changesSearchScope = project.path != projects[index].path
        projects[index] = project
        if changesSearchScope {
            invalidateSearchEntries(Set(threadStorage.filter { $0.projectID == id }.map(\.id)))
        }
        scheduleSave()
    }

    func removeProject(_ project: Project) {
        for thread in threads where thread.projectID == project.id {
            discardThreadState(thread)
        }
        threads.removeAll { $0.projectID == project.id }
        projects.removeAll { $0.id == project.id }
        settings.forgetProjectThread(in: project.id)
        if settings.lastProjectID == project.id { settings.lastProjectID = nil }
        if selectedThread == nil { selectedThreadID = nil }
        scheduleSave()
    }

    // MARK: - Threads

    /// Restores the most relevant existing chat in the last project without making launch
    /// an implicit "New thread" action. Accessible interrupted work wins, followed by
    /// the last explicit selection and then the latest main chat.
    func openThreadOnLaunch() {
        guard isLibraryLoaded else {
            restoreSelectionAfterLoad = true
            return
        }
        restoreSelectionAfterLoad = false
        guard let project = currentProject else { return }
        let savedID = settings.lastThreadID(in: project.id)
        if let interrupted = threads
            .filter({
                $0.projectID == project.id && $0.lastStatus == .interrupted
                    && restoredProjectThreadID($0.id, in: project) != nil
            })
            .max(by: { $0.updatedAt < $1.updatedAt }) {
            activeThreadID = interrupted.id
            return
        }
        if let restoredID = restoredProjectThreadID(savedID, in: project) {
            activeThreadID = restoredID
            return
        }
        pruneInvalidSavedThread(savedID, in: project)
        let latest = threads
            .filter {
                $0.projectID == project.id && $0.id != savedID && isValidMainCandidate($0, in: project)
            }
            .max { $0.updatedAt < $1.updatedAt }
        activeThreadID = latest?.id
    }

    @discardableResult
    func newThread(in project: Project? = nil, workspace: WorkspaceMode? = nil) -> ChatThread? {
        guard libraryRecovery == nil, libraryStartupError == nil else {
            showToast("Restore access to the library before creating a thread.")
            return nil
        }
        guard let project = project ?? currentProject else {
            chooseProjectFolder()
            return nil
        }
        let thread = makeThread(in: project, carrying: selectedThread)
        threads.append(thread)
        updateProject(project.id) { $0.isExpanded = true }
        rememberLastProject(project.id)
        selectedThreadID = thread.id
        scheduleSave()
        if (workspace ?? settings.defaultWorkspaceMode) == .worktree {
            Task { await createWorktree(for: thread.id) }
        }
        return thread
    }

    func ensureHandoffDestination(_ intent: ContinuationHandoffIntent, projectID: UUID) async -> Bool {
        guard persistenceEnabled, isLibraryLoaded || EnsembyteApp.isUnitTestHost, !isCommittingWorkspaceArchive,
              libraryRecovery == nil, project(projectID) != nil,
              let account = providers.accounts.account(intent.destinationAccountID),
              account.provider == intent.destinationProvider, providers.isLiveAccount(account) else { return false }
        if let existing = thread(intent.destinationThreadID) {
            guard existing.projectID == projectID else { return false }
        }
        guard await DiskWriter.shared.prepareHandoffDestination(intent), project(projectID) != nil else { return false }
        let sourceAccountID = intent.continuesInSourceThread
            ? existingRuntime(for: intent.sourceThreadID)?.continuationCheckpoint?.accountID
            : thread(intent.sourceThreadID)?.providerAccountID
        if intent.continuesInSourceThread {
            guard thread(intent.sourceThreadID)?.projectID == projectID,
                  let runtime = existingRuntime(for: intent.sourceThreadID),
                  runtime.bindAutomaticHandoff(intent) else { return false }
        } else if thread(intent.destinationThreadID) == nil {
            let source = intent.autoStart ? thread(intent.sourceThreadID) : nil
            var destination = ChatThread(projectID: projectID, provider: intent.destinationProvider,
                                         model: source?.model ?? providers.defaultModel(for: intent.destinationProvider)?.id,
                                         effort: source?.effort,
                                         runtimeMode: source?.runtimeMode ?? .supervised,
                                         fastMode: source?.fastMode ?? false)
            destination.id = intent.destinationThreadID
            destination.providerAccountID = intent.destinationAccountID
            destination.providerAccountPrincipal = intent.destinationPrincipal
            destination.handoffSourceThreadID = intent.sourceThreadID
            if let source {
                if source.provider == destination.provider { destination.effortGuidance = source.effortGuidance }
                destination.speedTier = source.speedTier
                destination.hydraEnabled = source.hydraEnabled
                destination.hydraThreadMode = source.hydraThreadMode
                destination.singleAgentMode = source.singleAgentMode
                if !source.isHydraHead, let worktree = source.worktreePath,
                   FileManager.default.fileExists(atPath: worktree) {
                    destination.worktreePath = worktree
                    destination.branch = source.branch
                }
            }
            threads.append(destination)
        }
        guard thread(intent.destinationThreadID)?.projectID == projectID else { return false }
        var library = buildLibrarySnapshot()
        do {
            try await DiskWriter.shared.writeOrThrow(library, to: Storage.libraryURL)
            lastLibrarySave = .now
            if intent.autoStart, selectedThreadID == intent.sourceThreadID || selectedThreadID == nil,
               let activeID = providers.accounts.activeAccount(for: intent.destinationProvider)?.id,
               activeID == sourceAccountID {
                providers.accounts.select(intent.destinationAccountID)
            }
            return thread(intent.destinationThreadID)?.projectID == projectID
        } catch {
            return false
        }
    }

    /// The chat a voice call runs in: a Codex chat in the current project, titled for the
    /// call and not selected, so the call opens over whatever the user was reading. Its
    /// model follows the open chat when that one is on Codex, otherwise Codex's default.
    func newVoiceThread() -> ChatThread? {
        guard let project = currentProject else { return nil }
        let current = selectedThread?.provider == .codex ? selectedThread : nil
        var thread = ChatThread(
            projectID: project.id,
            provider: .codex,
            model: current?.model ?? providers.defaultModel(for: .codex)?.id,
            effort: current?.effort ?? settings.lastEffort(for: .codex),
            runtimeMode: settings.defaultRuntimeMode,
            fastMode: current?.fastMode ?? false
        )
        thread.title = VoiceCatalog.orchestratorTitle
        thread.isVoiceSession = true
        thread.hasCustomTitle = true
        threads.append(thread)
        updateProject(project.id) { $0.isExpanded = true }
        scheduleSave()
        return thread
    }

    /// Forks a thread or Hydra head into a new independent persisted thread linked to its source.
    @discardableResult
    func fork(_ sourceID: UUID) -> ChatThread? {
        guard libraryRecovery == nil, libraryStartupError == nil,
              let source = thread(sourceID),
              let project = project(source.projectID) else { return nil }
        let resolvedModel = source.model ?? providers.defaultModel(for: source.provider)?.id
        var forked = ChatThread(
            projectID: project.id,
            provider: source.provider,
            model: resolvedModel,
            effort: source.effort,
            runtimeMode: source.runtimeMode,
            fastMode: source.fastMode
        )
        forked.title = Self.forkTitle(from: source)
        forked.hasCustomTitle = true
        forked.effortGuidance = source.effortGuidance
        forked.speedTier = source.speedTier
        forked.interactionMode = source.interactionMode
        forked.providerAccountID = source.providerAccountID
        forked.providerAccountPrincipal = source.providerAccountPrincipal
        forked.hydraEnabled = source.hydraEnabled
        forked.hydraPairID = source.hydraPairID
        forked.hydraThreadMode = source.hydraThreadMode
        forked.singleAgentMode = source.singleAgentMode
        forked.forkedFromThreadID = source.id
        if let sourceGroup = source.groupID, sidebarGroup(sourceGroup) != nil {
            forked.groupID = sourceGroup
        } else if let parentID = source.parentThreadID, let parentGroup = thread(parentID)?.groupID, sidebarGroup(parentGroup) != nil {
            forked.groupID = parentGroup
        }

        if source.foldsForks {
            updateThread(source.id) { $0.foldsForks = false }
        }
        threads.append(forked)
        updateProject(project.id) { $0.isExpanded = true }
        rememberLastProject(project.id)

        let sourceRuntime = existingRuntime(for: sourceID)
        if let sourceRuntime, !sourceRuntime.isLoadingHistory {
            let continuation = ThreadContinuation.capture(
                sourceID: sourceID,
                title: source.title,
                document: sourceRuntime.snapshotForPersistence()
            )
            if !continuation.context.isEmpty || !continuation.attachments.isEmpty {
                _ = runtime(for: forked.id).installForkContinuation(continuation)
            }
        } else if sourceRuntime == nil, let disk = Storage.readDocument(sourceID)?.document {
            let continuation = ThreadContinuation.capture(
                sourceID: sourceID,
                title: source.title,
                document: disk
            )
            if !continuation.context.isEmpty || !continuation.attachments.isEmpty {
                _ = runtime(for: forked.id).installForkContinuation(continuation)
            }
        } else if let sourceRuntime {
            let forkID = forked.id
            let fallbackTitle = source.title
            Task { @MainActor [weak self] in
                await sourceRuntime.ensureLoaded()
                guard let self, self.thread(forkID) != nil else { return }
                let currentTitle = self.thread(sourceID)?.title ?? fallbackTitle
                let continuation = ThreadContinuation.capture(
                    sourceID: sourceID,
                    title: currentTitle,
                    document: sourceRuntime.snapshotForPersistence()
                )
                guard !continuation.context.isEmpty || !continuation.attachments.isEmpty else { return }
                _ = await self.runtime(for: forkID).installContinuation(continuation)
            }
        }

        selectedThreadID = forked.id
        saveLibrary()
        return forked
    }

    private static func forkTitle(from source: ChatThread) -> String {
        let base = source.title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !base.isEmpty else { return "Fork: \(ChatThread.untitled)" }
        return "Fork: \(base)"
    }

    /// Copies conversation context into an unsent thread with independent provider state.
    @discardableResult
    func forwardThread(_ sourceID: UUID) async -> ChatThread? {
        guard let source = thread(sourceID), project(source.projectID) != nil else { return nil }
        let sourceRuntime = runtime(for: sourceID)
        await sourceRuntime.ensureLoaded()
        // The source can be renamed or removed while its history loads.
        guard let resolved = thread(sourceID), let project = project(resolved.projectID) else { return nil }
        let continuation = ThreadContinuation.capture(
            sourceID: sourceID,
            title: resolved.title,
            document: sourceRuntime.snapshotForPersistence()
        )
        var thread = makeThread(in: project, carrying: resolved)
        thread.title = "Continued: " + resolved.title
        thread.hasCustomTitle = true
        threads.append(thread)
        updateProject(project.id) { $0.isExpanded = true }
        rememberLastProject(project.id)
        let newRuntime = runtime(for: thread.id)
        guard await newRuntime.installContinuation(continuation), self.thread(thread.id) != nil else { return nil }
        selectedThreadID = thread.id
        scheduleSave()
        return thread
    }

    /// A chat as it would start in `project`: on `current`'s provider, model and pair when
    /// made from an open chat, otherwise on what was last used. Not yet in `threads`.
    private func makeThread(in project: Project, carrying current: ChatThread?) -> ChatThread {
        let installed = ProviderKind.allCases.filter { providers.status($0).isInstalled && settings.isEnabled($0) }
        // The project's own pair, when it has one, sets the provider before anything else.
        let projectPair = HydraPair.projectPair(project.hydraPairID, hydraOn: settings.hydraEnabled, in: hydraPickerPairs)
        // With no chat to carry from (a fresh launch), the pair last entered from the
        // picker is where the new chat starts. Before any pair has been entered since
        // this was remembered, the chat last worked in stands in: its pair if it led one,
        // and none if it had left its pair for a model of its own.
        let lastPairID = settings.lastHydraPairID
            ?? threads.filter { !$0.isHelper }.max { $0.updatedAt < $1.updatedAt }?.hydraPairID
        let lastPair = current == nil && settings.hydraEnabled
            ? lastPairID.flatMap { id in hydraPickerPairs.first { $0.id == id } }
            : nil
        var provider = projectPair?.provider ?? current?.provider ?? lastPair?.provider ?? settings.defaultProvider
        if !installed.isEmpty, !installed.contains(provider) { provider = installed[0] }
        // A chat that starts on the project's pair takes that pair's lead model. A pair with
        // no lead model keeps the current chat's model, as the picker does.
        let carriesModel = projectPair?.orchestratorModel == nil && current?.provider == provider
        let model = carriesModel ? current?.model : providers.defaultModel(for: provider)?.id
        let preference = settings.preference(for: provider, model: model)
        let lastEffort = settings.lastModel(for: provider) == model ? settings.lastEffort(for: provider) : nil
        let effort = carriesModel ? current?.effort : (preference.effort ?? lastEffort)
        let fastMode = carriesModel ? (current?.fastMode ?? false) : preference.fastMode
        var thread = ChatThread(
            projectID: project.id,
            provider: provider,
            model: model,
            effort: effort,
            runtimeMode: settings.defaultRuntimeMode,
            fastMode: fastMode
        )
        thread.effortGuidance = carriesModel ? current?.effortGuidance : preference.effortGuidance
        if carriesModel { thread.speedTier = current?.speedTier }
        // A chat made from one that leads a pair carries the pair along with the model.
        // With no chat to carry from, the last pair is where the new chat starts, on its
        // lead model and effort, provided its provider is still installed. The project's
        // pair wins over all of that: the user set it as the rule for this project, so
        // every new chat here starts on it.
        if let pair = projectPair {
            let lead = hydraLead(of: pair, for: thread)
            thread.model = lead.model
            thread.effort = lead.effort
            thread.effortGuidance = lead.guidance
            thread.fastMode = lead.fastMode
            thread.speedTier = lead.speedTier
            thread.hydraPairID = pair.id
            thread.hydraEnabled = true
        } else if carriesModel {
            thread.hydraPairID = current?.hydraPairID
        } else if let pair = lastPair, pair.provider == provider {
            let lead = hydraLead(of: pair, for: thread)
            thread.model = lead.model
            thread.effort = lead.effort
            thread.effortGuidance = lead.guidance
            thread.fastMode = lead.fastMode
            thread.speedTier = lead.speedTier
            thread.hydraPairID = pair.id
            thread.hydraEnabled = true
        }
        return thread
    }

    func updateThread(_ id: UUID, _ change: (inout ChatThread) -> Void) {
        guard let index = threadIndex.positions[id] else { return }
        let previous = threadStorage[index]
        var thread = previous
        change(&thread)
        if thread.provider != previous.provider || thread.projectID != previous.projectID {
            thread.providerAccountID = nil
            thread.providerAccountPrincipal = nil
        }
        announceLoweredPermissions()
        guard thread != previous else { return }
        threadStorage[index] = thread
        if previous.projectID != thread.projectID || previous.worktreePath != thread.worktreePath
            || previous.isArchived != thread.isArchived || previous.isInPanel != thread.isInPanel
            || previous.isVoiceSession != thread.isVoiceSession {
            invalidateSearchEntries([id])
        }
        if Self.structureChanged(previous, thread) {
            synchronizeThreads()
        } else {
            let cell = threadCells[id]
            cell?.value = thread
            threadsRevision &+= 1
        }
        scheduleSave()
    }

    func confirmLegacySessionOwner(_ presented: ChatThread, accountID: UUID) -> Bool {
        guard let current = thread(presented.id), current.providerAccountID == nil,
              current.provider == presented.provider, let sessionID = presented.providerSessionID,
              current.providerSessionID == sessionID, !current.isArchived,
              existingRuntime(for: current.id)?.isRunning != true,
              let account = providers.accounts.account(accountID), account.provider == current.provider,
              providers.isLiveAccount(account), providers.accountState(accountID).auth != .signedOut else { return false }
        updateThread(current.id) { $0.providerAccountID = accountID }
        return true
    }

    private static func structureChanged(_ previous: ChatThread, _ thread: ChatThread) -> Bool {
        previous.id != thread.id || previous.projectID != thread.projectID
            || previous.parentThreadID != thread.parentThreadID
            || previous.forkedFromThreadID != thread.forkedFromThreadID
            || previous.foldsForks != thread.foldsForks
            || previous.hydraThreadMode != thread.hydraThreadMode
            || previous.isArchived != thread.isArchived || previous.isSettled != thread.isSettled
            || previous.isInPanel != thread.isInPanel || previous.isHydraHead != thread.isHydraHead
            || previous.hydra?.index != thread.hydra?.index
            || previous.isPinned != thread.isPinned || previous.sortOrder != thread.sortOrder
            || previous.createdAt != thread.createdAt || previous.updatedAt != thread.updatedAt
            || previous.settledAt != thread.settledAt || previous.activityOrder != thread.activityOrder
            || previous.activityOrderDay != thread.activityOrderDay
            || previous.foldsHelpers != thread.foldsHelpers
    }

    /// Moves a thread to another project's folder: what the old folder's session and
    /// worktree left on it goes, the destination project opens so the row has a place to
    /// land, the last-worked-in project follows, and the sidebar is asked to bring the
    /// moved row into view. The runtime stops first, so no turn carries on against a
    /// folder the chat has left. Wrap the call in `withAnimation` to make the move glide
    /// in the sidebar; the model itself never animates.
    func moveThread(_ id: UUID, toProject project: Project) {
        existingRuntime(for: id)?.stopSession()
        updateThread(id) { thread in
            thread.projectID = project.id
            thread.worktreePath = nil
            thread.branch = nil
            thread.providerSessionID = nil
            thread.providerResumeAt = nil
        }
        updateProject(project.id) { $0.isExpanded = true }
        rememberLastProject(project.id)
        sidebarRevealThreadID = id
    }

    private func updateThreads(_ ids: [UUID], _ change: (Int, inout ChatThread) -> Void) {
        var updated = threads
        var changed = false
        for (position, id) in ids.enumerated() {
            guard let index = threadIndex.positions[id] else { continue }
            let previous = updated[index]
            change(position, &updated[index])
            changed = changed || previous != updated[index]
        }
        announceLoweredPermissions()
        guard changed else { return }
        threads = updated
        scheduleSave()
    }

    /// Floats a short notice over the window for a few seconds; a newer one replaces it.
    func showToast(_ message: String) {
        toastTask?.cancel()
        toast = AppToast(message: message)
        toastTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(5))
            guard !Task.isCancelled else { return }
            self?.toast = nil
        }
    }

    /// Tells the user, once, that a thread's permission mode was taken down because its
    /// provider cannot honour it (see `PermissionLowering`). Every way a thread comes to
    /// exist or change ends in a call here: a new thread, an edit, a move to another
    /// provider, and a library read from disk.
    private func announceLoweredPermissions() {
        guard let lowered = PermissionLowering.drain().last else { return }
        showToast("Switched to \(lowered.to.title): \(lowered.provider.displayName) does not have \(lowered.from.title) permission support.")
    }

    func rename(_ id: UUID, to title: String) {
        let trimmed = title.trimmed
        guard !trimmed.isEmpty else { return }
        updateThread(id) {
            $0.title = trimmed
            $0.hasCustomTitle = true
        }
    }

    func archive(_ id: UUID) {
        guard !hasGraphLanding(in: [id] + helpers(of: id).map(\.id)) else { return }
        // The helpers under a thread go with it, and come back with it.
        for helper in helpers(of: id) { archive(helper.id) }
        if let thread = thread(id), settings.lastThreadID(in: thread.projectID) == id {
            settings.forgetProjectThread(in: thread.projectID)
        }
        if selectedThreadID == id { selectNeighbor(of: id) }
        existingRuntime(for: id)?.stopSession()
        // The thread leaves the list, so its web views stop and its tabs are dropped: the
        // models would otherwise sit in the store forever, unreached by a column switch.
        browser.resetThread(id)
        releaseHydraCopy(of: id)
        updateThread(id) {
            $0.isArchived = true
            $0.isPinned = false
            // Restored, it is a thread again, not a settled one.
            $0.isSettled = false
            $0.settledAt = nil
        }
        // An archived thread is out of the list, so its unread mark leaves the dock with it.
        updateDockBadge()
    }

    func unarchive(_ id: UUID) {
        updateThread(id) { $0.isArchived = false }
        for helper in threads where helper.parentThreadID == id && helper.isArchived {
            updateThread(helper.id) { $0.isArchived = false }
        }
        // Back in the list, an unread thread counts again.
        updateDockBadge()
    }

    /// Marks a thread finished: it drops to the bottom of its list as a small grey row,
    /// its helpers folded away with it, and stays a click away until it is reopened. Its
    /// session keeps running if it is; only the sidebar's view of it changes. The settle
    /// note sounds here unless the caller already played it on the click.
    func settle(_ id: UUID, sounds: Bool = true) {
        guard let thread = thread(id), !thread.isSettled, !thread.isHelper else { return }
        let now = Date.now
        updateThread(id) {
            $0.isSettled = true
            $0.settledAt = now
            $0.isPinned = false
            // Done with it means read.
            $0.hasUnread = false
        }
        for helper in helpers(of: id) {
            updateThread(helper.id) {
                $0.isSettled = true
                $0.settledAt = now
            }
        }
        updateDockBadge()
        if sounds { _ = playSoundCue(.settle) }
        // A settled thread stays settled across relaunch: write now, not on the debounce.
        saveLibrary()
    }

    /// Brings a settled thread back among the others, on top: reopened counts as activity.
    func reopen(_ id: UUID) {
        guard let thread = thread(id), thread.isSettled else { return }
        let now = Date.now
        updateThread(id) {
            $0.isSettled = false
            $0.settledAt = nil
            $0.updatedAt = now
            // A place dragged into before it settled no longer applies.
            $0.activityOrder = nil
            $0.activityOrderDay = nil
        }
        updateThreads(children(of: id).filter(\.isSettled).map(\.id)) { _, helper in
            helper.isSettled = false
            helper.settledAt = nil
        }
        saveLibrary()
    }

    /// Settles the thread with the sidebar's motion: the rows around it make room as it goes.
    func settleAnimated(_ id: UUID, sounds: Bool = true) {
        withAnimation(Chrome.settleFlight) { settle(id, sounds: sounds) }
    }

    /// Reopens the thread with the sidebar's motion.
    func reopenAnimated(_ id: UUID) {
        withAnimation(Chrome.settleFlight) { reopen(id) }
    }

    /// A settled thread that starts a turn is at work again, so it comes back up the list.
    func reopenIfSettled(_ id: UUID) {
        guard thread(id)?.isSettled == true else { return }
        reopenAnimated(id)
    }

    /// What the menu's, the shortcut's and the palette's finish command does to the selected
    /// thread: settles or archives it as Settings chose, and reopens a settled one.
    var finishActionTitle: String {
        if settings.threadFinishAction == .settle, selectedThread?.isSettled == true { return "Reopen thread" }
        return "\(settings.threadFinishAction.title) thread"
    }

    var finishActionSymbol: String {
        if settings.threadFinishAction == .settle, selectedThread?.isSettled == true { return "arrow.uturn.backward" }
        return settings.threadFinishAction == .settle ? "checkmark.circle" : "archivebox"
    }

    func finishSelectedThread() {
        guard let id = selectedThreadID, let thread = thread(id) else { return }
        switch settings.threadFinishAction {
        // A helper has no place of its own to settle into; it goes the archive's way.
        case .settle where thread.isHelper, .archive:
            withAnimation(Chrome.panelSlide) { archive(id) }
        case .settle:
            let request = FinishRequest(threadID: id, reopens: thread.isSettled)
            finishRequest = request
            Task {
                // No row took it up (the sidebar is hidden, say): the thread just moves.
                try? await Task.sleep(for: .milliseconds(80))
                guard finishRequest == request else { return }
                finishRequest = nil
                if request.reopens { reopenAnimated(id) } else { settleAnimated(id) }
            }
        }
    }

    /// Settles the selected thread, or reopens it when it is settled already: the shortcut's
    /// toggle, whatever General chose for Finish. A helper has no place of its own to settle
    /// into, so it stays as it is.
    func settleSelectedThread() {
        guard let id = selectedThreadID, let thread = thread(id), !thread.isHelper else { return }
        let request = FinishRequest(threadID: id, reopens: thread.isSettled)
        finishRequest = request
        Task {
            // No row took it up (the sidebar is hidden, say): the thread just moves.
            try? await Task.sleep(for: .milliseconds(80))
            guard finishRequest == request else { return }
            finishRequest = nil
            if request.reopens { reopenAnimated(id) } else { settleAnimated(id) }
        }
    }

    /// Asks before archiving the selected thread: its row shows the question, with
    /// Archive the answer Return gives and Delete beside it.
    func askToArchiveSelectedThread() {
        guard let id = selectedThreadID, thread(id) != nil else { return }
        // Nothing in it, nothing typed for it: there is nothing to keep, so it goes the way
        // an empty tab does, with no question. A history still being read is not "nothing".
        if let runtime = existingRuntime(for: id), !runtime.isLoadingHistory, runtime.turns.isEmpty,
           runtime.continuation == nil, runtime.draft.isEmpty, runtime.followUps.isEmpty, !runtime.isRunning {
            withAnimation(Chrome.panelSlide) { delete(id) }
            return
        }
        let request = ArchiveRequest(threadID: id)
        archiveRequest = request
        Task {
            // No row to ask on (the sidebar is hidden, say): the thread is archived, which
            // is what Return would have done.
            try? await Task.sleep(for: .milliseconds(80))
            guard archiveRequest == request else { return }
            archiveRequest = nil
            withAnimation(Chrome.panelSlide) { archive(id) }
        }
    }

    /// A settle or reopen asked for away from the row: the menu, the shortcut, the palette.
    /// The thread's row takes it up and settles the way a click on its check does, pop, note
    /// and glide included.
    struct FinishRequest: Equatable {
        let id = UUID()
        let threadID: UUID
        let reopens: Bool
    }

    var finishRequest: FinishRequest?

    /// An archive asked for with the shortcut, which the thread's row takes up as a
    /// question on itself.
    struct ArchiveRequest: Equatable {
        let id = UUID()
        let threadID: UUID
    }

    var archiveRequest: ArchiveRequest?

    func delete(_ id: UUID, removeWorktree: Bool = false) {
        guard let thread = thread(id) else { return }
        guard !hasGraphLanding(in: [id] + children(of: id).map(\.id)) else { return }
        // A helper still in its panel goes with the thread it belongs to.
        for helper in children(of: id) { delete(helper.id) }
        if settings.lastThreadID(in: thread.projectID) == id {
            settings.forgetProjectThread(in: thread.projectID)
        }
        if selectedThreadID == id { selectNeighbor(of: id) }
        // A head deleted mid-job reports to its lead as stopped, so the batch it was in
        // settles and the lead's waiting heads and merge go on rather than waiting for it.
        if thread.isHydraHead, thread.hydra?.isFinished == false {
            finishHydraHead(id, status: .interrupted, summary: nil)
        }
        preserveHydraProjectFence(for: id)
        discardThreadState(thread)
        promoteForks(of: Set([id]))
        threads.removeAll { $0.id == id }
        if thread.hydra?.graphTaskID == nil, let project = project(thread.projectID) {
            let git = Git(project.path)
            // A head's copy of the checkout was Ensembyte's to make, so it always goes unless another thread shares it.
            let candidateWorktree = removeWorktree || thread.hydra?.hasOwnCopy == true ? thread.worktreePath : nil
            let worktree = candidateWorktree.flatMap { path in
                let canonicalTarget = Self.canonicalWorktreePath(path)
                return threads.contains(where: { other in
                    other.id != id && other.worktreePath.map(Self.canonicalWorktreePath) == canonicalTarget
                }) ? nil : path
            }
            Task {
                await git.deleteCheckpoints(thread: id)
                if let worktree { try? await git.removeWorktree(at: worktree) }
            }
        }
        updateDockBadge()
        saveLibrary()
    }

    /// Deletes archived threads. Graph worktrees and their Git checkpoints stay available for goal recovery.
    func deleteArchivedThreads() {
        deleteThreads(threads.filter(\.isArchived))
    }

    /// The threads the sidebar's "Delete settled and archived" clears: every archived one and
    /// every settled one not still at work. A settled thread's helpers go with it, so only
    /// the threads themselves count.
    var finishedThreads: [ChatThread] {
        threads.filter { thread in
            if thread.isArchived { return true }
            guard thread.isSettled, !thread.isHelper else { return false }
            let runtime = existingRuntime(for: thread.id)
            return runtime?.isRunning != true && runtime?.isHydraMerging != true
        }
    }

    /// Deletes every settled and archived thread at once, the way Delete all clears the archive.
    func deleteFinishedThreads() {
        deleteThreads(finishedThreads)
    }

    /// The Thread menu's way in: there is no row to hang a popover from, so the question
    /// is an alert, asked only when Settings wants deletes confirmed.
    func askToDeleteFinishedThreads() {
        let count = finishedThreads.count
        guard count > 0 else { return }
        if settings.confirmBeforeDeleting {
            let alert = NSAlert()
            alert.messageText = count == 1 ? "Delete the finished thread?" : "Delete all \(count) settled and archived threads?"
            alert.informativeText = "Their histories will be removed. Files in your projects stay as they are."
            alert.alertStyle = .warning
            alert.addButton(withTitle: count == 1 ? "Delete Thread" : "Delete \(count) Threads").hasDestructiveAction = true
            alert.addButton(withTitle: "Cancel")
            guard alert.runModal() == .alertFirstButtonReturn else { return }
        }
        withAnimation(Chrome.panelSlide) { deleteFinishedThreads() }
    }

    private func hasGraphLanding(in ids: [UUID]) -> Bool {
        ids.contains { existingRuntime(for: $0)?.hydraGraphHeadLifecycle.isLanding == true }
    }

    private func deleteThreads(_ doomed: [ChatThread]) {
        guard !doomed.isEmpty else { return }
        // Helpers still in a deleted thread's panel go with it.
        let doomedIDs = Set(doomed.map(\.id))
        let removed = doomed + threads.filter { helper in
            guard let parent = helper.parentThreadID else { return false }
            return doomedIDs.contains(parent) && !doomedIDs.contains(helper.id)
        }
        guard !hasGraphLanding(in: removed.map(\.id)) else { return }
        // A head deleted mid-job reports to its lead as stopped, as a single delete does.
        for head in removed where head.hydra?.isFinished == false {
            finishHydraHead(head.id, status: .interrupted, summary: nil)
        }
        for projectID in Set(removed.map(\.projectID)) {
            if let savedID = settings.lastThreadID(in: projectID),
               removed.contains(where: { $0.id == savedID }) {
                settings.forgetProjectThread(in: projectID)
            }
        }
        if let selectedThreadID, removed.contains(where: { $0.id == selectedThreadID }) {
            self.selectedThreadID = nil
        }
        let removedIDs = Set(removed.map(\.id))
        let remainingWorktrees = Set(
            threads.filter { !removedIDs.contains($0.id) }
                .compactMap { $0.worktreePath.map(Self.canonicalWorktreePath) }
        )
        var cleanup: [(directory: String, threadID: UUID, copy: String?)] = []
        cleanup.reserveCapacity(removed.count)
        for thread in removed {
            preserveHydraProjectFence(for: thread.id)
            discardThreadState(thread, deletingDocument: false)
            if thread.hydra?.graphTaskID == nil, let project = project(thread.projectID) {
                let ownedCopy = thread.hydra?.hasOwnCopy == true ? thread.worktreePath : nil
                let copy = ownedCopy.flatMap { remainingWorktrees.contains(Self.canonicalWorktreePath($0)) ? nil : $0 }
                cleanup.append((project.path, thread.id, copy))
            }
        }
        Storage.deleteDocuments(removed.map(\.id))
        Task {
            for item in cleanup {
                let git = Git(item.directory)
                await git.deleteCheckpoints(thread: item.threadID)
                if let copy = item.copy { try? await git.removeWorktree(at: copy) }
            }
        }
        promoteForks(of: removedIDs)
        threads.removeAll { removedIDs.contains($0.id) }
        updateDockBadge()
        scheduleSave()
    }

    private static func canonicalWorktreePath(_ path: String) -> String {
        URL(fileURLWithPath: path).standardizedFileURL.resolvingSymlinksInPath().path
    }

    /// Promotes direct forks of any deleted thread or head to top-level instead of deleting them.
    private func promoteForks(of deletedIDs: Set<UUID>) {
        guard !deletedIDs.isEmpty else { return }
        var changed = false
        var updated = threads
        for index in updated.indices {
            guard !deletedIDs.contains(updated[index].id),
                  let source = updated[index].forkedFromThreadID,
                  deletedIDs.contains(source) else { continue }
            updated[index].forkedFromThreadID = nil
            changed = true
        }
        if changed { threads = updated }
    }

    // MARK: - Subagents

    /// Helpers whose panel closed while they worked: their session goes once the
    /// interrupted turn has finished (see turnFinished).
    @ObservationIgnored private var sessionsToRelease: Set<UUID> = []

    /// The helper a thread spawned and still shows in its floating panel, if any. Hydra
    /// heads have a panel of their own (see `hydraHeads(of:)`).
    func subagent(of parentID: UUID) -> ChatThread? {
        panelSubagent(of: parentID)
    }

    /// Adds a thread the app made for another thread: a head, say. The caller selects it
    /// or leaves it in a panel as it sees fit.
    func insertThread(_ thread: ChatThread) {
        threads.append(thread)
        scheduleSave()
    }

    /// Spawns a helper thread beside `parentID` and sends it `prompt` at once. The helper
    /// runs on its parent's provider, model, effort and permissions, so it works exactly as
    /// the chat that spawned it would, in the project folder itself: a merge lands on the
    /// main checkout, never in a thread's worktree. A parent already showing a helper hands
    /// the prompt to that one instead: sent now when it is idle, queued behind its running
    /// turn otherwise.
    @discardableResult
    func spawnSubagent(from parentID: UUID, title: String, prompt: String) -> ChatThread? {
        guard let parent = thread(parentID) else { return nil }
        // Thread-mode leads keep helpers as nested threads, not panel members: the panel
        // query would never find one, so reuse the newest helper thread instead.
        let existing = isThreadMode(for: parentID)
            ? helpers(of: parentID).first { !$0.isHydraHead }
            : subagent(of: parentID)
        if let existing {
            let runtime = runtime(for: existing.id)
            if runtime.isRunning {
                runtime.enqueueFollowUp(text: prompt, attachments: [])
            } else {
                runtime.draft = ComposerDraft(text: prompt)
                runtime.send()
            }
            return existing
        }
        var thread = ChatThread(
            projectID: parent.projectID,
            provider: parent.provider,
            model: parent.model,
            effort: parent.effort,
            runtimeMode: parent.runtimeMode,
            fastMode: parent.fastMode
        )
        thread.speedTier = parent.speedTier
        thread.parentThreadID = parentID
        // A thread-mode lead's helper is a nested thread, never a floating panel.
        thread.isInPanel = !isThreadMode(for: parentID)
        thread.title = title
        thread.hasCustomTitle = true
        threads.append(thread)
        scheduleSave()
        let runtime = runtime(for: thread.id)
        runtime.draft = ComposerDraft(text: prompt)
        runtime.send()
        return thread
    }

    /// Closes a helper's panel: its turn stops, and it moves to the sidebar under the thread
    /// that spawned it, as a smaller row, so what it did stays a click away.
    func closeSubagent(_ id: UUID) {
        guard thread(id) != nil else { return }
        if let runtime = existingRuntime(for: id) {
            // A running turn ends as interrupted and releases its session once it has
            // (see turnFinished); an idle one has nothing to wait for.
            if runtime.isRunning {
                sessionsToRelease.insert(id)
                runtime.interrupt()
            } else {
                runtime.stopSession()
            }
        }
        updateThread(id) { $0.isInPanel = false }
    }

    private func discardThreadState(_ thread: ChatThread, deletingDocument: Bool = true) {
        idleSessionStops.removeValue(forKey: thread.id)?.cancel()
        runtimes[thread.id]?.cancelPersistence()
        runtimes[thread.id]?.stopSession()
        runtimes[thread.id] = nil
        TimelineBlockCache.discard(for: thread.id)
        // The released runtime's last-access mark and its head's door-retry count go with
        // it: neither is read again for a thread that is gone, and both would otherwise sit
        // in their tables for the rest of the app's life.
        runtimeLastAccess[thread.id] = nil
        hydraHeadRetries[thread.id] = nil
        // A pending limit-resume and a live voice call both point at the thread by id;
        // drop them here so neither outlives the deletion.
        autoContinue.cancel(thread.id)
        if voice.threadID == thread.id { voice.end() }
        terminals.closeAll(for: thread.id)
        // The thread is being deleted, so its browser pages stop and are dropped: the
        // models would otherwise sit in the store forever, unreached by a column switch.
        browser.resetThread(thread.id)
        if deletingDocument { Storage.deleteDocument(thread.id) }
    }

    private func selectNeighbor(of id: UUID) {
        let order = sidebarThreads
        guard let index = order.firstIndex(where: { $0.id == id }) else {
            activeThreadID = nil
            return
        }
        let forward = order.indices.dropFirst(index + 1).map { order[$0] }
        let backward = order[..<index].reversed()
        let neighbor = (forward + backward).first { candidate in
            guard let owner = project(candidate.projectID) else { return false }
            return isValidMainCandidate(candidate, in: owner)
        }
        activeThreadID = neighbor?.id
    }

    var topScript: ProjectScript? {
        guard let selectedThreadID, let thread = thread(selectedThreadID) else { return nil }
        return project(thread.projectID)?.scripts.first
    }

    func runScript(_ script: ProjectScript, threadID: UUID) {
        guard let thread = thread(threadID), let project = project(thread.projectID) else { return }
        terminals.run(script, threadID: threadID, directory: thread.worktreePath ?? project.path)
        runtime(for: threadID).isTerminalVisible = true
    }

    func selectThread(offset: Int) {
        let order = sidebarThreads
        guard !order.isEmpty else { return }
        guard let current = selectedThreadID, let index = order.firstIndex(where: { $0.id == current }) else {
            selectedThreadID = order.first?.id
            return
        }
        selectedThreadID = order[(index + offset + order.count) % order.count].id
    }

    func selectThread(number: Int) {
        let order = sidebarThreads
        guard order.indices.contains(number - 1) else { return }
        selectedThreadID = order[number - 1].id
    }

    func createWorktree(for threadID: UUID) async {
        guard let thread = thread(threadID), thread.worktreePath == nil, let project = project(thread.projectID) else { return }
        let git = Git(project.path)
        guard await git.isRepository(), await git.hasCommits() else {
            alert = AppAlert(title: "Worktree unavailable", message: "New worktrees need a git repository with at least one commit.")
            return
        }
        let suffix = String(threadID.uuidString.lowercased().prefix(8))
        let folder = project.name.replacingOccurrences(of: " ", with: "-").lowercased()
        let path = Storage.worktreesDirectory.appendingPathComponent("\(folder)-\(suffix)").path
        let branch = "ensembyte-code/\(suffix)"
        let base = await git.status()?.branch
        do {
            try await git.addWorktree(at: path, branch: branch, base: base)
            updateThread(threadID) {
                $0.worktreePath = path
                $0.branch = branch
            }
            for script in project.scripts where script.runOnWorktreeCreate {
                terminals.run(script, threadID: threadID, directory: path)
                runtime(for: threadID).isTerminalVisible = true
            }
        } catch {
            alert = AppAlert(title: "Could not create a worktree", message: error.localizedDescription)
        }
    }

    // MARK: - Attention

    /// Whether a thread is on screen right now: the selected thread itself, a helper in
    /// its parent's floating panel, or a sidebar helper shown inline beneath its selected
    /// parent. Sidebar helpers count only while the parent is unfolded (`foldsHelpers == false`)
    /// and not settled, which is the same condition `SidebarView` uses to show them inline.
    private func isOnScreen(_ thread: ChatThread) -> Bool {
        if selectedThreadID == thread.id { return true }
        guard let parent = thread.parentThreadID, parent == selectedThreadID else { return false }
        if thread.isInPanel { return !thread.isArchived }
        guard !thread.isArchived, let parentThread = self.thread(parent) else { return false }
        return !parentThread.isArchived && !parentThread.isInPanel
            && !parentThread.foldsHelpers && !parentThread.isSettled
    }

    @discardableResult
    func playSoundCue(_ cue: SoundCueKind) -> Bool {
        guard !CaptureRun.isEnabled,
              settings.isSoundEnabled(for: cue),
              voice?.phase.isLive != true else { return false }
        return SoundCuePlayer.play(cue)
    }

    /// Notification banners stay silent when the custom sound cue handled audio or when the
    /// user explicitly disabled that cue, avoiding fallback to the generic macOS system ding.
    func notificationSound(for cue: SoundCueKind?, chimed: Bool) -> UNNotificationSound? {
        if chimed { return nil }
        _ = cue
        return nil
    }

    func threadNeedsAttention(_ id: UUID) {
        guard !CaptureRun.isEnabled, let thread = thread(id), !thread.isArchived else { return }
        let chimed = playSoundCue(.approval)
        // Already in view with the app frontmost: the approval or question is on
        // screen, so no banner and no dock bounce. Seen too, so no unread mark is
        // left behind to stick on the dock.
        if NSApp.isActive && isOnScreen(thread) {
            markRead(id)
            return
        }
        notify(threadID: id, event: .waitingForInput, sound: notificationSound(for: .approval, chimed: chimed))
        NSApp.requestUserAttention(.informationalRequest)
    }

    /// A turn ended. `continues` means a queued message picks up right away, so the agent is
    /// still at work and neither the chime nor a notification claims otherwise.
    func turnFinished(_ id: UUID, status: TurnStatus, continues: Bool) {
        // The thread itself selected, or its panel helper or Hydra head on screen with
        // the selected parent, while the app is frontmost: in view.
        let currentThread = thread(id)
        let onScreen = currentThread.map(isOnScreen) ?? false
        let isVisible = NSApp.isActive && onScreen
        let isHead = currentThread?.isHydraHead == true
        let isArchived = currentThread?.isArchived == true
        updateThread(id) {
            $0.lastStatus = status
            $0.updatedAt = .now
            // Out of view the thread goes unread, for the dock; in view it is read,
            // which also clears an unread mark from an earlier finish while away so
            // the badge cannot stick around after the chat is back on screen. Heads
            // report to their lead and never mark themselves.
            if !isHead { $0.hasUnread = !isVisible }
        }
        updateDockBadge()
        // A helper panel closed mid-turn kept its session alive to finish stopping cleanly;
        // it has now.
        if sessionsToRelease.remove(id) != nil { existingRuntime(for: id)?.stopSession() }
        // A turn stopped by a spent usage limit waits for the reset and goes on by itself:
        // no chime and no "stopped with an error", the wait says what is happening.
        if autoContinue.turnFinished(id, status: status, continues: continues) { return }
        // A head reports to its lead, which is the chat that chimes and notifies when
        // the whole job is done. A head with another turn coming (its report, after its
        // budget ran out) reports at the end of that one.
        if isHead, let head = currentThread {
            if !continues { hydraHeadTurnFinished(head, status: status) }
            return
        }
        guard !continues, !isArchived else { return }
        // Map the finished turn to a distinct semantic cue:
        // interrupted stays quiet; limit failures warn with usageLimit; errors play error;
        // completed turns with an awaiting proposed plan play approval instead of done.
        let cue: SoundCueKind?
        let notificationEvent: ThreadNotification?
        switch status {
        case .interrupted, .running:
            cue = nil
            notificationEvent = nil
        case .failed:
            if existingRuntime(for: id)?.lastTurnHitLimit == true {
                cue = .usageLimit
                notificationEvent = .usageLimitReached
            } else {
                cue = .error
                notificationEvent = .failed
            }
        case .completed:
            let awaitsPlan = existingRuntime(for: id)?.hasPendingProposedPlanInLastTurn == true
            cue = awaitsPlan ? .approval : .completed
            notificationEvent = awaitsPlan ? .waitingForInput : .completed
        }
        let chimed = cue.map { playSoundCue($0) } ?? false
        guard !isVisible, settings.notifyWhenFinished, thread(id) != nil,
              let notificationEvent else { return }
        notify(threadID: id, event: notificationEvent, sound: notificationSound(for: cue, chimed: chimed))
    }

    func markRead(_ id: UUID) {
        guard thread(id)?.hasUnread == true else { return }
        updateThread(id) { $0.hasUnread = false }
        updateDockBadge()
    }

    /// Several threads read at once cost one write to the library, so the cells and
    /// the sidebar see one change, not one per thread.
    func markRead(_ ids: [UUID]) {
        let wanted = Set(ids)
        var copy = threads
        var changed = false
        for index in copy.indices where wanted.contains(copy[index].id) && copy[index].hasUnread {
            copy[index].hasUnread = false
            changed = true
        }
        guard changed else { return }
        threads = copy
        scheduleSave()
        updateDockBadge()
    }

    func requestNotificationPermission() {
        guard !didRequestNotifications, !CaptureRun.isEnabled else { return }
        didRequestNotifications = true
        Task {
            _ = try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge])
        }
    }

    enum ThreadNotification {
        case completed
        case failed
        case interrupted
        case waitingForInput
        case hydraUpdate
        case usageLimitReached

        init?(finishedTurn status: TurnStatus) {
            switch status {
            case .completed: self = .completed
            case .failed: self = .failed
            case .interrupted: self = .interrupted
            case .running: return nil
            }
        }

        func request(threadID: UUID, sound: UNNotificationSound?) -> UNNotificationRequest {
            let content = UNMutableNotificationContent()
            content.title = "Ensembyte"
            content.body = switch self {
            case .completed: "Finished."
            case .failed: "Stopped with an error."
            case .interrupted: "Stopped."
            case .waitingForInput: "Waiting for your decision."
            case .hydraUpdate: "Hydra has an update."
            case .usageLimitReached: "Usage limit reached. Open Ensembyte for details."
            }
            content.sound = sound
            content.userInfo = ["threadID": threadID.uuidString]
            return UNNotificationRequest(identifier: threadID.uuidString, content: content, trigger: nil)
        }
    }

    func notify(threadID: UUID, event: ThreadNotification, sound: UNNotificationSound? = .default) {
        guard !CaptureRun.isEnabled else { return }
        if NSApp.isActive, let thread = thread(threadID), isOnScreen(thread) { return }
        requestNotificationPermission()
        let request = event.request(threadID: threadID, sound: sound)
        Task { try? await UNUserNotificationCenter.current().add(request) }
    }

    func updateDockBadge() {
        let unread = threads.count { $0.hasUnread && !$0.isArchived && !$0.isInPanel }
        NSApp.dockTile.badgeLabel = unread > 0 ? String(unread) : nil
    }

    // MARK: - Text generation

    func textEngine(preferring provider: ProviderKind?) -> TextGeneration.Engine? {
        func claude() -> TextGeneration.Engine? {
            guard providers.status(.claude).auth != .signedOut, let executable = providers.executable(for: .claude) else { return nil }
            return .claude(executable: executable, environment: providers.environment(for: .claude))
        }
        func codex() -> TextGeneration.Engine? {
            guard providers.status(.codex).auth != .signedOut,
                  let executable = providers.executable(for: .codex),
                  let model = providers.defaultModel(for: .codex)?.id else { return nil }
            return .codex(executable: executable, environment: providers.environment(for: .codex), model: model)
        }
        switch settings.textGeneration {
        case .off: return nil
        case .claude: return claude()
        case .codex: return codex()
        case .automatic: return provider == .codex ? (codex() ?? claude()) : (claude() ?? codex())
        }
    }

    // MARK: - Persistence

    /// The library holds every thread and every head's report, runs to megabytes, and
    /// nearly every thread update lands here. A save waits 400 ms, never goes out within
    /// four seconds of the last one, and takes along every change made while it waits: a
    /// busy team rewrote the file on every status change, over two gigabytes in an hour
    /// and a quarter (September 22). Restarting the wait on each change also meant a steady
    /// stream of changes never saved at all.
    func scheduleSave() {
        guard persistenceEnabled, isLibraryLoaded, !isCommittingWorkspaceArchive, saveTask == nil else { return }
        let sinceLast = lastLibrarySave.map { ContinuousClock.now - $0 } ?? .seconds(60)
        let wait = max(.milliseconds(400), .seconds(4) - sinceLast)
        saveTask = Task { [weak self] in
            try? await Task.sleep(for: wait)
            guard !Task.isCancelled, let self else { return }
            self.saveTask = nil
            self.saveLibrary()
        }
    }

    private func buildLibrarySnapshot() -> Library {
        var library = Library()
        library.projects = projects
        library.sidebarGroups = sidebarGroups
        library.threads = threads
        return library
    }

    private func saveLibrary() {
        guard isLibraryLoaded, persistenceEnabled else { return }
        lastLibrarySave = .now
        let library = buildLibrarySnapshot()
        let url = Storage.libraryURL
        DiskWriter.shared.encodeAndWrite(library, to: url)
    }

    /// Flush recovery metadata before an opt-in provider archive. A capture or a disk
    /// write failure cannot authorize a provider-side change.
    func saveProviderHistoryIntent() async throws {
        guard isLibraryLoaded, persistenceEnabled, !isCommittingWorkspaceArchive, !CaptureRun.isEnabled else {
            throw ProviderError.failed("Provider history changes require a persistent library.")
        }
        let library = buildLibrarySnapshot()
        try await DiskWriter.shared.writeOrThrow(library, to: Storage.libraryURL)
        lastLibrarySave = .now
    }

    /// Writes everything synchronously, for use while the app terminates.
    func saveBeforeQuit() {
        guard isLibraryLoaded, persistenceEnabled else { return }
        persistenceEnabled = false
        saveTask?.cancel()
        saveTask = nil
        let library = buildLibrarySnapshot()
        if !isCommittingWorkspaceArchive { DiskWriter.shared.writeSynchronously(library, to: Storage.libraryURL) }
        for runtime in runtimes.values {
            runtime.cancelPersistence()
            runtime.stopSession()
            // A thread only read since its last save is already on disk as it is.
            guard let snapshot = runtime.unsavedSnapshot() else { continue }
            DiskWriter.shared.writeThreadSynchronously(snapshot)
        }
        StdioProcess.terminateRunningImmediately()
        DiskWriter.shared.waitForQueuedWrites()
        terminals.terminateAll()
    }
}

/// Reads project scripts from `ensembyte-code.json` at the project root.
enum ProjectFile {
    static func scripts(at url: URL) -> [ProjectScript] {
        guard let data = try? Data(contentsOf: url.appendingPathComponent("ensembyte-code.json")),
              let json = JSONValue.parse(data) else { return [] }
        return (json["scripts"]?.array ?? []).compactMap { script in
            guard let name = script["name"]?.string, let command = script["command"]?.string else { return nil }
            return ProjectScript(
                name: name,
                command: command,
                symbol: symbol(for: script["icon"]?.string),
                runOnWorktreeCreate: script["runOnWorktreeCreate"]?.bool ?? false
            )
        }
    }

    static func symbol(for icon: String?) -> String {
        switch icon {
        case "test": "checkmark.seal"
        case "lint": "wand.and.stars"
        case "configure": "gearshape"
        case "build": "hammer"
        case "debug": "ant"
        default: "play"
        }
    }
}
