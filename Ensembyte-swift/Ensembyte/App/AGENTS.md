# App/
> L2 | Parent: ../../../AGENTS.md

- AppCommands.swift connects native menu commands (including Pause, Resume paused task, and New group controls) to the active workspace and opens Mission Control through its configurable shortcut.
- AppDelegate.swift routes macOS lifecycle events, wake continuation reconciliation, and notification destinations, and starts isolated Debug fixtures before interactive services.
- AppModel.swift owns library, search scope, and workspace-scoped project thread restoration, user-defined sidebar group CRUD, shortcut group creation dispatch, and drag membership persistence, thread/head forking (`fork(_:)`, `toggleForksFold(_:)`, top-level promotion on source deletion), rebinds automatic account switches on the originating thread and preserves shared worktrees on handoff deletion, releases idle runtimes, reconciles startup journals, routes semantic event sound cues while respecting live voice calls and archived threads, suppresses redundant OS default notification alerts, and delivers fixed-copy thread notifications.
- AppModel+Effort.swift matches model names and CLI IDs for both pickers. It validates composer changes against the provider, model and pair, remembers per-model preferences and resolves native effort for launch and delivery.
- AppModel+Hydra.swift prepares head worktrees, resolves handoff-inherited unmerged teams (`handoffAncestors`), records landing intent, captures pre-landing dirty paths and post-landing checkpoints, authorizes and revalidates Mission Control worktree reveals, and protects recovery-owned copies.
- AppModel+HydraMerge.swift gathers native and handoff-inherited unmerged head landings, verifies per-checkpoint group ownership across local/worktree/multi-project checkouts without uncontended sibling false pauses, gates candidate publication, opens PRs with CLI banner filtering and HTTPS API fallback, routes pause/failure notes with `.error` and PR/settlement notes with `.hydraUpdate`, and checks interrupted requests through the forge.
- AppModel+HydraPairs.swift applies the lead model, native effort or guided preference, and speed when a pair changes.
- AppSettings.swift stores separate native and guided effort preferences per model, automatic account-switch failover flags, master/settle sound cue switches with unforced legacy `disabledSoundCues` cleanup, bounded LRU per-project thread selections, bounded sidebar provider-group folds, sidebar Running section collapse state, transient sidebar auto-pin mode (`SidebarAutoPinMode`) and clamped recency window, and project-scoped verification approvals.
- ApplicationRestartBenchmarkFixture.swift seeds and then validates an interrupted conversation, provider identity, approval, and editor draft through local startup in an isolated child.
- AppUpdater.swift verifies signed manifests or GitHub release SHA-256 digests, enforces Developer ID / key-pin continuity, and stages release artifacts before handing off to the installer.
- EnsembyteApp.swift selects the interactive scene or isolated XCTest host and exposes accessible aggregate session status in the menu bar.
- DisplayedBenchmarkProviderLoad.swift feeds synthetic Codex subprocess deltas into the isolated displayed timeline while it scrolls.
- GitHubConnection.swift coordinates GitHub credentials and connection state.
- HydraCookbook+Resolve.swift resolves recipes against installed providers and model catalogs.
- HydraProcessRestartFixture.swift writes synthetic checkpoints and reconciles them in fresh Debug children on a marked temporary profile and timestamps the recovery receipt.
- InteractivePerformanceFixture.swift correlates displayed input with compositor frames and samples transcript memory, registered runtimes, and timeline blocks through hydration, switching, and eviction.
- LegacyMigration.swift copies settings and history from the earlier app name once.
- PersistenceRestartBenchmark.swift measures a fresh Debug child reopening a marked synthetic library and transcript.
- Storage+Attachments.swift adds imported attachments to the SwiftUI composer binding.
- UpdateChecker.swift discovers available stable release artifacts, merges fresh release metadata, resolves per-asset digests/sidecars, and delivers one update notification per version outside capture runs.
- Browser/ owns the in-app browser state and presentation.
- Captures/ supplies app capture modes and fixtures.
- Runtime/ binds provider sessions, thread state, and durable Hydra and continuation operations.
- Views/RootView.swift hosts the selected chat, prebuilds only eligible existing runtimes, retires evicted columns, clears the empty detail view for the recovery bar, and supplies Mission Control with the enclosing scroll view.
- Views/HydraRecoveryBanner.swift derives orphaned Hydra recovery counts, summaries, collapse/auto-expand state, Reduce Motion geometry, and VoiceOver metadata, and renders the floating/inset Liquid Glass recovery bar and `.presentedChrome()` review popover.
- Views/Usage/ চ্যাটের অ্যাকাউন্টের ব্যবহার, লগইন আর reset দেখায়।
- Views/Chat/LimitHandoffActions.swift চেক ব্যর্থ হলে সেই অ্যাকাউন্টে চালিয়ে যাওয়ার বিকল্প বাদ দেয়।
- Views/Composer/ owns the draft, the model picker and the animated effort slider shared with Views/Settings/.
- Views/Settings/ edits app preferences including model pins, defaults and Hydra pairs.
- Views/Chat/HydraGoalRecoveryView.swift renders persisted Hydra checkpoints with `.floating` Liquid Glass or `.embedded` card framing, crisp status badges, `.presentedChrome()` inspection popovers, Reduce Motion support, and VoiceOver traits/hints.
- Views/Chat/HydraMissionControlView.swift routes live and orphan goal controls, moves keyboard and VoiceOver focus to selected dependency headers, respects Reduce Motion, and revalidates worktree reveals through AppModel immediately before opening Finder.
- Views/Chat/HydraMissionControlSnapshot.swift indexes checkpoint dependencies, derives task state summaries, scopes task selection and keyboard traversal, validates ownership-bound worktree reveal paths, and matches orphan recovery checkpoints.
- Views/Chat/ArtifactFilePreview.swift checks the owning thread's workspace and renders bounded text, raster images, and keyboard/VoiceOver-navigable PDF pages from authorized bytes.
- Views/Diff/DiffInspector.swift presents thread changes with path-specific unified and split review controls, inline comments, and Reduce Motion.
- Views/ presents workspace features, sidebar motion, VoiceOver accessibility (`SidebarAccessibility`), keyboard navigation (`SidebarKeyboardNavigation`), prominent live Running section (`SidebarRunningProminence`, `SidebarWorkingTicker`), transient sidebar auto-pinning (`SidebarAutoPin`), IDE file/change accessibility, composer motion/keyboard focus, accessible settings controls, and their actions.
- Views/Terminal/TerminalStore.swift owns shared in-memory shells and binds reconnect to the ended session and workspace.
- Views/Terminal/TerminalPanel.swift hosts the shared terminal in chat, restores keyboard focus when hidden, and resolves the current directory for shell actions.
- Views/Palette/CommandPalette.swift pages workspace matches, routes commands by stable identity, binds creation to the displayed project and path, revalidates command identity and scope, restores keyboard focus, and opens conversation search.
- Views/Palette/ConversationSearchView.swift filters and pages redacted conversation and artifact excerpts with Page Up/Down keyboard navigation, accessibility metadata, rechecked library scope, and shared Escape dismissal.
- Window/ coordinates native windows and window-owned state.
- Views/Chat/TimelineBlockPositions.swift resolves scroll anchors against the displayed block snapshot and preserves repeated-ID ordering.
- Views/Chat/ThreadTimeline.swift mounts paged transcript rows, caches the scroll outline and last user marker, and disconnects reveal callbacks on disappearance.
- Views/Chat/TimelineMinimap.swift draws visible outline ticks in a Canvas, uses the cached last user marker as fallback, and supports adjustable VoiceOver navigation.

[PROTOCOL]: Update this header on change, then check AGENTS.md
