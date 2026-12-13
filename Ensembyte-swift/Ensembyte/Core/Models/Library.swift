/**
 * [INPUT]: Uses Foundation and the provider, interaction, and Hydra value models.
 * [OUTPUT]: Defines projects, user-defined sidebar groups, the library snapshot, continuation source lineage (`handoffSourceThreadID`), fork lineage (`forkedFromThreadID`, `foldsForks`), group membership (`groupID`), per-thread effort guidance, and the ownership and approval evidence saved with turns.
 * [POS]: Supplies persisted library data to Storage and project state to App.
 * [PROTOCOL]: Update this header on change, then check AGENTS.md
 */
import Foundation

/// The mark a project wears in the activity list's icon style: an emoji, or the name of an
/// SF Symbol. Stored as one string, `emoji:\U0001F528` or `symbol:hammer`, so the library needs no
/// shape of its own and a library written before the field reads straight through.
enum ProjectIcon: Hashable, Sendable, Codable {
    case emoji(String)
    case symbol(String)

    /// The emoji, when the mark is one.
    var emoji: String? {
        if case .emoji(let value) = self { return value }
        return nil
    }

    /// The symbol's name, when the mark is one.
    var symbolName: String? {
        if case .symbol(let name) = self { return name }
        return nil
    }

    /// The stored form: the kind, a colon, the value.
    var storage: String {
        switch self {
        case .emoji(let value): "emoji:\(value)"
        case .symbol(let name): "symbol:\(name)"
        }
    }

    /// Reads the stored form. A value with no kind in front of it is a symbol's name, so a
    /// library written by hand still reads.
    init?(storage: String) {
        guard !storage.isEmpty else { return nil }
        if storage.hasPrefix("emoji:") {
            self = .emoji(String(storage.dropFirst("emoji:".count)))
        } else if storage.hasPrefix("symbol:") {
            self = .symbol(String(storage.dropFirst("symbol:".count)))
        } else {
            self = .symbol(storage)
        }
    }

    init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        guard let icon = ProjectIcon(storage: raw) else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "An empty project icon"))
        }
        self = icon
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(storage)
    }
}

struct Project: Codable, Identifiable, Hashable, Sendable {
    var id: UUID
    var name: String
    var path: String
    var addedAt: Date
    var isExpanded: Bool
    var scripts: [ProjectScript]
    /// The pair that each new chat in this project starts on. Nil means no rule: the chat
    /// starts on the pair the app remembers (see `AppModel.newThread`). The pair must be
    /// in Settings and its provider must be on, or the rule does not apply.
    var hydraPairID: UUID?
    /// The project's mark in the activity list's icon style: its emoji or SF Symbol. Nil
    /// draws the folder mark, so a project reads at a glance before one has been picked.
    var icon: ProjectIcon?

    init(name: String, path: String) {
        id = UUID()
        self.name = name
        self.path = path
        addedAt = .now
        isExpanded = true
        scripts = []
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        path = try container.decode(String.self, forKey: .path)
        name = container.value(.name, default: URL(fileURLWithPath: path).lastPathComponent)
        addedAt = container.value(.addedAt, default: .now)
        isExpanded = container.value(.isExpanded, default: true)
        scripts = container.value(.scripts, default: [])
        hydraPairID = container.value(.hydraPairID, default: nil)
        icon = container.value(.icon, default: nil)
    }

    var url: URL { URL(fileURLWithPath: path) }
}

/// User-defined collapsible sidebar group that organizes threads independently of project folders.
struct SidebarGroup: Codable, Identifiable, Hashable, Sendable {
    var id: UUID
    var name: String
    var order: Int
    var collapsed: Bool

    init(id: UUID = UUID(), name: String, order: Int = 0, collapsed: Bool = false) {
        self.id = id
        self.name = name
        self.order = order
        self.collapsed = collapsed
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        name = container.value(.name, default: "Untitled group")
        order = container.value(.order, default: 0)
        collapsed = container.value(.collapsed, default: false)
    }
}

struct ProjectScript: Codable, Identifiable, Hashable, Sendable {
    var id: UUID
    var name: String
    var command: String
    var symbol: String
    var runOnWorktreeCreate: Bool

    init(name: String, command: String, symbol: String = "play", runOnWorktreeCreate: Bool = false) {
        id = UUID()
        self.name = name
        self.command = command
        self.symbol = symbol
        self.runOnWorktreeCreate = runOnWorktreeCreate
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = container.value(.id, default: UUID())
        name = try container.decode(String.self, forKey: .name)
        command = try container.decode(String.self, forKey: .command)
        symbol = container.value(.symbol, default: "play")
        runOnWorktreeCreate = container.value(.runOnWorktreeCreate, default: false)
    }
}

struct SavedProviderApproval: Codable, Hashable, Sendable, Identifiable {
    let id: String
    let title: String

    init(id: String, title: String) {
        self.id = id
        self.title = title
    }

    init(id: String, kind: ApprovalRequest.Kind) {
        self.init(id: id, title: Self.title(for: kind))
    }

    var safeForTurn: Self {
        Self(id: id, title: Self.genericTitles.contains(title) ? title : "Provider approval")
    }

    private static let genericTitles = Set(
        [ApprovalRequest.Kind.command, .fileChange, .tool, .permissions, .plan].map { title(for: $0) }
    )

    private static func title(for kind: ApprovalRequest.Kind) -> String {
        switch kind {
        case .command: "Command approval"
        case .fileChange: "File change approval"
        case .tool: "Tool approval"
        case .permissions: "Permissions approval"
        case .plan: "Plan approval"
        }
    }
}

struct ProviderInterruption: Codable, Hashable, Sendable {
    struct Session: Codable, Hashable, Sendable {
        let provider: ProviderKind
        let projectID: UUID
        let directory: String
        let accountID: UUID?
        let principal: ProviderAccountPrincipal?
        let sessionID: String

        init?(thread: ChatThread, directory: String, sessionID: String? = nil) {
            guard let sessionID = sessionID ?? thread.providerSessionID, !sessionID.isEmpty else { return nil }
            provider = thread.provider
            projectID = thread.projectID
            self.directory = directory
            accountID = thread.providerAccountID
            principal = thread.providerAccountPrincipal
            self.sessionID = sessionID
        }

        func matches(_ thread: ChatThread, directory: String, allowingMissingBinding: Bool) -> Bool {
            guard allowingMissingBinding else { return self == Session(thread: thread, directory: directory) }
            return provider == thread.provider && projectID == thread.projectID && self.directory == directory
                && (thread.providerSessionID == nil || sessionID == thread.providerSessionID)
                && (thread.providerAccountID == nil || accountID == thread.providerAccountID)
                && (thread.providerAccountPrincipal == nil || principal == thread.providerAccountPrincipal)
        }
    }

    var session: Session?
    var process: StdioProcess.Fingerprint?
    var approvals: [SavedProviderApproval] = []
    var isCrashRecovery: Bool?
}

struct ChatThread: Codable, Identifiable, Hashable, Sendable {
    static let untitled = "New thread"

    var id: UUID
    var projectID: UUID
    var title: String
    var createdAt: Date
    var updatedAt: Date
    /// A move to a provider that cannot honour the thread's permission mode (see
    /// `ProviderKind.supports`) takes the mode down to one it can, and says so to
    /// `PermissionLowering`.
    var provider: ProviderKind {
        didSet {
            runtimeMode = Self.supportedMode(runtimeMode, on: provider)
            if provider != oldValue { effortGuidance = nil }
        }
    }
    var model: String? {
        didSet {
            if oldValue != nil, model != oldValue { effortGuidance = nil }
        }
    }
    var effort: String?
    var effortGuidance: EffortGuidance?
    var fastMode: Bool
    /// Which of the model's faster tiers fast mode runs on, when a pair picked one past
    /// the plain fast tier (Codex's Ultrafast); nil is the model's own fast tier.
    var speedTier: String?
    var runtimeMode: RuntimeMode {
        didSet { runtimeMode = Self.supportedMode(runtimeMode, on: provider) }
    }
    var interactionMode: InteractionMode
    var worktreePath: String?
    var branch: String?
    var providerSessionID: String?
    var providerAccountID: UUID?
    /// The verified login that started this session, when the provider supplied a subject.
    var providerAccountPrincipal: ProviderAccountPrincipal?
    var providerResumeAt: String?
    // Legacy recovery evidence. New interruption records are written with the turn.
    var providerInterruptions: [UUID: ProviderInterruption]?
    var isPinned: Bool
    var isArchived: Bool
    /// Finished, as far as the sidebar is concerned: the thread sits at the bottom of its
    /// list as a small grey row until it is reopened, by hand or by a new turn.
    var isSettled = false
    /// When it settled; the latest settled thread sits first among them.
    var settledAt: Date?
    var hasUnread: Bool
    var hasCustomTitle: Bool
    /// The thread's place once its project has been reordered by dragging; nil keeps newest first.
    var sortOrder: Double?
    /// The thread's place within its group in the activity layout once dragged there.
    var activityOrder: Double?
    /// The day that place was given; a thread active on a later day is newest first again.
    var activityOrderDay: Date?
    var lastStatus: TurnStatus?
    /// The thread this one was spawned from, for a helper (a merge, for now). A helper opens
    /// in its parent's floating panel and, once that closes, sits under its parent in the
    /// sidebar as a smaller row for as long as the parent is there.
    var parentThreadID: UUID?
    /// The exhausted thread this continuation thread was spawned from so Hydra unmerged head
    /// landings remain eligible across manual or automatic account switches without sibling locks.
    var handoffSourceThreadID: UUID? = nil
    /// Source thread or Hydra head this thread was forked from; cleared when that source is deleted.
    var forkedFromThreadID: UUID? = nil
    /// User-defined sidebar group membership; nil means the thread sits ungrouped.
    var groupID: UUID? = nil
    /// Whether forked child threads under this thread render expanded in the sidebar.
    /// Defaults to true so a newly created fork appears immediately; persisted across relaunches.
    var expandsForks = true
    var foldsForks: Bool {
        get { !expandsForks }
        set { expandsForks = !newValue }
    }
    /// Whether the helper is showing in its parent's floating panel. While it is, it is kept
    /// out of the sidebar, the palette, the recent picks and the unread count.
    var isInPanel = false
    /// The chat a voice call runs in: its Codex session never runs Codex's own sub-agents,
    /// whatever the user's config enables, and carries the voice orchestrator's brief.
    var isVoiceSession = false
    /// Whether this thread's helpers are shown one by one under it in the sidebar. Off
    /// until the user opens them: folded, one line under the chat names the team, and a
    /// click on it unfolds them. Saved under its own key, so chats from before the fold
    /// was the default fold too.
    var expandsHelpers = false
    var foldsHelpers: Bool {
        get { !expandsHelpers }
        set { expandsHelpers = !newValue }
    }
    /// Per-chat Hydra switch: off kills heads for this chat only, on restores them
    /// (with the app-wide switch on). New threads start on the saved default
    /// (see `hydraDefaultEnabled()`); flipping a chat's switch saves there too.
    var hydraEnabled = true
    /// Whether `hydraEnabled` above was saved by a build that has the per-chat switch.
    /// Saves from before it carried an ignored false under the same key, so a thread
    /// without this flag decodes as on whatever its stored value says; every save from
    /// here on writes the flag, and its stored value is then the user's own choice.
    var hydraEnabledIsExplicit = true
    /// The user turned Hydra on in a permission mode the provider's heads do not respect
    /// (`ProviderKind.suitsHydra`) and does not mind: it stays on there until switched off.
    var hydraIgnoresPermissions = false
    /// The pair an old thread picked while Hydra had per-chat switches. Kept for
    /// decoding; new threads use the best fit for their provider and model.
    var hydraPairID: UUID?
    /// How many heads this chat has sent out so far: the next one's place in the roster.
    var hydraSpawnCount = 0
    /// Set on a head: the thread is one of its parent's team.
    var hydra: HydraHeadInfo?
    /// Thread mode: when true, heads spawn as child threads in the sidebar
    /// rather than appearing in a floating HydraPanel. Default is false (panel).
    var hydraThreadMode = false
    /// Single-agent mode: when true, no Hydra heads ever go out for the thread, even if
    /// the lead writes a delegation block - the work stays in the thread, like a plain
    /// chat. Default is false.
    var singleAgentMode = false

    /// Spawned from another thread, whichever side of the panel it is on.
    var isHelper: Bool { parentThreadID != nil }

    /// A Hydra head, whichever side of the panel it is on.
    var isHydraHead: Bool { hydra != nil }

    /// Eligible for a standalone sidebar or palette entry. Hydra heads never stand alone,
    /// even after leaving their panel or when their lead is missing or archived.
    /// Sidebar layouts separately nest ordinary helpers under their visible parents.
    var isStandaloneListCandidate: Bool { !isArchived && !isInPanel && !isHydraHead }

    /// Defaults key holding the per-chat Hydra default; `AppSettings` reads it from here.
    static let hydraDefaultKey = "hydraDefaultEnabled"

    /// The per-chat Hydra default new threads start with: the last per-chat switch
    /// flip, or on until the user first switches a chat off.
    static func hydraDefaultEnabled() -> Bool {
        let defaults = CaptureRun.defaults ?? .standard
        return defaults.object(forKey: hydraDefaultKey) as? Bool ?? true
    }

    /// The mode a thread on `provider` keeps: the one asked for, or the one below it when the
    /// provider cannot honour it, which `PermissionLowering` is told about.
    private static func supportedMode(_ mode: RuntimeMode, on provider: ProviderKind) -> RuntimeMode {
        let supported = provider.supported(mode)
        if supported != mode { PermissionLowering.note(provider: provider, from: mode, to: supported) }
        return supported
    }

    init(projectID: UUID, provider: ProviderKind, model: String?, effort: String?, runtimeMode: RuntimeMode, fastMode: Bool = false) {
        id = UUID()
        self.projectID = projectID
        title = Self.untitled
        createdAt = .now
        updatedAt = .now
        self.provider = provider
        self.model = model
        self.effort = effort
        self.fastMode = fastMode
        self.runtimeMode = Self.supportedMode(runtimeMode, on: provider)
        interactionMode = .build
        isPinned = false
        isArchived = false
        hasUnread = false
        hasCustomTitle = false
        hydraEnabled = Self.hydraDefaultEnabled()
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        projectID = try container.decode(UUID.self, forKey: .projectID)
        title = container.value(.title, default: Self.untitled)
        createdAt = container.value(.createdAt, default: .now)
        updatedAt = container.value(.updatedAt, default: createdAt)
        provider = container.value(.provider, default: .codex)
        model = container.value(.model, default: nil)
        effort = container.value(.effort, default: nil)
        effortGuidance = container.value(.effortGuidance, default: nil)
        fastMode = container.value(.fastMode, default: false)
        speedTier = container.value(.speedTier, default: nil)
        // `value` swallows a type mismatch as well as a missing key, so a mode that
        // cannot be read falls back to the one that asks before it acts: a thread must
        // never quietly come back from disk with full access to the machine.
        runtimeMode = Self.supportedMode(container.value(.runtimeMode, default: .supervised), on: provider)
        interactionMode = container.value(.interactionMode, default: .build)
        worktreePath = container.value(.worktreePath, default: nil)
        branch = container.value(.branch, default: nil)
        providerSessionID = container.value(.providerSessionID, default: nil)
        providerAccountID = try container.decodeIfPresent(UUID.self, forKey: .providerAccountID)
        providerAccountPrincipal = container.value(.providerAccountPrincipal, default: nil)
        providerResumeAt = container.value(.providerResumeAt, default: nil)
        providerInterruptions = container.value(.providerInterruptions, default: nil)
        isPinned = container.value(.isPinned, default: false)
        isArchived = container.value(.isArchived, default: false)
        isSettled = container.value(.isSettled, default: false)
        settledAt = container.value(.settledAt, default: nil)
        hasUnread = container.value(.hasUnread, default: false)
        hasCustomTitle = container.value(.hasCustomTitle, default: false)
        sortOrder = container.value(.sortOrder, default: nil)
        activityOrder = container.value(.activityOrder, default: nil)
        activityOrderDay = container.value(.activityOrderDay, default: nil)
        lastStatus = container.value(.lastStatus, default: nil)
        parentThreadID = container.value(.parentThreadID, default: nil)
        handoffSourceThreadID = container.value(.handoffSourceThreadID, default: nil)
        forkedFromThreadID = container.value(.forkedFromThreadID, default: nil)
        groupID = container.value(.groupID, default: nil)
        expandsForks = container.value(.expandsForks, default: true)
        isInPanel = container.value(.isInPanel, default: false)
        isVoiceSession = container.value(.isVoiceSession, default: false)
        expandsHelpers = container.value(.expandsHelpers, default: false)
        // Threads saved while Hydra was app-wide only carry an ignored false and no
        // explicit flag: they come back on. A save that wrote the flag holds a real choice.
        let explicit = container.value(.hydraEnabledIsExplicit, default: false)
        hydraEnabled = explicit ? container.value(.hydraEnabled, default: true) : true
        hydraEnabledIsExplicit = true
        hydraIgnoresPermissions = container.value(.hydraIgnoresPermissions, default: false)
        hydraPairID = container.value(.hydraPairID, default: nil)
        hydraSpawnCount = container.value(.hydraSpawnCount, default: 0)
        hydra = container.value(.hydra, default: nil)
        hydraThreadMode = container.value(.hydraThreadMode, default: false)
        singleAgentMode = container.value(.singleAgentMode, default: false)
    }
}

struct Library: Codable, Sendable {
    var projects: [Project] = []
    var sidebarGroups: [SidebarGroup] = []
    var threads: [ChatThread] = []
    private(set) var hasDamagedRecords = false

    private enum CodingKeys: String, CodingKey {
        case projects
        case sidebarGroups
        case threads
    }

    init() {}

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        guard container.contains(.projects) || container.contains(.threads) else {
            throw DecodingError.dataCorrupted(.init(
                codingPath: decoder.codingPath,
                debugDescription: "A library must contain a project or conversation collection."
            ))
        }
        let projectRecords = container.contains(.projects)
            ? try container.decode([Lenient<Project>].self, forKey: .projects)
            : []
        let groupRecords = container.contains(.sidebarGroups)
            ? try container.decode([Lenient<SidebarGroup>].self, forKey: .sidebarGroups)
            : []
        let threadRecords = container.contains(.threads)
            ? try container.decode([Lenient<ChatThread>].self, forKey: .threads)
            : []
        var projectIDs = Set<UUID>()
        var groupIDs = Set<UUID>()
        var threadIDs = Set<UUID>()
        projects = projectRecords.compactMap(\.value).filter { projectIDs.insert($0.id).inserted }
        sidebarGroups = groupRecords.compactMap(\.value).filter { groupIDs.insert($0.id).inserted }
        threads = threadRecords.compactMap(\.value).filter { threadIDs.insert($0.id).inserted }
        hasDamagedRecords = projects.count != projectRecords.count
            || sidebarGroups.count != groupRecords.count
            || threads.count != threadRecords.count
    }
}
