/**
 * [INPUT]: Reads preferences from UserDefaults through the CaptureRun suite when active.
 * [OUTPUT]: Provides observable preferences, separate native and guided effort defaults for each model, recent project chat selections, bounded sidebar provider-group folds, Running section collapse state, sidebar auto-pin mode/window settings, and project-scoped Hydra verification approvals.
 * [POS]: Stores app-wide preferences for settings views and runtime consumers.
 * [PROTOCOL]: Update this header on change, then check AGENTS.md
 */
import SwiftUI

enum TextGenerationChoice: String, CaseIterable, Identifiable {
    case automatic
    case claude
    case codex
    case off

    var id: String { rawValue }

    var title: String {
        switch self {
        case .automatic: "Automatic"
        case .claude: "Claude"
        case .codex: "Codex"
        case .off: "Off"
        }
    }
}

/// What the check on a thread row does once you are done with the thread.
enum ThreadFinishAction: String, CaseIterable, Identifiable {
    /// The thread stays in the sidebar, small and grey at the bottom of its list.
    case settle
    /// The thread leaves the sidebar for the Archive page.
    case archive

    var id: String { rawValue }

    var title: String {
        switch self {
        case .settle: "Settle"
        case .archive: "Archive"
        }
    }

    var detail: String {
        switch self {
        case .settle: "A settled thread drops to the bottom of the sidebar, small and grey, until you reopen it"
        case .archive: "An archived thread leaves the sidebar for the Archive page"
        }
    }
}

/// When active or recently updated chats temporarily float to the pinned region without mutating manual pins.
enum SidebarAutoPinMode: String, CaseIterable, Identifiable {
    case off
    case running
    case runningOrRecent

    var id: String { rawValue }

    var title: String {
        switch self {
        case .off: "Off"
        case .running: "Running"
        case .runningOrRecent: "Running or recent"
        }
    }

    var detail: String {
        switch self {
        case .off: "Only threads you manually pin sit at the top."
        case .running: "Threads that are running or have active heads stay temporarily pinned at the top while they work."
        case .runningOrRecent: "Running threads and chats updated within the recent window stay temporarily pinned without changing manual pins."
        }
    }
}

/// How the thread list is shown: as a column beside the chat, as a floating panel whenever the column is collapsed, or as the floating panel alone.
enum SidebarMode: String, CaseIterable, Identifiable {
    case column
    case floating
    case panelOnly

    var id: String { rawValue }

    var title: String {
        switch self {
        case .column: "Column"
        case .floating: "Floating"
        case .panelOnly: "Panel only"
        }
    }

    var detail: String {
        switch self {
        case .column: "A column beside the chat; the list button in the toolbar shows and hides it"
        case .floating: "With the column collapsed, the thread list floats as a panel over the chat and stays where you leave it"
        case .panelOnly: "No column and no toolbar button; the floating panel is the sidebar"
        }
    }
}

/// How the activity list shows which project a thread belongs to: the project's own mark
/// in front of the thread's name on one line, or the project's name under it.
enum TimelineHapticStyle: String, CaseIterable, Identifiable {
    case soft
    case strong
    case none

    var id: String { rawValue }

    var title: String {
        switch self {
        case .soft: "Soft"
        case .strong: "Strong"
        case .none: "None"
        }
    }
}

enum ActivityThreadStyle: String, CaseIterable, Identifiable {
    /// The project's emoji or SF Symbol before the thread's name: one line per thread.
    case icon
    /// The project's name, with a folder mark, on a line under the thread's title.
    case projectName

    var id: String { rawValue }

    var title: String {
        switch self {
        case .icon: "Icon"
        case .projectName: "Project name"
        }
    }

    var detail: String {
        switch self {
        case .icon: "Each project's emoji or symbol before the thread's name, one line per thread"
        case .projectName: "The project's name, with a folder mark, on a line under the thread's title"
        }
    }
}

/// A model the composer's picker offers.
struct ModelPin: Codable, Hashable, Identifiable, Sendable {
    var provider: ProviderKind
    var modelID: String

    var id: String { "\(provider.rawValue)/\(modelID)" }
}

/// How a model starts in new chats.
struct ModelPreference: Codable, Hashable, Sendable {
    var effort: String?
    var fastMode = false
    var effortGuidance: EffortGuidance?
}

/// Preferences that belong to this Mac, stored in user defaults.
@MainActor
@Observable
final class AppSettings {
    /// The per-chat Hydra default's key, owned by `ChatThread`, which seeds new
    /// threads from it before any settings object is in reach.
    nonisolated static let hydraDefaultEnabledKey = ChatThread.hydraDefaultKey

    private enum Key {
        static let defaultProvider = "defaultProvider"
        static let runtimeMode = "defaultRuntimeMode"
        static let workspaceMode = "defaultWorkspaceMode"
        static let notify = "notifyWhenFinished"
        static let chime = "chimeWhenFinished"
        static let legacyDisabledSoundCues = "disabledSoundCues"
        static let menuBarSessionStatus = "showsMenuBarSessionStatus"
        static let confirmDelete = "confirmBeforeDeleting"
        static let autoContinueAfterLimit = "autoContinueAfterLimit"
        static let autoSwitchAccountOnLimit = "autoSwitchAccountOnLimit"
        static let threadFinishAction = "threadFinishAction"
        static let settleSound = "settleSound"
        static let showReasoning = "showReasoning"
        static let chronologicalTimeline = "chronologicalTimeline"
        static let antiSlopEnabled = "antiSlopEnabled"
        static let timelineHapticStyle = "timelineHapticStyle"
        static let appZoom = "appZoom"
        static let sidebarActivityView = "sidebarActivityView"
        static let codexVoice = "codexVoice"
        static let activityThreadStyle = "activityThreadStyle"
        static let settledCollapsed = "settledSectionCollapsed"
        static let runningSectionCollapsed = "runningSectionCollapsed"
        static let collapsedSidebarGroups = "collapsedSidebarGroups"
        static let appTheme = "appTheme"
        static let backdropOpacity = "backdropOpacity"
        static let appearance = "appearance"
        static let performanceMode = "performanceMode"
        static let performanceModeKey = performanceMode
        static let binaryPaths = "providerBinaryPaths"
        static let disabledProviders = "disabledProviders"
        static let unmonitoredProviders = "unmonitoredProviderUpdates"
        static let models = "lastModels"
        static let efforts = "lastEfforts"
        static let lastHydraPair = "lastHydraPairID"
        static let textGeneration = "textGeneration"
        static let commitInstructions = "commitInstructions"
        static let terminalHeight = "terminalHeight"
        static let modelList = "modelList"
        static let modelPreferences = "modelPreferences"
        static let recentDownloadsPicker = "recentDownloadsPicker"
        static let lastProjectID = "lastProjectID"
        static let projectThreadSelections = "projectThreadSelections"
        static let projectsEnabled = "projectsEnabled"
        static let projectActivationOverrides = "projectActivationOverrides"
        static let deepseekAPIKey = "deepseekAPIKey"
        static let metaAPIKey = "metaAPIKey"
        static let zaiAPIKey = "zaiAPIKey"
        static let commandcodeAPIKey = "commandcodeAPIKey"
        static let hydraEnabled = "hydraEnabled"
        static let panelSize = "floatingPanelSize"
        static let hydraDefaultEnabled = AppSettings.hydraDefaultEnabledKey
        static let hydraQueueHeads = "hydraQueueHeads"
        static let hydraAlwaysHeads = "hydraAlwaysHeads"
        static let hydraIsolateHeads = "hydraIsolateHeads"
        static let hydraAutoMerge = "hydraAutoMerge"
        static let hydraVerificationApprovals = "hydraVerificationApprovals"
        static let hydraReviewHeads = "hydraReviewHeads"
        static let hydraAutoClearFinished = "hydraAutoClearFinished"
        static let hydraAutoHidesIdleHeads = "hydraAutoHidesIdleHeads"
        static let sidebarAutoPinMode = "sidebarAutoPinMode"
        static let sidebarAutoPinWindowMinutes = "sidebarAutoPinWindowMinutes"
        static let hydraArchivesCodexHeads = "hydraArchivesCodexHeads"
        static let hydraShowsHeadDetails = "hydraShowsHeadDetails"
        static let hydraAutoPopsHeads = "hydraAutoPopsHeads"
        static let hydraTempersHeadEffort = "hydraTempersHeadEffort"
        static let hydraMaxHeads = "hydraMaxHeads"
        static let hydraGraphCPUUnits = "hydraGraphCPUUnits"
        static let hydraGraphMemoryUnits = "hydraGraphMemoryUnits"
        static let hydraGraphProviderSlots = "hydraGraphProviderSlots"
        static let showsUsagePanel = "showsUsagePanel"
        static let sidebarFloats = "sidebarFloats"
        static let sidebarOnlyFloats = "sidebarOnlyFloats"
        static let sidebarPanelOrigin = "sidebarPanelOrigin"
        static let sidebarPanelSize = "sidebarPanelSize"
        static let usagePanelDock = "usagePanelDock"
        static let usagePanelHeight = "usagePanelHeight"
        static let browserSectionWidth = "browserSectionWidth"
        static let ideSectionWidth = "ideSectionWidth"
        static let hydraPairs = "hydraPairs"
        static let hasSeenTour = "hasSeenTour"
        static let hasSeenHydraIntro = "hasSeenHydraIntro"
    }

    static let modelListLimit = 15
    /// Folded provider groups remembered for the sidebar. Past this, folding one
    /// more drops another folded group rather than growing the list without bound.
    static let collapsedSidebarGroupLimit = 512
    /// A stored fold list larger than this is dropped. The list is a few dozen
    /// bytes a group, so anything bigger is not a sidebar the app wrote.
    static let collapsedSidebarGroupBytes = 64 * 1024

    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private var hydraPublicationGates: [ObjectIdentifier: HydraPublicationLaunchGate] = [:]
    private var hydraVerificationApprovals: [String: HydraCandidateVerification.Policy] = [:]

    /// The provider last chosen in a composer's model picker (or by a Hydra pair): what a
    /// new thread starts on when there is no thread to follow. Not a setting of its own
    /// any more; Settings says as much under New threads.
    var defaultProvider: ProviderKind {
        didSet { defaults.set(defaultProvider.rawValue, forKey: Key.defaultProvider) }
    }

    var defaultRuntimeMode: RuntimeMode {
        didSet { defaults.set(defaultRuntimeMode.rawValue, forKey: Key.runtimeMode) }
    }

    var defaultWorkspaceMode: WorkspaceMode {
        didSet { defaults.set(defaultWorkspaceMode.rawValue, forKey: Key.workspaceMode) }
    }

    var notifyWhenFinished: Bool {
        didSet { defaults.set(notifyWhenFinished, forKey: Key.notify) }
    }

    /// Master switch for distinct event sound effects, whether or not the thread is in view.
    var chimeWhenFinished: Bool {
        didSet { defaults.set(chimeWhenFinished, forKey: Key.chime) }
    }

    func isSoundEnabled(for cue: SoundCueKind) -> Bool {
        switch cue {
        case .settle:
            return settleSound
        case .completed, .error, .approval, .usageLimit, .accountSwitched, .hydraUpdate:
            return chimeWhenFinished
        }
    }

    var showsMenuBarSessionStatus: Bool {
        didSet { defaults.set(showsMenuBarSessionStatus, forKey: Key.menuBarSessionStatus) }
    }

    var confirmBeforeDeleting: Bool {
        didSet { defaults.set(confirmBeforeDeleting, forKey: Key.confirmDelete) }
    }

    /// A turn that stops on the provider's usage limit is picked back up by itself: the chat
    /// waits for the limit to reset, then tells the agent to continue where it left off.
    var autoContinueAfterLimit: Bool {
        didSet { defaults.set(autoContinueAfterLimit, forKey: Key.autoContinueAfterLimit) }
    }

    /// Continues the limited thread on another signed-in account of the same provider with available quota.
    var autoSwitchAccountOnLimit: Bool {
        didSet { defaults.set(autoSwitchAccountOnLimit, forKey: Key.autoSwitchAccountOnLimit) }
    }

    /// What the check on a thread row, ⇧⌘⌫ and the palette's finish action do.
    var threadFinishAction: ThreadFinishAction {
        didSet { defaults.set(threadFinishAction.rawValue, forKey: Key.threadFinishAction) }
    }

    /// A soft note plays as a thread settles.
    var settleSound: Bool {
        didSet { defaults.set(settleSound, forKey: Key.settleSound) }
    }

    var showReasoning: Bool {
        didSet { defaults.set(showReasoning, forKey: Key.showReasoning) }
    }

    /// The running turn's rows in arrival order — replies and tool runs interleaved as
    /// they happened — instead of every step before the last tool call drawn into the
    /// working line.
    var chronologicalTimeline: Bool {
        didSet { defaults.set(chronologicalTimeline, forKey: Key.chronologicalTimeline) }
    }

    var antiSlopEnabled: Bool {
        didSet { defaults.set(antiSlopEnabled, forKey: Key.antiSlopEnabled) }
    }

    /// The style of haptic feedback played when hovering over timeline ticks and progress bars.
    var timelineHapticStyle: TimelineHapticStyle {
        didSet { defaults.set(timelineHapticStyle.rawValue, forKey: Key.timelineHapticStyle) }
    }

    /// The app-wide zoom in percent: the whole window scales, the way a browser's zoom
    /// does, rather than the conversation's type alone.
    var appZoom: Int {
        didSet { defaults.set(appZoom, forKey: Key.appZoom) }
    }

    /// The floating panels' size once one has been resized by hand; nil leaves them to
    /// size themselves to the pane. Every chat's panels share it, and the layout fits it
    /// to the room there is, so a panel never outgrows the pane it is in.
    var panelSize: CGSize? {
        didSet {
            if let panelSize {
                defaults.set([panelSize.width, panelSize.height], forKey: Key.panelSize)
            } else {
                defaults.removeObject(forKey: Key.panelSize)
            }
        }
    }

    /// The Codex voice style for the next voice session; nil is Codex's own default.
    var codexVoice: String? {
        didSet { defaults.set(codexVoice, forKey: Key.codexVoice) }
    }

    /// The sidebar lists every thread by when it was last active, instead of by project.
    var sidebarActivityView: Bool {
        didSet { defaults.set(sidebarActivityView, forKey: Key.sidebarActivityView) }
    }

    /// How the activity list marks each thread's project: the project's own icon before
    /// the title on one line, or the project's name under it. The icon style is the default.
    var activityThreadStyle: ActivityThreadStyle {
        didSet { defaults.set(activityThreadStyle.rawValue, forKey: Key.activityThreadStyle) }
    }

    /// The sidebar's Settled section is folded away. Expanded by default.
    var settledCollapsed: Bool {
        didSet { defaults.set(settledCollapsed, forKey: Key.settledCollapsed) }
    }

    /// The sidebar's Running section is folded away. Expanded by default.
    var runningSectionCollapsed: Bool {
        didSet { defaults.set(runningSectionCollapsed, forKey: Key.runningSectionCollapsed) }
    }

    /// Hydra head groups folded away in the sidebar, one entry per parent thread and
    /// provider (`"<parent uuid>|<provider>"`). A group with no entry is open. The
    /// keys that are stored stay folded across relaunch. The list is bounded, and a
    /// stored entry that is not that shape is dropped.
    var collapsedSidebarGroups: Set<String> {
        didSet { store(collapsedSidebarGroups.sorted(), forKey: Key.collapsedSidebarGroups) }
    }

    /// The stored key for one parent thread's heads on one provider.
    static func sidebarGroupKey(parent: UUID, provider: ProviderKind) -> String {
        "\(parent.uuidString)|\(provider.rawValue)"
    }

    func isSidebarGroupCollapsed(parent: UUID, provider: ProviderKind) -> Bool {
        collapsedSidebarGroups.contains(Self.sidebarGroupKey(parent: parent, provider: provider))
    }

    /// Folds that provider's heads away, or opens them. At the cap, folding one more
    /// group lets another folded group go rather than storing an unbounded list.
    func toggleSidebarGroupCollapsed(parent: UUID, provider: ProviderKind) {
        let key = Self.sidebarGroupKey(parent: parent, provider: provider)
        var next = collapsedSidebarGroups
        if next.contains(key) {
            next.remove(key)
        } else {
            next.insert(key)
            if next.count > Self.collapsedSidebarGroupLimit, let extra = next.sorted().first(where: { $0 != key }) {
                next.remove(extra)
            }
        }
        collapsedSidebarGroups = next
    }

    var theme: AppTheme {
        didSet {
            defaults.set(theme.rawValue, forKey: Key.appTheme)
            ThemeManager.current = theme
        }
    }

    /// How solid the window's backdrop is, 0 (clear glass, the desktop shows through) to
    /// 1 (a solid base). With a wallpaper the backdrop is the picture, drawn at this same
    /// value, so the desktop shows through the picture below the solid end.
    var backdropOpacity: Double {
        didSet { defaults.set(backdropOpacity, forKey: Key.backdropOpacity) }
    }
    static let defaultBackdropOpacity = 0.5

    /// Disables window transparency, blurs, glows and background effects for lowest GPU usage.
    var performanceMode: Bool {
        didSet { defaults.set(performanceMode, forKey: Key.performanceMode) }
    }

    var textGeneration: TextGenerationChoice {
        didSet { defaults.set(textGeneration.rawValue, forKey: Key.textGeneration) }
    }

    var commitInstructions: String {
        didSet { defaults.set(commitInstructions, forKey: Key.commitInstructions) }
    }

    var terminalHeight: Double {
        didSet { defaults.set(terminalHeight, forKey: Key.terminalHeight) }
    }

    /// The attach button offers recent downloads first instead of opening Finder straight away.
    var recentDownloadsPicker: Bool {
        didSet { defaults.set(recentDownloadsPicker, forKey: Key.recentDownloadsPicker) }
    }

    /// The folder a new thread opens in when no thread is selected. Updated whenever a thread
    /// is selected or created, so ⌘N stays in the last folder you used.
    var lastProjectID: UUID? {
        didSet {
            if let lastProjectID {
                defaults.set(lastProjectID.uuidString, forKey: Key.lastProjectID)
            } else {
                defaults.removeObject(forKey: Key.lastProjectID)
            }
        }
    }

    private struct ProjectThreadSelection: Codable, Equatable {
        let projectID: UUID
        let threadID: UUID
    }

    private static let projectThreadSelectionLimit = 128
    private static let projectThreadSelectionBytes = 32 * 1_024
    @ObservationIgnored private var projectThreadSelections: [ProjectThreadSelection] = []

    func lastThreadID(in projectID: UUID) -> UUID? {
        projectThreadSelections.first { $0.projectID == projectID }?.threadID
    }

    func rememberProjectThread(_ threadID: UUID, in projectID: UUID) {
        let selection = ProjectThreadSelection(projectID: projectID, threadID: threadID)
        guard projectThreadSelections.first != selection else { return }
        projectThreadSelections.removeAll { $0.projectID == projectID }
        projectThreadSelections.insert(selection, at: 0)
        if projectThreadSelections.count > Self.projectThreadSelectionLimit {
            projectThreadSelections.removeLast()
        }
        store(projectThreadSelections, forKey: Key.projectThreadSelections)
    }

    func forgetProjectThread(in projectID: UUID) {
        guard lastThreadID(in: projectID) != nil else { return }
        projectThreadSelections.removeAll { $0.projectID == projectID }
        store(projectThreadSelections, forKey: Key.projectThreadSelections)
    }

    /// Whether projects are active app-wide. This is the default every project follows:
    /// with it on, all projects are active without any per-project step; a project the
    /// user explicitly switched off (or on) keeps its own choice.
    var projectsEnabled: Bool {
        didSet { defaults.set(projectsEnabled, forKey: Key.projectsEnabled) }
    }

    /// Per-project activation choices, by project id. Absent means the project follows
    /// `projectsEnabled`; present means the user explicitly overrode it.
    private(set) var projectActivationOverrides: [String: Bool] {
        didSet { store(projectActivationOverrides, forKey: Key.projectActivationOverrides) }
    }

    /// Whether a project is active: its own explicit choice, else the global switch.
    func isProjectActive(_ id: UUID) -> Bool {
        projectActivationOverrides[id.uuidString] ?? projectsEnabled
    }

    /// Explicitly switch a project on or off, overriding the global switch.
    func setProjectActive(_ active: Bool, for id: UUID) {
        projectActivationOverrides[id.uuidString] = active
    }

    /// Forget a project's own choice, so it follows the global switch again.
    func clearProjectActivationOverride(for id: UUID) {
        projectActivationOverrides[id.uuidString] = nil
    }

    /// Whether a project has its own explicit choice instead of following the switch.
    func hasProjectActivationOverride(for id: UUID) -> Bool {
        projectActivationOverrides[id.uuidString] != nil
    }

    /// DeepSeek talks to its cloud API directly, so it needs an API key instead of a CLI login.
    /// Stored in the Keychain when available, with a UserDefaults fallback for migration.
    /// Read once, on the first ask, and cached: a Keychain query on every render made
    /// Settings lag, and two of them before the window exists made launch wait on securityd.
    var deepseekAPIKeyInput: String {
        didSet {
            storeAPIKeyChange(deepseekAPIKeyInput, from: oldValue, provider: .deepseek, fallbackKey: Key.deepseekAPIKey)
        }
    }

    /// Meta Model API (Muse Spark) talks to https://api.meta.ai/v1 directly,
    /// so it needs a MODEL_API_KEY instead of a CLI login.
    /// Stored in the Keychain when available, with a UserDefaults fallback for migration.
    var metaAPIKeyInput: String {
        didSet {
            storeAPIKeyChange(metaAPIKeyInput, from: oldValue, provider: .meta, fallbackKey: Key.metaAPIKey)
        }
    }

    /// Z.ai's GLM Coding Plan talks to https://api.z.ai/api/coding/paas/v4 directly,
    /// so it needs a ZAI_API_KEY instead of a CLI login.
    /// Stored in the Keychain when available, with a UserDefaults fallback for migration.
    /// Read once, on the first ask, and cached: a Keychain query on every render made
    /// Settings lag, and two of them before the window exists made launch wait on securityd.
    var zaiAPIKeyInput: String {
        didSet {
            storeAPIKeyChange(zaiAPIKeyInput, from: oldValue, provider: .zai, fallbackKey: Key.zaiAPIKey)
        }
    }

    /// Command Code signs in with `cmd login`; a Studio API key here is the alternative,
    /// handed to the CLI as `COMMAND_CODE_API_KEY`. Stored in the Keychain when available,
    /// with a UserDefaults fallback for a Mac whose Keychain refused it.
    var commandcodeAPIKeyInput: String {
        didSet {
            storeAPIKeyChange(commandcodeAPIKeyInput, from: oldValue, provider: .commandcode, fallbackKey: Key.commandcodeAPIKey)
        }
    }

    @ObservationIgnored private var didReadKeychain = false
    @ObservationIgnored private var isReadingKeychain = false

    /// One provider's key as read: the Keychain's, or the plaintext copy in the defaults
    /// for a Mac whose Keychain refused it.
    private struct StoredKey: Sendable {
        var value: String
        var inKeychain: Bool

        init(keychain: String, fallback: String) {
            inKeychain = !keychain.isEmpty
            value = inKeychain ? keychain : fallback
        }
    }

    private struct StoredKeys: Sendable {
        var deepseek: StoredKey
        var meta: StoredKey
        var zai: StoredKey
        var commandcode: StoredKey
    }

    private var keyFallbacks: (deepseek: String, meta: String, zai: String, commandcode: String) {
        (
            defaults.string(forKey: Key.deepseekAPIKey) ?? "",
            defaults.string(forKey: Key.metaAPIKey) ?? "",
            defaults.string(forKey: Key.zaiAPIKey) ?? "",
            defaults.string(forKey: Key.commandcodeAPIKey) ?? ""
        )
    }

    /// One Keychain round trip per key.
    private nonisolated static func readKeys(fallbacks: (deepseek: String, meta: String, zai: String, commandcode: String)) -> StoredKeys {
        StoredKeys(
            deepseek: storedKey(for: .deepseek, fallback: fallbacks.deepseek),
            meta: storedKey(for: .meta, fallback: fallbacks.meta),
            zai: storedKey(for: .zai, fallback: fallbacks.zai),
            commandcode: storedKey(for: .commandcode, fallback: fallbacks.commandcode)
        )
    }

    private nonisolated static func storedKey(for provider: ProviderKind, fallback: String) -> StoredKey {
        StoredKey(keychain: APIKeychain.key(for: provider, fallback: ""), fallback: fallback)
    }

    /// The stored keys, from the Keychain the first time anything asks for one. The fill
    /// bypasses the observers above, which write keys back to the Keychain and the
    /// fallback: the fallback must never receive a key it did not already hold.
    private func readKeychainIfNeeded() {
        guard !didReadKeychain else { return }
        fillKeys(Self.readKeys(fallbacks: keyFallbacks))
    }

    /// Reads the keys off the main thread once the window is up, so neither the first
    /// frame nor the first ask waits on securityd. An ask that comes first reads for itself.
    func loadKeychainInBackground() async {
        guard !didReadKeychain else { return }
        let fallbacks = keyFallbacks
        let keys = await Task.detached(priority: .userInitiated) { Self.readKeys(fallbacks: fallbacks) }.value
        fillKeys(keys)
    }

    private func fillKeys(_ keys: StoredKeys) {
        guard !didReadKeychain else { return }
        didReadKeychain = true
        isReadingKeychain = true
        deepseekAPIKeyInput = keys.deepseek.value
        metaAPIKeyInput = keys.meta.value
        zaiAPIKeyInput = keys.zai.value
        commandcodeAPIKeyInput = keys.commandcode.value
        isReadingKeychain = false
        // Earlier builds kept a plaintext copy of every key in the defaults; one the
        // Keychain holds needs none.
        if keys.deepseek.inKeychain { defaults.removeObject(forKey: Key.deepseekAPIKey) }
        if keys.meta.inKeychain { defaults.removeObject(forKey: Key.metaAPIKey) }
        if keys.zai.inKeychain { defaults.removeObject(forKey: Key.zaiAPIKey) }
        if keys.commandcode.inKeychain { defaults.removeObject(forKey: Key.commandcodeAPIKey) }
    }

    /// One provider key changed: hand it to the Keychain. When the Keychain refuses the
    /// write the key stays in the in-memory input (the session still works) but is never
    /// written to the plaintext defaults — a secret on disk in a plist. The removed
    /// fallback meant an older build's plaintext copy is dropped too, so a refused write
    /// leaves no secret on disk.
    private func storeAPIKeyChange(_ value: String, from oldValue: String, provider: ProviderKind, fallbackKey: String) {
        guard !isReadingKeychain, value != oldValue else { return }
        let kept = APIKeychain.setKey(value, for: provider)
        // Either way the plaintext copy is dropped: on success the Keychain owns it, on
        // refusal it must not linger on disk.
        defaults.removeObject(forKey: fallbackKey)
        if !kept {
            keychainUnavailable = true
        }
    }

    /// True when the Keychain refused a key write this session, so the Settings view can
    /// say "Keychain unavailable" instead of the key sitting in the plaintext defaults.
    private(set) var keychainUnavailable = false

    private(set) var binaryPaths: [String: String] {
        didSet { defaults.set(binaryPaths, forKey: Key.binaryPaths) }
    }

    private(set) var disabledProviders: [String] {
        didSet { defaults.set(disabledProviders, forKey: Key.disabledProviders) }
    }

    /// Providers whose CLI is not checked for updates; every other one is.
    private(set) var unmonitoredProviders: [String] {
        didSet { defaults.set(unmonitoredProviders, forKey: Key.unmonitoredProviders) }
    }

    private(set) var lastModels: [String: String] {
        didSet { defaults.set(lastModels, forKey: Key.models) }
    }

    private(set) var lastEfforts: [String: String] {
        didSet { defaults.set(lastEfforts, forKey: Key.efforts) }
    }

    /// The pair a chat was last put in from the model picker, so a new chat with no chat to
    /// carry from (after a relaunch, say) starts in it rather than on the bare last model.
    /// Cleared when a chat leaves its pair or the pair is removed.
    var lastHydraPairID: UUID? {
        didSet { defaults.set(lastHydraPairID?.uuidString, forKey: Key.lastHydraPair) }
    }

    private(set) var modelList: [ModelPin] {
        didSet { store(modelList, forKey: Key.modelList) }
    }

    private(set) var modelPreferences: [String: ModelPreference] {
        didSet { store(modelPreferences, forKey: Key.modelPreferences) }
    }

    /// Hydra is on for the app from the first launch: what the app is for. Switched
    /// off in Settings › Hydra, or per chat from the mark.
    var hydraEnabled: Bool {
        didSet { defaults.set(hydraEnabled, forKey: Key.hydraEnabled) }
    }

    /// The per-chat Hydra choice new threads start with. Every per-chat switch flip saves
    /// here too, so the choice sticks as the default for next threads across relaunch.
    /// True until the user first switches a chat off.
    var hydraDefaultEnabled: Bool {
        didSet { defaults.set(hydraDefaultEnabled, forKey: Key.hydraDefaultEnabled) }
    }

    var hasSeenTour: Bool {
        didSet { defaults.set(hasSeenTour, forKey: Key.hasSeenTour) }
    }

    /// The first chat's Hydra intro was read (see `HydraIntroPopover`).
    var hasSeenHydraIntro: Bool {
        didSet { defaults.set(hasSeenHydraIntro, forKey: Key.hasSeenHydraIntro) }
    }

    /// With Hydra on, a follow-up queued while a turn runs goes to a head at once
    /// instead of waiting for the turn.
    var hydraQueueHeads: Bool {
        didSet { defaults.set(hydraQueueHeads, forKey: Key.hydraQueueHeads) }
    }

    /// With Hydra on, every message the user sends goes to a head, sent or queued, idle
    /// lead or not: the lead only ever hears the heads' reports. When every head is busy,
    /// a message goes the ordinary way.
    var hydraAlwaysHeads: Bool {
        didSet { defaults.set(hydraAlwaysHeads, forKey: Key.hydraAlwaysHeads) }
    }

    /// A head Ensembyte runs gets a copy of the checkout of its own, so no head ever
    /// sees another's half-done work; its changes land in the chat's checkout when it
    /// reports. Off, the heads work in the checkout itself.
    var hydraIsolateHeads: Bool {
        didSet { defaults.set(hydraIsolateHeads, forKey: Key.hydraIsolateHeads) }
    }

    /// The cap on heads at work at once for every chat, set on the Hydra page; nil is
    /// off. A pair's own cap still counts where it is lower.
    var hydraMaxHeads: Int? {
        didSet {
            if let hydraMaxHeads {
                defaults.set(hydraMaxHeads, forKey: Key.hydraMaxHeads)
            } else {
                defaults.removeObject(forKey: Key.hydraMaxHeads)
            }
        }
    }

    static let hydraGraphCPUUnitsRange = 1...32
    static let hydraGraphMemoryUnitsRange = 1...64
    static let hydraGraphProviderSlotsRange = 1...8

    var hydraGraphCPUUnits: Int {
        didSet {
            let clamped = Self.clampGraphCapacity(hydraGraphCPUUnits, to: Self.hydraGraphCPUUnitsRange)
            if hydraGraphCPUUnits != clamped { hydraGraphCPUUnits = clamped }
            defaults.set(clamped, forKey: Key.hydraGraphCPUUnits)
        }
    }

    var hydraGraphMemoryUnits: Int {
        didSet {
            let clamped = Self.clampGraphCapacity(hydraGraphMemoryUnits, to: Self.hydraGraphMemoryUnitsRange)
            if hydraGraphMemoryUnits != clamped { hydraGraphMemoryUnits = clamped }
            defaults.set(clamped, forKey: Key.hydraGraphMemoryUnits)
        }
    }

    var hydraGraphProviderSlots: Int {
        didSet {
            let clamped = Self.clampGraphCapacity(hydraGraphProviderSlots, to: Self.hydraGraphProviderSlotsRange)
            if hydraGraphProviderSlots != clamped { hydraGraphProviderSlots = clamped }
            defaults.set(clamped, forKey: Key.hydraGraphProviderSlots)
        }
    }

    private static func clampGraphCapacity(_ value: Int, to range: ClosedRange<Int>) -> Int {
        min(max(value, range.lowerBound), range.upperBound)
    }

    /// Once the lead has finished and every head is back, the team's work goes out as a
    /// merge request and lands, and the checkout is brought up to date. Off unless asked.
    var hydraAutoMerge: Bool {
        didSet {
            if !hydraAutoMerge { revokeHydraPublicationLaunches() }
            defaults.set(hydraAutoMerge, forKey: Key.hydraAutoMerge)
        }
    }

    func hydraVerificationPolicy(for project: Project) -> HydraCandidateVerification.Policy? {
        guard project.path.hasPrefix("/"),
              let approved = hydraVerificationApprovals[project.id.uuidString],
              approved.projectID == project.id,
              approved.repositoryPath == HydraCandidateVerification.Command.canonicalPath(project.path) else { return nil }
        return approved
    }

    func approveHydraVerification(for project: Project, commands: [HydraCandidateVerification.Command]) throws {
        guard project.path.hasPrefix("/") else { throw CocoaError(.fileReadInvalidFileName) }
        let policy = try HydraCandidateVerification.Policy(
            projectID: project.id, repositoryPath: project.path, commands: commands
        )
        let key = project.id.uuidString
        guard hydraVerificationApprovals[key] != policy else { return }
        var approvals = hydraVerificationApprovals
        approvals[key] = policy
        let data = try JSONEncoder().encode(approvals)
        guard data.count <= Self.hydraVerificationApprovalBytes else { throw CocoaError(.fileWriteOutOfSpace) }
        revokeHydraPublicationLaunches()
        hydraVerificationApprovals = approvals
        defaults.set(data, forKey: Key.hydraVerificationApprovals)
    }

    func revokeHydraVerification(for project: Project) {
        guard hydraVerificationApprovals[project.id.uuidString] != nil else { return }
        revokeHydraPublicationLaunches()
        hydraVerificationApprovals.removeValue(forKey: project.id.uuidString)
        store(hydraVerificationApprovals, forKey: Key.hydraVerificationApprovals)
    }

    private static let hydraVerificationApprovalBytes = 1_048_576

    private static func loadHydraVerificationApprovals(from defaults: UserDefaults) -> [String: HydraCandidateVerification.Policy] {
        guard let data = defaults.data(forKey: Key.hydraVerificationApprovals),
              data.count <= hydraVerificationApprovalBytes,
              let approvals = try? JSONDecoder().decode([String: HydraCandidateVerification.Policy].self, from: data)
        else { return [:] }
        return approvals
    }

    private func revokeHydraPublicationLaunches() {
        for gate in hydraPublicationGates.values { gate.revoke() }
        hydraPublicationGates.removeAll()
    }

    func registerHydraPublication(_ gate: HydraPublicationLaunchGate) -> Bool {
        guard hydraAutoMerge else { return false }
        hydraPublicationGates[ObjectIdentifier(gate)] = gate
        return true
    }

    func unregisterHydraPublication(_ gate: HydraPublicationLaunchGate) {
        hydraPublicationGates.removeValue(forKey: ObjectIdentifier(gate))
    }

    /// The lead gives every head's landed work a quick audit before it finishes, reading
    /// the files the reports name and correcting what is wrong itself. Off unless asked.
    var hydraReviewHeads: Bool {
        didSet { defaults.set(hydraReviewHeads, forKey: Key.hydraReviewHeads) }
    }

    /// A head that finishes leaves the Hydra panel on its own, for the sidebar under its
    /// lead, instead of waiting for "Clear finished heads".
    var hydraAutoClearFinished: Bool {
        didSet { defaults.set(hydraAutoClearFinished, forKey: Key.hydraAutoClearFinished) }
    }

    /// Finished heads leave the sidebar with their card: a chat's heads show there while one
    /// of them runs, and the card goes once every head of that chat has finished. Off by
    /// default, so the heads stay in the sidebar until it is asked for.
    var hydraAutoHidesIdleHeads: Bool {
        didSet { defaults.set(hydraAutoHidesIdleHeads, forKey: Key.hydraAutoHidesIdleHeads) }
    }

    nonisolated static let sidebarAutoPinWindowRange = 1...240
    nonisolated static let defaultSidebarAutoPinWindowMinutes = 15

    nonisolated static func clampSidebarAutoPinWindow(_ minutes: Int?) -> Int {
        guard let minutes else { return defaultSidebarAutoPinWindowMinutes }
        return min(max(minutes, sidebarAutoPinWindowRange.lowerBound), sidebarAutoPinWindowRange.upperBound)
    }

    /// Transient auto-pinning mode for running or recently updated sidebar threads.
    var sidebarAutoPinMode: SidebarAutoPinMode {
        didSet { defaults.set(sidebarAutoPinMode.rawValue, forKey: Key.sidebarAutoPinMode) }
    }

    /// Minutes after a thread's last update that keep it temporarily pinned when `.runningOrRecent` is selected.
    var sidebarAutoPinWindowMinutes: Int {
        didSet {
            let clamped = Self.clampSidebarAutoPinWindow(sidebarAutoPinWindowMinutes)
            if sidebarAutoPinWindowMinutes != clamped { sidebarAutoPinWindowMinutes = clamped }
            defaults.set(clamped, forKey: Key.sidebarAutoPinWindowMinutes)
        }
    }

    /// Provider-side history, independent of Ensembyte's sidebar. Never sweeps old heads.
    var hydraArchivesCodexHeads: Bool {
        didSet { defaults.set(hydraArchivesCodexHeads, forKey: Key.hydraArchivesCodexHeads) }
    }

    /// A head's panel shows its whole conversation instead of the progress bar. Off unless
    /// asked: the bar says how far it is and how long it took, the steps are the sidebar's
    /// to show.
    var hydraShowsHeadDetails: Bool {
        didSet { defaults.set(hydraShowsHeadDetails, forKey: Key.hydraShowsHeadDetails) }
    }

    /// While there is room beside the chat, each head after the first gets a panel of
    /// its own, on the left and the right, until each side is full (see `PanelScene.autoPopped`).
    var hydraAutoPopsHeads: Bool {
        didSet { defaults.set(hydraAutoPopsHeads, forKey: Key.hydraAutoPopsHeads) }
    }

    /// Heads think at a working effort rather than the lead's own: a lead above medium
    /// sends out medium heads on the same model (a scale without a medium works out at
    /// its middle rung), unless the pair names an effort for
    /// them (see `AppModel.hydraHeadsEffort`).
    var hydraTempersHeadEffort: Bool {
        didSet { defaults.set(hydraTempersHeadEffort, forKey: Key.hydraTempersHeadEffort) }
    }

    /// A floating panel with the chat's usage, the plan's limits and credits, beside
    /// every chat for as long as it is on: the General setting, the popover's pop-out
    /// button and the panel's own close button all set it, so it stays across threads
    /// and relaunches.
    var showsUsagePanel: Bool {
        didSet { defaults.set(showsUsagePanel, forKey: Key.showsUsagePanel) }
    }

    /// The sidebar as a floating panel over the chat whenever its column is collapsed, in
    /// place of the popover from the toolbar button; it stays where it was last left.
    var sidebarFloats: Bool {
        didSet { defaults.set(sidebarFloats, forKey: Key.sidebarFloats) }
    }

    /// Only the floating panel: the column and the toolbar button are gone; meaningful
    /// with `sidebarFloats` on.
    var sidebarOnlyFloats: Bool {
        didSet { defaults.set(sidebarOnlyFloats, forKey: Key.sidebarOnlyFloats) }
    }

    /// The two sidebar switches as one choice: the settings page offers Column, Floating and Panel only.
    var sidebarMode: SidebarMode {
        get {
            guard sidebarFloats else { return .column }
            return sidebarOnlyFloats ? .panelOnly : .floating
        }
        set {
            sidebarFloats = newValue != .column
            sidebarOnlyFloats = newValue == .panelOnly
        }
    }

    /// Where the floating sidebar was last left, from the chat area's top-left.
    var sidebarPanelOrigin: CGPoint? {
        didSet {
            if let sidebarPanelOrigin {
                defaults.set([sidebarPanelOrigin.x, sidebarPanelOrigin.y], forKey: Key.sidebarPanelOrigin)
            } else {
                defaults.removeObject(forKey: Key.sidebarPanelOrigin)
            }
        }
    }

    /// The size it was last dragged to.
    var sidebarPanelSize: CGSize? {
        didSet {
            if let sidebarPanelSize {
                defaults.set([sidebarPanelSize.width, sidebarPanelSize.height], forKey: Key.sidebarPanelSize)
            } else {
                defaults.removeObject(forKey: Key.sidebarPanelSize)
            }
        }
    }

    /// The corner the usage panel is docked in, for every chat; it goes where it was
    /// last dragged.
    var usagePanelDock: PanelDockCorner {
        didSet { defaults.set(usagePanelDock.rawValue, forKey: Key.usagePanelDock) }
    }

    /// The height the usage panel was dragged to, for every chat; nil fits the panel to its rows.
    var usagePanelHeight: CGFloat? {
        didSet {
            if let usagePanelHeight {
                defaults.set(Double(usagePanelHeight), forKey: Key.usagePanelHeight)
            } else {
                defaults.removeObject(forKey: Key.usagePanelHeight)
            }
        }
    }

    /// The width of the browser's window section, as its leading edge was last dragged to.
    var browserSectionWidth: CGFloat {
        didSet { defaults.set(Double(browserSectionWidth), forKey: Key.browserSectionWidth) }
    }

    /// The width of the IDE's window section, as its leading edge was last dragged to.
    var ideSectionWidth: CGFloat {
        didSet { defaults.set(Double(ideSectionWidth), forKey: Key.ideSectionWidth) }
    }

    /// The lead-and-heads pairings, in the order they were added.
    private(set) var hydraPairs: [HydraPair] {
        didSet { store(hydraPairs, forKey: Key.hydraPairs) }
    }

    init(defaults: UserDefaults = CaptureRun.defaults ?? .standard) {
        self.defaults = defaults
        defaultProvider = ProviderKind(rawValue: defaults.string(forKey: Key.defaultProvider) ?? "") ?? .codex
        defaultRuntimeMode = RuntimeMode(rawValue: defaults.string(forKey: Key.runtimeMode) ?? "") ?? .fullAccess
        defaultWorkspaceMode = WorkspaceMode(rawValue: defaults.string(forKey: Key.workspaceMode) ?? "") ?? .local
        notifyWhenFinished = defaults.object(forKey: Key.notify) as? Bool ?? true
        chimeWhenFinished = defaults.object(forKey: Key.chime) as? Bool ?? true
        if defaults.object(forKey: Key.legacyDisabledSoundCues) != nil,
           !defaults.objectIsForced(forKey: Key.legacyDisabledSoundCues) {
            defaults.removeObject(forKey: Key.legacyDisabledSoundCues)
        }
        showsMenuBarSessionStatus = defaults.object(forKey: Key.menuBarSessionStatus) as? Bool ?? false
        confirmBeforeDeleting = defaults.object(forKey: Key.confirmDelete) as? Bool ?? true
        autoContinueAfterLimit = defaults.object(forKey: Key.autoContinueAfterLimit) as? Bool ?? false
        autoSwitchAccountOnLimit = defaults.object(forKey: Key.autoSwitchAccountOnLimit) as? Bool ?? false
        threadFinishAction = ThreadFinishAction(rawValue: defaults.string(forKey: Key.threadFinishAction) ?? "") ?? .settle
        settleSound = defaults.object(forKey: Key.settleSound) as? Bool ?? true
        showReasoning = defaults.object(forKey: Key.showReasoning) as? Bool ?? false
        chronologicalTimeline = defaults.object(forKey: Key.chronologicalTimeline) as? Bool ?? false
        antiSlopEnabled = defaults.object(forKey: Key.antiSlopEnabled) as? Bool ?? true
        timelineHapticStyle = TimelineHapticStyle(rawValue: defaults.string(forKey: Key.timelineHapticStyle) ?? "") ?? .soft
        appZoom = AppZoom.normalized(defaults.object(forKey: Key.appZoom) as? Int ?? 100)
        sidebarActivityView = defaults.bool(forKey: Key.sidebarActivityView)
        codexVoice = defaults.string(forKey: Key.codexVoice)
        activityThreadStyle = ActivityThreadStyle(rawValue: defaults.string(forKey: Key.activityThreadStyle) ?? "") ?? .icon
        settledCollapsed = defaults.object(forKey: Key.settledCollapsed) as? Bool ?? true
        runningSectionCollapsed = defaults.object(forKey: Key.runningSectionCollapsed) as? Bool ?? false
        let loadedHeadGroups = Self.loadCollapsedSidebarGroups(from: defaults)
        collapsedSidebarGroups = loadedHeadGroups.groups
        backdropOpacity = defaults.object(forKey: Key.backdropOpacity) as? Double ?? Self.defaultBackdropOpacity
        performanceMode = defaults.bool(forKey: Key.performanceMode)
        // The old System/Light/Dark choice maps straight onto the same themes.
        let initialTheme = AppTheme(rawValue: defaults.string(forKey: Key.appTheme) ?? "")
            ?? AppTheme(rawValue: defaults.string(forKey: Key.appearance) ?? "")
            ?? .system
        theme = initialTheme
        ThemeManager.current = initialTheme
        textGeneration = TextGenerationChoice(rawValue: defaults.string(forKey: Key.textGeneration) ?? "") ?? .automatic
        commitInstructions = defaults.string(forKey: Key.commitInstructions) ?? ""
        terminalHeight = defaults.object(forKey: Key.terminalHeight) as? Double ?? 260
        recentDownloadsPicker = defaults.object(forKey: Key.recentDownloadsPicker) as? Bool ?? true
        if let stored = defaults.string(forKey: Key.lastProjectID) {
            lastProjectID = UUID(uuidString: stored)
        } else {
            lastProjectID = nil
        }
        if let data = defaults.data(forKey: Key.projectThreadSelections),
           data.count <= Self.projectThreadSelectionBytes,
           let selections = try? JSONDecoder().decode([ProjectThreadSelection].self, from: data) {
            var seenProjects: Set<UUID> = []
            projectThreadSelections = Array(
                selections.filter { seenProjects.insert($0.projectID).inserted }
                    .prefix(Self.projectThreadSelectionLimit)
            )
        }
        projectsEnabled = defaults.object(forKey: Key.projectsEnabled) as? Bool ?? true
        projectActivationOverrides = Self.load([String: Bool].self, forKey: Key.projectActivationOverrides, defaults: defaults) ?? [:]
        // Read from the Keychain later (see `loadKeychainInBackground`), not before the first frame.
        deepseekAPIKeyInput = ""
        metaAPIKeyInput = ""
        zaiAPIKeyInput = ""
        commandcodeAPIKeyInput = ""
        binaryPaths = defaults.dictionary(forKey: Key.binaryPaths) as? [String: String] ?? [:]
        disabledProviders = defaults.stringArray(forKey: Key.disabledProviders) ?? []
        unmonitoredProviders = defaults.stringArray(forKey: Key.unmonitoredProviders) ?? []
        lastModels = defaults.dictionary(forKey: Key.models) as? [String: String] ?? [:]
        lastEfforts = defaults.dictionary(forKey: Key.efforts) as? [String: String] ?? [:]
        lastHydraPairID = defaults.string(forKey: Key.lastHydraPair).flatMap(UUID.init(uuidString:))
        modelList = Self.load([ModelPin].self, forKey: Key.modelList, defaults: defaults) ?? []
        modelPreferences = Self.load([String: ModelPreference].self, forKey: Key.modelPreferences, defaults: defaults) ?? [:]
        hydraEnabled = defaults.object(forKey: Key.hydraEnabled) as? Bool ?? true
        hydraDefaultEnabled = defaults.object(forKey: Key.hydraDefaultEnabled) as? Bool ?? true
        hasSeenTour = defaults.object(forKey: Key.hasSeenTour) as? Bool ?? false
        hasSeenHydraIntro = defaults.object(forKey: Key.hasSeenHydraIntro) as? Bool ?? false
        if let stored = defaults.array(forKey: Key.panelSize) as? [Double], stored.count == 2 {
            panelSize = CGSize(width: stored[0], height: stored[1])
        }
        hydraQueueHeads = defaults.object(forKey: Key.hydraQueueHeads) as? Bool ?? false
        hydraAlwaysHeads = defaults.object(forKey: Key.hydraAlwaysHeads) as? Bool ?? false
        hydraIsolateHeads = defaults.object(forKey: Key.hydraIsolateHeads) as? Bool ?? true
        hydraMaxHeads = HydraPair.clampedCap(defaults.object(forKey: Key.hydraMaxHeads) as? Int)
        hydraGraphCPUUnits = Self.clampGraphCapacity(
            defaults.object(forKey: Key.hydraGraphCPUUnits) as? Int ?? 8,
            to: Self.hydraGraphCPUUnitsRange
        )
        hydraGraphMemoryUnits = Self.clampGraphCapacity(
            defaults.object(forKey: Key.hydraGraphMemoryUnits) as? Int ?? 16,
            to: Self.hydraGraphMemoryUnitsRange
        )
        hydraGraphProviderSlots = Self.clampGraphCapacity(
            defaults.object(forKey: Key.hydraGraphProviderSlots) as? Int ?? 8,
            to: Self.hydraGraphProviderSlotsRange
        )
        hydraAutoMerge = defaults.object(forKey: Key.hydraAutoMerge) as? Bool ?? false
        hydraVerificationApprovals = Self.loadHydraVerificationApprovals(from: defaults)
        hydraReviewHeads = defaults.object(forKey: Key.hydraReviewHeads) as? Bool ?? false
        hydraAutoClearFinished = defaults.object(forKey: Key.hydraAutoClearFinished) as? Bool ?? false
        hydraAutoHidesIdleHeads = defaults.object(forKey: Key.hydraAutoHidesIdleHeads) as? Bool ?? false
        sidebarAutoPinMode = defaults.string(forKey: Key.sidebarAutoPinMode).flatMap(SidebarAutoPinMode.init(rawValue:)) ?? .off
        sidebarAutoPinWindowMinutes = Self.clampSidebarAutoPinWindow(
            defaults.object(forKey: Key.sidebarAutoPinWindowMinutes) as? Int
        )
        hydraArchivesCodexHeads = defaults.object(forKey: Key.hydraArchivesCodexHeads) as? Bool ?? false
        hydraShowsHeadDetails = defaults.object(forKey: Key.hydraShowsHeadDetails) as? Bool ?? false
        hydraAutoPopsHeads = defaults.object(forKey: Key.hydraAutoPopsHeads) as? Bool ?? false
        hydraTempersHeadEffort = defaults.object(forKey: Key.hydraTempersHeadEffort) as? Bool ?? true
        showsUsagePanel = defaults.object(forKey: Key.showsUsagePanel) as? Bool ?? false
        sidebarFloats = defaults.object(forKey: Key.sidebarFloats) as? Bool ?? false
        sidebarOnlyFloats = defaults.object(forKey: Key.sidebarOnlyFloats) as? Bool ?? false
        if let stored = defaults.array(forKey: Key.sidebarPanelOrigin) as? [Double], stored.count == 2 {
            sidebarPanelOrigin = CGPoint(x: stored[0], y: stored[1])
        } else {
            sidebarPanelOrigin = nil
        }
        if let stored = defaults.array(forKey: Key.sidebarPanelSize) as? [Double], stored.count == 2 {
            sidebarPanelSize = CGSize(width: stored[0], height: stored[1])
        } else {
            sidebarPanelSize = nil
        }
        usagePanelDock = defaults.string(forKey: Key.usagePanelDock).flatMap(PanelDockCorner.init(rawValue:)) ?? .bottomLeading
        usagePanelHeight = defaults.object(forKey: Key.usagePanelHeight).flatMap { $0 as? Double }.map { CGFloat($0) }
        browserSectionWidth = defaults.object(forKey: Key.browserSectionWidth).flatMap { $0 as? Double }.map { CGFloat($0) } ?? 440
        ideSectionWidth = defaults.object(forKey: Key.ideSectionWidth).flatMap { $0 as? Double }.map { CGFloat($0) } ?? 440
        hydraPairs = Self.load([Lenient<HydraPair>].self, forKey: Key.hydraPairs, defaults: defaults)?.compactMap(\.value) ?? []
        // The property's own setter does not run from here, so a list that had to be
        // trimmed is written back once the rest of the settings exist.
        if loadedHeadGroups.rewritten {
            store(loadedHeadGroups.groups.sorted(), forKey: Key.collapsedSidebarGroups)
        }
    }

    /// Reads the folded provider groups, keeping only real parent-and-provider keys
    /// and only up to the cap. `rewritten` means the stored blob was larger, shaped
    /// wrong, or held keys that are not a parent and a provider: the caller stores
    /// the kept list in its place.
    private static func loadCollapsedSidebarGroups(from defaults: UserDefaults) -> (groups: Set<String>, rewritten: Bool) {
        guard let data = defaults.data(forKey: Key.collapsedSidebarGroups) else {
            return (groups: Set<String>(), rewritten: false)
        }
        guard data.count <= collapsedSidebarGroupBytes,
              let stored = try? JSONDecoder().decode([String].self, from: data) else {
            return (groups: Set<String>(), rewritten: true)
        }
        var kept: [String] = []
        var seen = Set<String>()
        kept.reserveCapacity(min(stored.count, collapsedSidebarGroupLimit))
        for raw in stored {
            guard kept.count < collapsedSidebarGroupLimit,
                  let key = normalizedSidebarGroupKey(raw),
                  seen.insert(key).inserted else { continue }
            kept.append(key)
        }
        return (groups: Set(kept), rewritten: kept != stored)
    }

    /// `"<parent uuid>|<provider raw>"`, with the uuid in the form the app writes.
    /// Anything else — a missing half, an unknown provider — is not a group.
    private static func normalizedSidebarGroupKey(_ raw: String) -> String? {
        let parts = raw.split(separator: "|", maxSplits: 1, omittingEmptySubsequences: false)
        guard parts.count == 2,
              let parent = UUID(uuidString: String(parts[0])),
              let provider = ProviderKind(rawValue: String(parts[1])) else { return nil }
        return sidebarGroupKey(parent: parent, provider: provider)
    }

    // MARK: - Hydra pairs

    func addHydraPair(_ pair: HydraPair) {
        hydraPairs.append(pair)
    }

    func updateHydraPair(_ id: UUID, _ change: (inout HydraPair) -> Void) {
        guard let index = hydraPairs.firstIndex(where: { $0.id == id }) else { return }
        var pair = hydraPairs[index]
        change(&pair)
        pair.maxHeads = HydraPair.clampedCap(pair.maxHeads)
        guard pair != hydraPairs[index] else { return }
        hydraPairs[index] = pair
    }

    func removeHydraPair(_ id: UUID) {
        hydraPairs.removeAll { $0.id == id }
    }

    func hydraPair(_ id: UUID?) -> HydraPair? {
        guard let id else { return nil }
        return hydraPairs.first { $0.id == id }
    }

    /// The pair a chat leads with: the one for its provider whose lead model is the chat's,
    /// else one for any model on the provider, else the provider's first pair.
    func hydraPair(for provider: ProviderKind, model: String?) -> HydraPair? {
        let candidates = hydraPairs.filter { $0.provider == provider }
        if let model, let exact = candidates.first(where: { $0.orchestratorModel == model }) { return exact }
        if let any = candidates.first(where: { $0.orchestratorModel == nil }) { return any }
        return candidates.first
    }

    // MARK: - Model picker

    func isInModelList(_ pin: ModelPin) -> Bool {
        modelList.contains(pin)
    }

    func addToModelList(_ pin: ModelPin) {
        guard !modelList.contains(pin), modelList.count < Self.modelListLimit else { return }
        modelList.append(pin)
    }

    func removeFromModelList(_ pin: ModelPin) {
        modelList.removeAll { $0 == pin }
    }

    /// Moves `pin` to sit right before or after `target`; returns whether the list changed.
    @discardableResult
    func moveModel(_ pin: ModelPin, to target: ModelPin, placeAfter: Bool) -> Bool {
        guard pin != target,
              let from = modelList.firstIndex(of: pin),
              let to = modelList.firstIndex(of: target) else { return false }
        var dest = to + (placeAfter ? 1 : 0)
        if from < dest { dest -= 1 }
        guard from != dest else { return false }
        let moved = modelList.remove(at: from)
        modelList.insert(moved, at: dest)
        return true
    }

    func preference(for provider: ProviderKind, model: String?) -> ModelPreference {
        guard let model else { return ModelPreference() }
        return modelPreferences[ModelPin(provider: provider, modelID: model).id] ?? ModelPreference()
    }

    func setPreference(_ preference: ModelPreference, for provider: ProviderKind, model: String) {
        let key = ModelPin(provider: provider, modelID: model).id
        modelPreferences[key] = preference == ModelPreference() ? nil : preference
        // নতুন চ্যাট যেন Reset-এর পর পুরোনো effort ফিরিয়ে না আনে।
        if lastModel(for: provider) == model, lastEffort(for: provider) != preference.effort {
            lastEfforts[provider.rawValue] = preference.effort
        }
    }

    private func store<Value: Encodable>(_ value: Value, forKey key: String) {
        if let data = try? JSONEncoder().encode(value) { defaults.set(data, forKey: key) }
    }

    private static func load<Value: Decodable>(_ type: Value.Type, forKey key: String, defaults: UserDefaults) -> Value? {
        guard let data = defaults.data(forKey: key) else { return nil }
        return try? JSONDecoder().decode(type, from: data)
    }

    func binaryPath(for provider: ProviderKind) -> String {
        binaryPaths[provider.rawValue] ?? ""
    }

    func setBinaryPath(_ path: String, for provider: ProviderKind) {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        binaryPaths[provider.rawValue] = trimmed.isEmpty ? nil : trimmed
    }

    func isEnabled(_ provider: ProviderKind) -> Bool {
        !disabledProviders.contains(provider.rawValue)
    }

    func setEnabled(_ enabled: Bool, for provider: ProviderKind) {
        disabledProviders.removeAll { $0 == provider.rawValue }
        if !enabled { disabledProviders.append(provider.rawValue) }
    }

    func monitorsUpdates(_ provider: ProviderKind) -> Bool {
        !unmonitoredProviders.contains(provider.rawValue)
    }

    func setMonitorsUpdates(_ monitors: Bool, for provider: ProviderKind) {
        unmonitoredProviders.removeAll { $0 == provider.rawValue }
        if !monitors { unmonitoredProviders.append(provider.rawValue) }
    }

    func lastModel(for provider: ProviderKind) -> String? {
        lastModels[provider.rawValue]
    }

    func lastEffort(for provider: ProviderKind) -> String? {
        lastEfforts[provider.rawValue]
    }

    func remember(model: String?, effort: String?, for provider: ProviderKind) {
        if lastModel(for: provider) != model { lastModels[provider.rawValue] = model }
        if lastEffort(for: provider) != effort { lastEfforts[provider.rawValue] = effort }
    }

    /// The API key Ensembyte sends to an API-key provider: the value from Settings,
    /// falling back to the provider's env var from the login environment
    /// (`DEEPSEEK_API_KEY` for DeepSeek, `MODEL_API_KEY` for Meta). Command Code's is
    /// optional: the CLI's own `cmd login` serves when it is empty.
    func apiKey(for provider: ProviderKind) -> String {
        readKeychainIfNeeded()
        let stored: String = switch provider {
        case .deepseek: deepseekAPIKeyInput.trimmingCharacters(in: .whitespacesAndNewlines)
        case .meta: metaAPIKeyInput.trimmingCharacters(in: .whitespacesAndNewlines)
        case .zai: zaiAPIKeyInput.trimmingCharacters(in: .whitespacesAndNewlines)
        case .commandcode: commandcodeAPIKeyInput.trimmingCharacters(in: .whitespacesAndNewlines)
        default: ""
        }
        if !stored.isEmpty { return stored }
        guard provider.acceptsAPIKey, let envVar = provider.apiKeyEnvVar else { return "" }
        return (LoginEnvironment.current[envVar] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func hasAPIKey(for provider: ProviderKind) -> Bool {
        !apiKey(for: provider).isEmpty
    }

    /// Settings-bound value for the Providers page, per API-key provider.
    func apiKeyInput(for provider: ProviderKind) -> String {
        readKeychainIfNeeded()
        return switch provider {
        case .deepseek: deepseekAPIKeyInput
        case .meta: metaAPIKeyInput
        case .zai: zaiAPIKeyInput
        case .commandcode: commandcodeAPIKeyInput
        default: ""
        }
    }

    func setAPIKeyInput(_ value: String, for provider: ProviderKind) {
        readKeychainIfNeeded()
        switch provider {
        case .commandcode: commandcodeAPIKeyInput = value
        case .deepseek: deepseekAPIKeyInput = value
        case .meta: metaAPIKeyInput = value
        case .zai: zaiAPIKeyInput = value
        default: break
        }
    }
}

/// The registry's view of the settings; the methods are the ones above.
extension AppSettings: ProviderSettings {}
