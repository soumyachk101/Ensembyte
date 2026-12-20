# Changelog

All notable changes to Ensembyte are documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

The umbrella version tracks cross-project work. Each subproject (Ensembyte-swift,
Ensembyte-rust) keeps its own changelog for platform-specific changes.

## [1.1.34] - 2026-12-20

### macOS Updates (`Ensembyte-swift/`)
- After a workspace credit refusal, a manual send refreshes the selected account before evaluating stale usage or workspace state. Accounts that remain unavailable are still blocked.

## [1.1.33] - 2026-12-19

### macOS Updates (`Ensembyte-swift/`)
- After a failed request, Send respects the account you selected while the request was running. You can reselect the default account when the open chat still uses a different one.
- Codex checks the destination again before switching. A workspace credit refusal temporarily excludes other accounts known to share that workspace. An individual usage limit still allows an eligible teammate.
- Usage meters now show the percentage used. A workspace credit error blocks spending a banked reset on an issue it cannot fix.
- If the new account is unavailable, your draft stays in place. Queued messages keep their attachments, and editing a blocked request no longer erases its history.

## [1.1.32] - 2026-12-18

### macOS Updates (`Ensembyte-swift/`)
- Claude and Grok also keep automatic account switches in the current chat. Queued attachments and changed prompts stay available for review. A successful turn allows a new switch sequence on the next composer send.
- Updated sign-in detection for Cursor, Devin, OpenCode Zen and Go, Antigravity, Copilot, Pi and omp. Incomplete usage reports no longer become zero usage.
- DeepSeek, Meta, Z.ai and Command Code retire stale sessions and meter reads when the key changes. Z.ai rechecks the selected card and quota before spending and verifies the matching reset period.
- Recovered drafts require a verified destination login before automatic dispatch. The app asks for missing files and preserves queued work for review. Confirmed retry failures no longer block future switches.
- Scheduled continuations preserve their cancellation controls and wait for all exhausted windows to reset.
- Edits you make while switching accounts stay in the composer. Editing or clearing a recovered draft turns off automatic sending for that handoff, even after Undo or restarting the app. Use Send when ready.
- Each account gets its own Terminal login script. Ensembyte checks the new login after the command succeeds. A Grok login without an email clears the previous email and plan.
- Z.ai skips the reset request when the selected meter is already clear. Changing keys stops confirmation checks for the old key.
- Automatic account switching now recognizes Codex usage limits before a reply starts and skips accounts known to share a workspace that has run out of credits.
- Added Codex accounts keep sign-in locks and session controls separate. Temporary check failures offer a retry, and revoked logins prompt for sign-in.
- The usage panel follows the chat’s account and checks reset availability and expiry before use. For count-only Codex resets, the panel shows one reset button after verifying the owner and workspace.
- The installer displays a continuous glass infinity loop, with drag instructions above the icons and filenames left to Finder.

## [1.1.31] - 2026-12-13

Ensembyte 1.1.31 adds `GPT-6.3 Astra` (`gpt-6.3-astra`) to the Codex model catalog, introduces a redesigned modular reasoning-effort slider and model picker (`EffortScale`, `AppModel+Effort`, `EffortSlider`, `EffortTrack`, `ModelEffortButton`), and separates native provider effort levels from optional `EffortGuidance` for fixed-level models.

### macOS Updates (`Ensembyte-swift/`)
- **Codex `GPT-6.3 Astra` Catalog Entry (`ProviderRegistry.swift`, `EffortRoutingTests.swift`)**: Adds `gpt-6.3-astra` with 7 native reasoning levels (`low` through `persistent`), default `low`, and priority fast-mode support while keeping existing Codex catalog defaults intact.
- **Modular Reasoning Effort Slider & Guided Routing (`EffortScale.swift`, `AppModel+Effort.swift`, `EffortSlider.swift`, `EffortTrack.swift`, `ModelEffortButton.swift`, `ModelsSettingsPage.swift`, `ThreadRuntime.swift`, `ACPSession.swift`, `AppSettings.swift`, `Library.swift`, `EffortSliderTests.swift`)**: Unifies effort scaling across composer popovers, Settings → Models, ACP catalog ordering, and Hydra pairs; renders ambient/interactive track visuals with Reduce Motion and performance-mode gating; and isolates per-model `effortGuidance` persistence from provider CLI flags.

## [1.1.30] - 2026-12-11

Ensembyte 1.1.30 adds same-thread automatic account failover so opt-in usage-limit switches continue directly in the originating chat transcript rather than opening a separate thread, alongside Hydra manual-publication prompt wording refinements (`AutoContinue`, `ThreadRuntime`, `AppModel`, `ContinuationCheckpoint`, `Storage`, `Hydra`, `SettingsView`).

### macOS Updates (`Ensembyte-swift/`)
- **Same-Thread Automatic Account Handoff (`AutoContinue.swift`, `ThreadRuntime.swift`, `AppModel.swift`, `ContinuationCheckpoint.swift`, `Storage.swift`)**: Allows auto-started `ContinuationHandoffIntent` values to retain `sourceThreadID` (`continuesInSourceThread`), retires the exhausted session and rebinds the replacement account in place (`bindAutomaticHandoff`), atomically claims the next turn while consuming `handoffDraft` and `continuationCheckpoint` via `DiskWriter.claimHandoffTurn`, scopes provider item IDs (`transcriptID(for:)`) across replacement turns, preserves same-thread recovery semantics on wakeup reconciliation, and expands `AutoSwitchAccountTests`.
- **Hydra Manual-Publish Wording & Settings Copy (`Hydra.swift`, `AppSettings.swift`, `SettingsView.swift`, `HydraTaskSchedulingTests.swift`)**: Gates project-checkout publication wording in `HydraPrompts.projectRule(_:autoMerges:)` with `manualPublishRule` when `autoMerges` is off and updates **Auto-switch account on usage limit** copy in `ConversationSettingsSection`.

## [1.1.29] - 2026-12-10

Ensembyte 1.1.29 delivers the six-part sidebar overhaul—nested thread/head forking, user-defined collapsible groups with drag-and-drop, Reduce Motion-aware animations, full VoiceOver and keyboard navigation, a prominent live **Running** section, and opt-in transient auto-pinning—alongside the Liquid Glass Hydra orphan checkpoint recovery banner and popover (`PRs #159, #160, #163, #164, #165, #166, #167`).

### macOS Updates (`Ensembyte-swift/`)
- **Nested Thread & Hydra Head Forking (`Library.swift`, `ThreadRuntime.swift`, `AppModel.swift`, `SidebarView.swift`)**: Adds `ChatThread.forkedFromThreadID` with lenient decoding, `AppModel.fork(_:)` context copying, foldable connector nesting, top-level promotion on source deletion, and context menu entry points (`PR #159`).
- **User-Defined Sidebar Groups (`Library.swift`, `LibraryStore.swift`, `Popovers.swift`, `AppModel.swift`, `SidebarView.swift`)**: Adds persistent `SidebarGroup` and `ChatThread.groupID`, group CRUD/reordering, submenu move actions, list-wide drag-to-group/ungrouping, and preserved built-in provider grouping (`PR #160`).
- **Sidebar Animations, Accessibility & Running Prominence (`SidebarView.swift`, `AppCommands.swift`, `Shortcuts.swift`, `AppModel.swift`)**: Coordinates project motion primitives and Reduce Motion transitions (`PR #163`), adds complete VoiceOver labels/traits/actions and arrow/Return/`Opt+Cmd+N` keyboard navigation (`PR #165`), and surfaces running heads in a live top **Running** section with `.task(id:)` working-word ticker cleanup and item-scoped popovers (`PR #166`).
- **Opt-In Auto-Pinning & Liquid Glass Hydra Recovery UI (`AppSettings.swift`, `HydraSettingsPage.swift`, `HydraRecoveryBanner.swift`, `HydraGoalRecoveryView.swift`, `RootView.swift`)**: Adds **Off / Running / Running or recent** transient auto-pinning without mutating manual pins (`PR #167`) and upgrades orphaned Hydra checkpoint recovery into an inset `.floatingGlass` bar, collapsible capsule badge, and premeasured review popover (`PR #164`).

## [1.1.28] - 2026-12-09

Ensembyte 1.1.28 streamlines Settings → General sound preferences into clean automatic **Event sound effects** and **Sound when settling** toggles, refines Hydra auto-publication and remote-bound direct existing-PR merge rules with forge-default merge methods, and verifies both subsystems under Step 4 adversarial hardening and Step 5 2,500-task concurrency load suites (`SoundCue`, `AppSettings`, `SettingsView`, `Hydra`, `MergeRequestLink`, `ThreadRuntime`).

### macOS Updates (`Ensembyte-swift/`)
- **Simplified Sound Settings & Automatic Lifecycle Chimes (`SoundCue.swift`, `AppSettings.swift`, `SettingsView.swift`)**: Replaces per-event `EventSoundCueRow` toggles, **Restore defaults**, and inline `speaker.wave.2` preview buttons in `GeneralSettingsContent` and `ConversationSettingsSection` with single clean **Event sound effects** (`EventSoundSettingsCopy.default`) and **Sound when settling** switches, removes dead `resetSoundCues()`/`disabledSoundCues`/`setSoundEnabled` state, preserves independent `settleSound` behavior, and clears unforced legacy `disabledSoundCues` defaults on startup.
- **Hydra Auto-Publish Rules, Direct Existing PR Merge Exception & Default Forge Merge Method (`Hydra.swift`, `MergeRequestLink.swift`, `ThreadRuntime.swift`)**: Extracts `HydraPrompts.prMergeRule` into `autoMergeRule` and `soloPolicy`, preserves the direct existing-PR merge exception in `delegationRequest` across `solo` and `explicitSpawn` modes, forwards `autoMerges: app.settings.hydraAutoMerge` into `HydraPrompts.reportMessage(...)` inside `ThreadRuntime.startHydraReportTurn()`, and drops hardcoded `--merge` in `MergeRequestLink.prompt` (`gh pr merge <number>`) to honor each repository's default merge method.
- **Adversarial Hardening & 2,500-Task Concurrency Verification (`Hydra.swift`, `AppSettings.swift`, `SoundCueTests.swift`, `HydraTaskSchedulingTests.swift`)**: Guards legacy `disabledSoundCues` cleanup with `!defaults.objectIsForced(forKey:)`, enforces Git-remote origin validation and isolation from checked-out branches/unmerged team work on direct PR merges, replaces `"run one verification if it matters"` with mandatory checkout review and project tests before lead completion, inspects SwiftUI view trees for hidden per-event UI, and passes 2,500-task concurrency load suites for both sound copy/bursts and Hydra policy/merge evaluation.

## [1.1.27] - 2026-12-09

Ensembyte 1.1.27 fixes false unverified-ownership pauses during Hydra merges in solo `.local` workspaces and post-turn head landings, and fixes manual **Create pull request** and automated Hydra PR creation failures across GitHub repositories (`HydraMergeOwnership`, `AppModel+Hydra`, `AppModel+HydraMerge`, `Git`, `GitHubAPI`, `Shell`).

### macOS Updates (`Ensembyte-swift/`)
- **Hydra Local-Checkout & Post-Turn Ownership Verification (`Hydra.swift`, `AppModel+Hydra.swift`, `AppModel+HydraMerge.swift`)**: Records pre-landing dirty baselines (`preLandingDirtyPaths`) and post-landing checkpoints (`landedCheckpoint`) per head and validates candidate paths across their newest authoritative checkpoint group (`HydraMergeOwnership`), eliminating false pauses on uncontended `.local` workspaces and multi-project checkouts while continuing to reject pre-existing WIP, external post-landing edits, and active/evicted sibling contention (including symlinked and case-insensitive paths).
- **GitHub Pull Request Creation & HTTPS REST Fallback (`Git.swift`, `GitHubAPI.swift`, `ChatView.swift`, `AppModel+HydraMerge.swift`, `Shell.swift`)**: Passes explicit `--repo`, `--head`, and `--base` flags, safely creates `ensembyte/...` PR branches from commits on default or detached `HEAD` without stranding on push failures, extracts repository-bound PR URLs while ignoring `gh` CLI upgrade banners, adds direct HTTPS REST API PR creation/lookup with `HydraPublicationLaunchGate` revocation cancellation and secret redaction across forge errors, and validates both paths under 2,500-task concurrency load suites.

## [1.1.26] - 2026-12-09

Ensembyte 1.1.26 updates trademark contact destinations inside Settings → About → Credits → Licenses to `contact@soumyachakraborty.dev` and `https://ensembyte.vercel.app`, converts inline contact lines into Liquid Glass **Email** and **Website** buttons with clipboard fallback, and enforces strict URL/bundle parity validation.

### macOS Updates (`Ensembyte-swift/`)
- **Interactive Licenses Contact Buttons & URL Hardening (`LicenseNotice`, `LicensesRow`, `SettingsView`, `TRADEMARK.md`, `check_swift_release_bundle.py`)**: Replaces legacy `hi@ensembyte.app` and `https://ensembyte.app` text with native **Email** / **Website** action buttons, adds automatic clipboard copy feedback when no mail handler is configured, enforces canonical `mailto:` and allowlisted `https:` validation across fenced Markdown, and checks `TRADEMARK.md` parity in release builds.

## [1.1.25] - 2026-12-09

Ensembyte 1.1.25 introduces synthesized semantic event sound cues (`SoundCueKind`, `EventChimes`), Play / Pause composer controls with exact mid-task auto-resume (`PausedTurnResumeBuilder`, `ThreadRuntime`), and bounded concurrency/security hardening across sound routing and resumed context.

### macOS Updates (`Ensembyte-swift/`)
- **Distinct Event Sound Effects & Settings (`SoundCueKind`, `EventChimes`, `AppSettings`, `SettingsView`)**: Adds distinct acoustic cues for turn completion, errors, approvals/questions/plans, quota ceilings, account failover hops, Hydra updates, and thread settlement, with per-event toggles and preview buttons.
- **Play / Pause & Exact Auto-Resume (`ComposerView`, `ThreadRuntime`, `PausedTurnResumeBuilder`, `AppCommands`)**: Converts the composer stop control into **Pause** while active and **Play / Resume** when paused with an empty draft, preserving interrupted context safely inside bounded redacted snapshot delimiters.

## [1.1.24] - 2026-12-09

Ensembyte 1.1.24 fixes sticky exhausted-account routing on both automatic and manual account switches (`AutoContinue`, `ThreadRuntime`, `ProviderAccountStore`, `ProviderRegistry+Accounts`, `CodexSession`), adds one-click continuation controls with attachment preservation, isolates non-default accounts from shell auth overrides, and hardens concurrency, identity, and project scoping.

### macOS Updates (`Ensembyte-swift/`)
- **One-Click & In-Thread Account Continuation (`LimitHandoffActions`, `UsageAccountSwitcher`, `ComposerView`, `ThreadRuntime`)**: Added **Continue on…** / **Switch & continue on…** actions and manual send-triggered handoffs preserving composer attachments, while withholding session account lock-in during pre-send warmup.
- **Workspace Credit Depletion, Shell Auth Isolation & Hydra Carry-Over (`CodexSession`, `ClaudeSession`, `ACPSession`, `ProviderAccountStore`, `AppModel+HydraMerge`)**: Detects backend `limitReached` and quota exhaustion signals, strips conflicting shell env credentials on added profiles, unblocks auto-switch on idle Hydra chats with landed unmerged files, and carries inherited head landings across handoffs cleanly.
- **Concurrency Locks, Scoped Selection & Picker Filtering (`AutoContinue`, `ProviderRegistry+Accounts`, `ThreadRuntime`, `TimelineRows`)**: Prevents duplicate concurrent handoff threads, enforces fail-closed Codex principal probes and normalized email deduplication, isolates manual redirects via monotonic generation & project scoping, syncs cooldown/failed-read/exhausted picker filters, and supports reverse-scanned `.warning`/`.error` limit CTAs.

## [1.1.23] - 2026-12-06

Ensembyte 1.1.23 restores seamless in-app **Update & restart** for GitHub releases by verifying GitHub's immutable release SHA-256 digests and sizes alongside offline Ed25519 manifests, hardened signature continuity checks, and live metadata re-verification.

### macOS Updates (`Ensembyte-swift/`)
- **Dual-Mode Verified In-App Updater (`UpdateChecker`, `AppUpdater`, `ReleaseManifestVerifier`, `ReleaseUpdatePipeline`, `AboutUpdateViews`)**: Restored one-click **Update & restart** for standard GitHub releases using server-published SHA-256 `digest` and exact byte-length verification while retaining Ed25519 signed manifest priority when `.manifest.json`/`.manifest.sig` sidecars are present.
- **Hardened Update Integrity & Cache Resistance (`AppUpdater`, `UpdateChecker`)**: Re-fetches release metadata live before digest installation so `UserDefaults` cannot serve stale checksums, prioritizes version- and architecture-specific `.dmg` assets cleanly, merges newer `/releases/latest` asset lists reliably, enforces strict nested code-signature validation flags (`kSecCSStrictValidate`), blocks Developer ID downgrades, and verifies `ReleaseSigningPublicKey.txt` pin continuity across upgrades.

## [1.1.22] - 2026-12-06

Ensembyte 1.1.22 introduces opt-in automatic multi-account failover on provider usage limits (`AutoSwitchPolicy`, `AutoContinue`, `ThreadRuntime`), preserving context safely across accounts while preventing ping-pong loops, thundering herds, and credential leakage.

### macOS Updates (`Ensembyte-swift/`)
- **Opt-In Automatic Account Switching (`AppSettings`, `SettingsView`, `AutoContinue`, `ThreadRuntime`)**: Added `"Auto-switch account on usage limit"` (disabled by default) in Settings to automatically hand off conversations cleanly to an unvisited signed-in account of the same provider with spare quota headroom and start the continuation turn automatically.
- **Anti-Loop Policy, Freshness & Principal Binding (`AutoSwitchPolicy`, `AccountCooldownTracker`, `ProviderRegistry+Accounts`)**: Enforces a 4-hop chain limit (`visitedAccountIDs` deduplicated in `ThreadDocument`), per-account reset-bounded cooldowns with stale-probe rejection (`maxUsageAge` + `lastUsageReadFailed`), normalized email and Codex `ProviderAccountPrincipal` deduplication, and destination verification before crash/wake dispatch.
- **Burst Serialization, Follow-Up & Worktree Safety (`AutoContinue`, `ThreadRuntime`, `AppModel`, `ContinuationCheckpoint`)**: Linearizes concurrent account sweeps and spreads load across healthy slots using in-flight reservations, prevents queued follow-ups from firing on spent accounts, preserves active background focus and running Hydra leads, hardens secret/key/URL redaction with pre-compiled regex rules, and canonicalizes shared worktree deletion guards.

## [1.1.21] - 2026-12-06

Ensembyte 1.1.21 delivers native code navigation, local LSP integration, full-text conversation search, unified command palette paging, crash/Hydra goal recovery, scroll/stream performance optimizations, process & SSE security hardening, macOS accessibility polish, and release bundle verification for `Ensembyte-swift`.

### macOS Updates (`Ensembyte-swift/`)
- **Native IDE Syntax Highlighting, Symbol Outline & Local LSP (`IDESyntaxHighlighter`, `IDECodeAnalyzer`, `LanguageServerClient`)**: Added native incremental syntax highlighting, file outlines, UTF-16 local LSP diagnostics/definitions, and single-edit completion previews for approved project servers.
- **Full-Text Conversation Search & Paged Command Palette (`ConversationSearchView`, `CommandPalette`, `LocalSearchIndex`)**: Added private SQLite search over redacted transcripts and workspace artifacts alongside keyboard-first Page Up/Down navigation, stable selection identity, and focus restoration across `⌘K` and search toggles.
- **Crash & Hydra Recovery + Worktree Authorization (`HydraGoalJournal`, `HydraMissionControlSnapshot`, `IDEEditorStore`)**: Reconciles interrupted turns and orphaned recovery goals on launch and wake, binds Mission Control worktree reveals to authoritative ownership, and protects dirty IDE files during conflict overwrites.
- **UI Rendering & Scroll Stream Performance (`TimelineBlockCache`, `TimelineMinimap`, `RuntimeStreamPacing`, `ThreadRuntime`)**: Indexed viewport scroll anchors, moved minimap ticks to `Canvas`, enabled idle hidden-transcript eviction, and held stream flushes smoothly across active scroll intervals with safe delta flushing on teardown/save.
- **Owned Process Tree Reaping & Stream Bounds (`StdioProcess`, `Shell`, `MCPWire`, `OpenAICompatibleSession`)**: Added launch-bound `OwnershipRecord` process-tree verification, strict `16 MB` SSE/JSON framing caps (`SSELineBuffer`), `8 KB` HTTP error body caps, and bounded tool-call accumulators.
- **Accessibility, Window Restoration & Release Gate (`AppModel`, `UpdateChecker`, `DiffInspector`, `ComposerView`, `TerminalPanel`, `check_swift_release_bundle.py`)**: Added read-only launch thread restoration, wake reconciliation, MenuBar VoiceOver live labels, Reduce Motion support, PDF page accessibility, and automated thin-`arm64` release bundle inventory & strict signature checks.

## [1.1.20] - 2026-11-14

Ensembyte 1.1.20 enhances multi-agent reliability and system robustness in `Ensembyte-swift`—adding accurate dual-clock attribution for Hydra turn budgeting versus watchdog stalls, volume inode tracking for Git index rewrite detection, double-generation verification against tree walk race conditions, orphaned tool approval cleanup on provider crashes, and atomic generation guards for credit balance polling.

### macOS Updates (`Ensembyte-swift/`)
- **Hydra Turn Budgeting & Dual-Clock Attribution (`AppModel+Hydra.swift`, `ThreadRuntime.swift`, `Hydra.swift`)**: Head cards and persisted history now explicitly distinguish whether a head was stopped by the watchdog stall timer (`HydraWatchdog.stalledNote`) or by turn budget exhaustion (`HydraBudget.stoppedNote`), eliminating misleading activity labels and ensuring clear diagnosis in multi-agent runs.
- **Capture Run Isolation (`AppModel+Hydra.swift`)**: Prohibits launching real Hydra heads during automated tour and capture runs (`CaptureRun.isEnabled`), writing an inline timeline note instead so work stays in-thread without spawning worktrees or mutating capture storage.
- **Unified Quiescence Core (`ThreadRuntime.swift`)**: Consolidated dispersed idle, revert, prompt-queue, and Hydra batch checks into a single canonical `isQuiescent` property used across history archiving, merge readiness, and auto-continuation.
- **Git Working Tree Inode Rewrite Detection (`WorkingTreeWatch.swift`)**: Extended `IndexStamp` to track volume file-identifiers (`inode` via `.fileIdentifierKey`), detecting Git index file rewrites even when file size and mtime are identical.
- **Tree Walk Double-Generation Verification (`WorkingTreeWatch.swift`)**: Enforces pre- and post-walk generation verification during tree captures, discarding race-condition snapshots if background Git operations land during the walk, backed by bounded single-retry fallback.
- **Provider Connection Crash Teardown & Approval Drainage (`ACPSession.swift`, `ClaudeSession.swift`, `CodexSession.swift`)**: Automatically resolves stranded tool approvals, drops orphaned permission requests, fails running turns with `.failed` status, and reconciles archive confirmation on unexpected connection drops.
- **Provider Credits Read-Generation Guards (`ProviderRegistry.swift`, `ProviderRegistry+Accounts.swift`, `ProviderRegistry+CLIUpdates.swift`)**: Guarded provider credit balance and account queries with generation sequences and a 25-second watchdog timer, preventing slow out-of-order balance fetches from overwriting newer post-spend balances.
- **IDE Empty State Polish (`IDESectionView.swift`)**: Added empty workspace placeholder with project-opening controls when no directory is open, improved tab selection indicators, and refined diff drawer toggling.

## [1.1.19] - 2026-11-13

Ensembyte 1.1.19 introduces IDE Mode in `Ensembyte-swift` with an editable code view, live file tree, working-tree changes tab, and embedded terminal pane directly beside the conversation, alongside disk-drift detection for agent edits, workspace persistence across relaunches, and Fable 5.2 catalog consolidation.

### macOS Updates (`Ensembyte-swift/`)
- **IDE Mode (`IDESectionView`, `IDEEditorStore`, `IDEFileTree`, `IDEFileIO`)**: A third docked column toggled from chat chrome, featuring a searchable file tree with per-type icons, an editable code editor with unsaved markers and Cmd-S save, and a working-tree Changes tab with live unified diffs.
- **Agent-Edit Safety in the IDE Editor (`IDEEditorStore.checkDiskDrift`)**: Open buffers actively track disk state; when an agent modifies a file mid-edit, a conflict banner lets users choose between "Reload" or "Keep my edits", while clean buffers silently follow agent writes.
- **Terminal Tab in the IDE Pane (`IDESectionView+Terminal.swift`)**: Hosts the thread shell directly beside the code view with restart controls and exited-shell indicators, shared with the chat terminal.
- **Pane State Persistence (`IDEEditorStore+Persistence.swift`)**: Open files, tab selection, and dirty flags persist under Application Support across application relaunches.
- **Fable 5.2 Model Picker Consolidation (`ProviderRegistry.swift`, `CommandCodeAPI.swift`)**: Folded seeded Fable row and live CLI catalog into one unified Fable 5.2 entry, aliasing legacy `claude-fable-5-1` identifiers.
- **Status Bar & Diff Summaries (`IDESectionView.swift`, `HydraCookbook.swift`)**: Added editor status bar showing language and line counts, aggregated `+N / -M` line summaries across modified files, and updated Hydra recipes to Fable 5.2.

## [1.1.18] - 2026-11-12

Ensembyte 1.1.18 strengthens secret hygiene and GitHub App identity across both clients—fixing the `ensembyte[bot]` user ID (`352044576`), adding automatic `Co-authored-by` git-hook attribution, eliminating plaintext credential fallbacks, hardening MCP proxy/OAuth handling, stabilizing provider lifecycle polling, and isolating per-directory Git status caching in `Ensembyte-swift`.

### macOS Updates (`Ensembyte-swift/`)
- **Ensembyte[bot] Commit Attribution & App Identity (`CommitCredit.swift`, `GitHubAppIdentity.swift`, `Shell.swift`)**: Fixed `botUserID` (`352044576`), updated App client ID (`Iv23lip8dk91VWKI1t22`), and installed `git-hooks` wrappers via `GIT_CONFIG_COUNT`/`core.hooksPath` to chain existing repo hooks and append `Co-authored-by` trailers on agent commits.
- **Per-Installation Token Store & Keychain Override (`GitHubAppAuth.swift`, `GitHubConnection.swift`, `GitHubSettingsSection.swift`)**: Isolated cached installation tokens per installation ID (`BotTokenStore`), cleanly separated `humanOverlay` and `botOverlay`, and added Keychain override controls for the App private key in Settings.
- **Zero Plaintext Secret Fallbacks (`AppSettings.swift`, `GitHubAuth.swift`)**: Removed `UserDefaults` plaintext storage fallbacks on Keychain write refusal (in-memory only + `keychainUnavailable`), shortened the `gh` CLI cache TTL to 60s, and invalidated cached auth on 401 responses.
- **MCP & OAuth Hardening (`MCPOAuth.swift`, `MCPProxy.swift`)**: Added proactive `TokenDecision` refresh when tokens omit `expires_at`, and enforced a 32 MiB `bodyLimit` on non-SSE upstream proxy responses.
- **Provider Lifecycle & Reset Polling (`ZaiAPI.swift`, `PlanLimits.swift`, `ProviderRegistry.swift`, `CopilotSession.swift`)**: Switched Z.ai credit resets to bounded `confirmReset` polling with `ResetOutcome.pending`, added `limitsReadGeneration` watchdog guards against stale writes, and capped `CopilotSession` shutdown at 2 seconds.
- **Per-Directory Git Cache, Pure Reorder Math & Cleanup (`ChatView.swift`, `ReorderLayout.swift`, `EnsembyteCoreTests`)**: Scoped git status models, request coalescing, and 32-entry LRU caching per directory; extracted `ReorderLayout`; removed dead views/APIs; and added 5 new XCTest suites (77 tests passing).

### Windows & Linux Updates (`Ensembyte-rust/`)
- **Bot Co-Author Attribution Fix (`commit_credit.rs`, `credentials.rs`)**: Updated `ensembyte[bot]` user ID from `346184242` to `352044576` so agent commit trailers and git identity configuration resolve accurately to `ensembyte[bot]`.

## [1.1.17] - 2026-11-04

Ensembyte 1.1.17 introduces Ensembyte[bot] native GitHub App RS256 authentication and dynamic installation token minting, direct Artifacts HUD controls in chat chrome, terminal monospace advance validation, provider credential isolation, and cross-platform GPUI WebView composition stability.

### macOS Updates (`Ensembyte-swift/`)
- **Native GitHub App Authentication (`GitHubAppAuth.swift`)**: Direct RS256 JWT generation using Apple's Security framework (`.rsaSignatureMessagePKCS1v15SHA256`) with zero third-party cryptography dependencies.
- **Dynamic Installation Token Minting (`GitHubConnection.swift`)**: Authenticates against GitHub App REST endpoints to mint and rotate short-lived (1-hour) installation access tokens for repository operations and workflow automation.
- **GitHub Connection Management View**: Added `GitHubConnectView` and `GitHubSettingsSection` to inspect installation credentials, test token connectivity, and view repository access scopes.
- **Direct Artifacts HUD Toggle (`ChatView.swift`)**: Upgraded top chrome capsule button to direct **Artifacts** toggle with checklist iconography and smooth sliding drawer animation.
- **Terminal Monospace Advance Validation (`TerminalFont.swift`)**: Enforces `picked.isFixedPitch` monospace checks to prevent non-monospaced fallback fonts from distorting SwiftTerm character cell widths and horizontal layout grids.
- **OpenCode Zen Credential Matching (`ProviderRegistry.swift`)**: Hardened credential registry matching to explicitly target the bare `"opencode"` identifier, preventing accidental collisions with OpenCode Go credentials.

### Windows & Linux Updates (`Ensembyte-rust/`)
- **WebView Composition Stability (`windows_webview.rs`, `view.rs`)**: Introduced layout-compatible local `NativeComposition` handle abstraction in GPUI WebView integration, resolving external type dependency issues and ensuring smooth Windows and Linux builds.

## [1.1.16] - 2026-11-01

Ensembyte 1.1.16 brings interactive timeline task tracking with live in-flight tool following, non-blocking asynchronous storage serialization, Hydra multi-agent activity overviews, high-DPI glyph caching, and background GitHub credential warming in Ensembyte-swift for macOS.

### macOS Updates (`Ensembyte-swift/`)
- **Interactive Timeline Tasks (`TodoCard`)**: Fully redesigned timeline task checklist featuring dynamic progress tracking, live turn elapsed timers, and active in-flight tool call following.
- **Intelligent Task Folding**: Automatically folds completed steps past 6 items to keep running tasks in focus while preserving row disclosure states across list updates.
- **Hydra Multi-Agent Activity Overviews (`HydraActivityGroup`)**: Grouped overview of lead threads and active subagent heads with automatic status sorting and idle watchdog state pruning.
- **High-DPI Glyph Cache (`GlyphCache`)**: Centralized multi-scale caching and rasterization for inline template and tinted dragon head glyphs across Markdown and AppKit link paragraphs.
- **Async Non-Blocking Storage**: Deserializes thread documents, turn records, and continuations on background queues (`readDocument`, `readRecentDocument`, `readTurns`), eliminating MainActor UI stalls.
- **Clean Layered Attachment Bridge**: Relocated composer attachment binding logic to `Storage+Attachments.swift` in the App layer, strictly preserving one-way architecture layering.
- **Safe Patch Truncation & Git Lane Discipline**: Working tree diff patches truncate strictly at file boundaries (`diff --git `), and mutating subcommands (`commit`, `clean`) are classified into dedicated checkpoint lanes.
- **Main-Thread Safe GitHub Auth**: Asynchronous background token warming (`warmCache`) and instant cache lookups (`cachedToken`) prevent UI freezing when resolving credentials.
- **WebKit Tab Power Management**: Auto-pauses and resumes in-flight web tab loads when browser panels are hidden or restored.

## [1.1.15] - 2026-10-31

Ensembyte 1.1.15 introduces independent floating HUD panels for Artifacts and Todos, per-thread WebKit browser isolation with smart chat link interception, and streamlined window chrome in Ensembyte-swift for macOS.

### macOS Updates (`Ensembyte-swift/`)
- **Independent Floating HUD Panels (`ArtifactPanel`, `TodoPanel`)**: Split inspection into two dedicated, draggable HUD windows with collision avoidance, dock-snapping, and automatic boundary clamping.
- **Dedicated Artifact Floating Panel**: Floating inspector for generated files, syntax-highlighted code diff hunks, Markdown documentation, and image previews.
- **Dedicated Todo Floating Panel**: Floating interactive checklist tracking live `.todos` tasks in real time with quick completion toggles.
- **Per-Thread WebKit Browser Isolation**: Tab sessions and browser visibility are scoped per thread, preserving browsing contexts and eliminating cross-thread tab leakage.
- **Direct Markdown Link Routing**: Links clicked in agent turns route directly into the docked in-app WebKit browser.
- **Streamlined Top Chrome Layout**: Removed redundant top veil overlay constraints for smoother scrolling and cleaner visual layering.

## [1.1.14] - 2026-10-30

Ensembyte 1.1.14 brings three flexible thread working modes (Single agent, Heads in panel, and Heads in thread), interactive docked thread task and artifact panels, and header overflow layout resilience to Ensembyte-swift for macOS.

### macOS Updates (`Ensembyte-swift/`)
- **Thread Working Modes (`WorkingMode`, `singleAgentMode`)**: Select between Single agent (solo execution with no secondary heads or panels), Heads in panel (parallel worker heads docked beside the thread), or Heads in thread (nested child threads in the sidebar).
- **Single-Agent Solo Policy**: Automatic prompt enforcement instructing models to do all work in-thread without generating delegation blocks or requesting heads.
- **Docked Tasks & Artifacts Section (`ThreadTaskSection`)**: Bottom collapsible sheet featuring live **Todos** checklist tracking and a rich **Artifacts** tab with syntax-colored diff hunks, markdown rendering, and image previewing.
- **Header Panels Menu**: Fast capsule menu in the chat chrome to toggle between Todos and Artifacts views.
- **Header Layout Resilience**: Elastic spacing between thread titles and right-hand action capsules to prevent buttons from overflowing off-screen on narrow window sizes.
- **Provider Solo Mode Integration**: Propagates solo mode status directly into ACP, Codex, Command Code, and OpenAI-compatible provider sessions.

## [1.1.13] - 2026-10-30

Ensembyte 1.1.13 introduces a native embedded web browser with multi-tab browsing, live timeline artifact cards across all provider sessions, flexible Hydra head workspaces, and comprehensive browser keyboard shortcuts in Ensembyte-swift for macOS.

### macOS Updates (`Ensembyte-swift/`)
- **Native In-App Web Browser (`BrowserCoordinator`, `BrowserSectionView`, `BrowserStore`)**: Full-bleed web browser column beside conversation threads powered by WebKit (`WKWebView`), featuring multi-tab strip controls, live tab switching, and custom glass theme styling.
- **Live Artifact Cards Across Providers**: Real-time carding for files produced or edited during a turn across ACP, Codex, Command Code, and OpenAI-compatible provider sessions, dynamically updated in place with syntax-tailored code and markdown previews.
- **Address Bar & Normalization (`BrowserURLPolicy`)**: Address input with automatic scheme normalization (`http://` for local loopback development servers such as `localhost:3000`, `https://` for external web domains) and inline address validation.
- **Chat Link Routing**: Markdown web links clicked within conversation turns seamlessly open directly inside the in-app browser without leaving the workspace.
- **Browser Keyboard Shortcuts (`AppShortcut.Section.browser`)**: Added dedicated browser hotkeys (`⇧⌘B` to toggle browser, `⌘L` to focus address bar, `⌘T` for new tab, `⇧⌘W` to close tab, `⌘[` / `⌘]` for history, and `⇧⌘R` to reload).
- **Flexible Hydra Head Workspaces**: Option to run parallel Hydra heads either directly in the chat timeline or in a floating workspace panel.
- **Address & URL Security Hardening**: Strict URL scheme policy blocking embedded credentials, invalid escape sequences, and unsupported schemes to prevent link exploits.

## [1.1.12] - 2026-10-27

Ensembyte 1.1.12 introduces non-interrupting composer follow-up queueing and session launch queue restoration in Ensembyte-swift for macOS, alongside interactive Pull Request review workspaces, native two-way Voice Mode with 3D fluid Thinking Orbs, LaTeX math typesetting, and Mermaid diagram caching in Ensembyte-rust.

### macOS Updates (`Ensembyte-swift/`)
- **Composer Follow-up Queueing**: Pressing Return while the lead agent is actively running now queues follow-up prompts into the execution pipeline without interrupting the turn. Stopping the agent remains dedicated to the Stop button and `Esc` key.
- **Queue Launch Recovery**: Follow-up prompt queues restored from disk at application startup automatically flush and begin execution on an idle lead agent, even across interrupted or aborted previous sessions.
- **Queue Fault Tolerance**: Handled error-recovery edges so queued follow-up prompts continue draining cleanly after non-interrupted failed turns rather than stalling in the queue.
- **Opt-in Hydra Queue Defaults**: Refined `hydraQueueHeads` default configuration (`false`) for direct and predictable turn execution.
- **Attribution & Documentation Cleanup**: Cleaned up upstream attribution, license notices, and comments across 3D Orb, Voice Controller, Stream Veil, and Settings.

### Cross-Platform & Engine Updates (`Ensembyte-rust/`)
- **Interactive Pull Request Workspace (`crates/ui`)**: Added full GitHub Pull Request inspection surface with side-by-side split diffs, code review commenting, PR destination switching, draft status detection, and shell handoff flows.
- **Native Two-Way Voice Mode & Stage (`crates/voice`, `crates/voice-media`, `crates/voice-session`)**: Low-latency voice interaction pipeline with WebRTC SDP audio streaming, live transcript captioning, and voice stage visualizer.
- **GPU-Accelerated Thinking Shader Orb (`crates/orb`, `crates/ui/src/orb`)**: 3D fluid multi-gradient shader orb reacting dynamically to speaking, listening, and model reasoning phases in GPUI.
- **LaTeX Math Rendering Engine (`crates/zatex`, `ui/src/markdown/math.rs`)**: High-performance mathematical equation parsing and KaTeX-compatible rendering in markdown chat turns.
- **Mermaid Diagram Acceleration & Caching (`ui/src/markdown/mermaid_cache.rs`)**: Persistent caching layer for fast rendering of Mermaid flowcharts, sequence diagrams, and state diagrams.
- **Worktree Management & Cloud/Billing Settings**: Native Git worktree isolation controls, session branching, and WorkOS cloud sync account management views.
- **Notification Subsystem (`crates/notify`) & System Sound Cues**: Cross-platform desktop notifications and bundled audio cues (`voice-start.wav`, `voice-end.wav`).

## [1.1.11] - 2026-10-26

Ensembyte 1.1.11 introduces comprehensive security and IPC hardening, unconditional workspace secret filtering, diff synchronization repair throttling, native Swift unit testing infrastructure (`EnsembyteCoreTests`), and automated CI cargo-deny policy enforcement.

### Security & Engine Updates (`Ensembyte-rust/`)
- **Workspace Secret Denylist & Path Protection**: Added unconditional path filtering for `.env`, `.env.*`, `*.pem`, `id_*`, `credentials`, `*.key`, `*.p12`, and keystores across reads, writes, mutations, directory listings, and searches.
- **Diff Sync Secret Leak Prevention**: Untracked patch captures in the engine now strictly filter denylisted secret files, ensuring secrets and credentials are never captured or broadcast across synced peers.
- **Diff Sync Repair Throttling**: Throttled full-tree git diff re-captures with a 60-second minimum interval (`REPAIR_MIN_INTERVAL`) and genuine filesystem watch event triggers, eliminating unnecessary CPU and disk I/O on quiet checkouts.
- **PTY Session Reaper TTL**: Exited terminal shells and inactive replay buffers are reliably reaped following TTL expiration to free system resources.
- **CI Cargo Deny Audit**: Added `cargo-deny` checks to CI workflows for automated advisory and license verification; pruned experimental `crates/mobile` from default workspace targets.

### macOS Updates (`Ensembyte-swift/`)
- **Native Unit Test Suite (`EnsembyteCoreTests`)**: Added full unit test target and test cases covering core framing, thread continuation, JSON representation, and ISO8601 formatting.
- **StdioFramer Memory Leak Prevention**: Reset internal framing buffer and state on oversized frame errors (`failTooLarge`) to prevent unbounded memory retention.
- **Deep-Dive Audit & MCP Plan**: Added comprehensive codebase audit roadmap (`docs/deep-dive-improvement-plan.md`) and cross-client user MCP architecture plan (`Ensembyte-rust/docs/mcp-plan.md`).

## [1.1.10] - 2026-10-23

Ensembyte 1.1.10 brings resilient Hydra head spawning across all LLM providers, explicit user spawn intent detection, and a built-in `/hydra` slash command with direct task dispatch.

### macOS Updates (`Ensembyte-swift/`)
- **Resilient Hydra Head Spawning**: Resolved an issue where Claude Code and CLI sessions bypassed the delegation block with inline tool commands; injected clear delegation schemas and anti-inline tool instructions directly at the user-turn boundary.
- **Permissive Block Parser**: Enhanced `HydraDelegationStream` to dynamically resolve keys (`instructions`, `brief`, `description`, `title`, etc.) and tolerate language tag variations in fenced blocks (`hydra json`, `hydra:json`).
- **Slash Command & Direct Dispatch**: Added `/hydra` command autocompletion to the composer, allowing users to toggle Hydra or immediately dispatch background heads with `/hydra <task>`.
- **Explicit Spawn Recognition**: Automatically identifies delegation keywords (e.g. "spawn hydra", "spawn heads") and guides the model to delegate immediately without inline tool loops.

## [1.1.9] - 2026-10-17

Ensembyte 1.1.9 delivers native WorkOS AuthKit cloud sync integration across desktop clients, custom loopback OAuth callback routing, refreshed high-resolution brand assets, and interactive test reporting with AI assistance.

### Cross-Platform & Rust Updates (`Ensembyte-rust/`)
- **WorkOS AuthKit & User Sync Integration**: Native WorkOS AuthKit integration replacing legacy third-party endpoints with loopback OAuth callbacks (`http://127.0.0.1:27641/callback`) and dynamic authentication endpoints (`https://ensembyte.vercel.app`).
- **High-Resolution Vector Branding**: Upgraded `dist/ensembyte.svg` with embedded 1024×1024 high-resolution brand mark.
- **Thinking Shader Orb & Test Results**: Added animated thinking shader orb with multi-gradient rotating states, dynamic reasoning tier indicators, and interactive test results runner.

## [1.1.8] - 2026-10-17

Ensembyte 1.1.8 introduces an interactive Pro Diff Review system with unified/split views, word-level diff highlights, and inline feedback directly in chat, alongside intelligent auto-scrolling for active chat threads.

### macOS Updates (`Ensembyte-swift/`)
- **Interactive Pro Diff Review**: Complete native implementation of side-by-side split diff review with synced scrolling, intra-line word/token-level diff highlighting, inline commenting on diff lines, and file action cards (`Accept` / `Revert`).
- **Chat Thread Auto-Scroll**: Added smart bottom-following auto-scroll for streaming tokens, reasoning blocks, and tool executions with intelligent user scroll detection.
- **Diff Cache Management**: Real-time diff cache invalidation on file revert and expanded popover viewport (`780×580`).

## [1.1.7] - 2026-10-17

Ensembyte 1.1.7 brings integrated GitHub repository cloning directly from the welcome screen, sidebar, and menu bar, window zoom keyboard shortcuts for full-app scaling, and upgraded multi-architecture release pipelines for macOS (Apple Silicon and Intel).

### macOS Updates (`Ensembyte-swift/`)
- **GitHub Repository Cloning Integration**: Added direct "Clone from GitHub" button on the Welcome screen, quick contextual popover on the sidebar "Add project" button, and `File › Clone from GitHub…` menu command.
- **Command Palette Action**: Searchable "Clone from GitHub" command added to the Command Palette (`⌘K`).
- **AppZoom Window Menu Shortcuts**: Native `⌘+` (Zoom In), `⌘-` (Zoom Out), and `⌘0` (Actual Size) keyboard shortcuts in the Window menu.
- **Multi-Architecture Release Support**: Automated release packaging for single-architecture Apple Silicon (`arm64`) and Intel (`x86_64`) disk images.

## [1.1.6] - 2026-10-16

Ensembyte 1.1.6 introduces a full redesign of the Prompt Input controls and AI Reasoning interface, delivering an elevated effort slider with live tier gradients, pearl-white slider puck, and animated thinking shader orbs with live duration tracking.

### macOS Updates (`Ensembyte-swift/`)
- **Precision Effort Slider**: 28pt rectangular rounded track (`h-7`) with pearl-white elevated puck, drop shadow, center grip notch, and dynamic electric aura glow at Max effort.
- **Dynamic Tier Gradients**: Distinct refined palettes for Low (zinc/gray), Medium (sky blue), High (indigo), Extra High (violet), and Max (electric cyan/violet/fuchsia).
- **Extended Thinking Integration**: Added extended thinking toggle directly within the composer effort slider card.
- **Thinking Shader Orb & Live Timer**: Integrated rotating multi-gradient shader orb during reasoning, live counting timer pill ("Thinking…"), and auto-collapsing summary badge ("Thought for 12s") with expandable trail.
- **UI Alignment Refinements**: Clean vertical spacing between track and "Recommended" indicator marker, smooth light sheen wave, and edge-to-edge gradient coverage.

## [1.1.5] - 2026-10-12

Ensembyte 1.1.5 delivers critical Voice Mode ChatGPT account token refresh stability on macOS, alongside comprehensive Linux and Windows engine upgrades including native WebView2 embedded browser support, path traversal security, and 5-button mouse route navigation.

### macOS Updates (`Ensembyte-swift/`)
- **Voice Token Refresh**: Fixed voice eligibility probing by refreshing tokens on `account/read` (`refreshToken: true`). Prevents premature session timeouts and spurious `chatgptRequired` rejections when starting Voice Mode sessions.
- **Codex Voice Host Stability**: Hardened realtime connection establishment and voice catalog listing across long-running background sessions.

### Windows & Linux Updates (`Ensembyte-rust/`)
- **Native Embedded WebView2 Browser**: Added full Windows WebView2 in-app browser implementation with sanitized IPC and navigation surfaces.
- **Windows Drive & Network Path Support**: Added support for Windows drive letters (`D:\`), extended paths (`\\?\D:\`), and UNC network shares with case-insensitive root handling.
- **UNC / SMB Security**: Protected against Windows NTLM credential leaks and path traversal attacks via lexical path component jailing prior to filesystem calls.
- **5-Button Mouse Navigation**: Added Mouse 4 and Mouse 5 back/forward route history walking across desktop shell and embedded browser canvases.
- **Engine Performance**: Bounded MCP bridge runtime to 2 worker threads, offloaded chunk disk reads to `spawn_blocking`, and implemented periodic glibc malloc trimming on Linux.

## [1.1.4] - 2026-10-11

Ensembyte 1.1.4 is a major feature update delivering interactive Voice Mode with 3D fluid Orb visualization, a redesigned dynamic model picker with provider rails and mid-session switching, GitHub integration, multi-account management, automated CLI updates, system-wide zoom, and custom terminal typography.

### New Features & Capabilities
- **Interactive Voice Mode & 3D Fluid Orb** (`Ensembyte-swift/`):
  - Converse naturally using full two-way voice mode backed by `LocalDictationEngine` and real-time audio playback.
  - Interactive shader-driven 3D fluid Orb visualizer reacting dynamically to speaking, listening, and agent thinking states.
  - Hands-free composer voice dictation directly from the prompt input.
- **Redesigned Dynamic Model Picker** (`Ensembyte-swift/`):
  - Split-view layout featuring a vertical provider rail with tile highlight and active provider model counts in the header.
  - Real-time search across all installed providers and models.
  - Unlocked mid-session model and provider switching with seamless turn re-routing without session restart.
- **Multi-Account & Provider Management** (`Ensembyte-swift/`):
  - Multi-account switching per provider directly in Settings and the Usage pane.
  - Integrated CLI update checker and manager ensuring background agent binaries stay synchronized.
  - Native support for OMP provider sessions, plan limits, and usage tracking.
- **GitHub Integration & Repository Cloning** (`Ensembyte-swift/`):
  - Secure GitHub device authorization with macOS Keychain token storage.
  - In-app repository clone panel and workspace initialization.
- **Timeline, Stream & UI Enhancements** (`Ensembyte-swift/`):
  - Activity tree view providing hierarchical inspection of tool calls, command executions, and nested agent actions.
  - AppZoom scaling across all application windows.
  - Customizable terminal font selection and line heights.
  - 120 FPS timeline scrolling, stream mending, and hover preview cards.

## [1.1.3] - 2026-10-11

Ensembyte 1.1.3 brings updated welcome tour artwork and liquid glass UI rendering refinements.

### Refinements
- **Refreshed welcome tour artwork** (`Ensembyte-swift/`): Updated in-app tour walkthrough visuals across all 8 onboarding scenes with crisp, high-resolution native macOS retina assets.
- **Liquid glass & theme refinements** (`Ensembyte-swift/`, `website/`): Cleaned frosted glass rendering across theme previews and app chrome surfaces.

## [1.1.2] - 2026-10-08

Ensembyte 1.1.2 delivers major stability and performance enhancements across file tree watching, child process management, background task synchronization with Claude, and multi-chat git isolation.

### Bug fixes & Performance
- **WorkingTreeWatch freeze fix** (`Ensembyte-swift/`): Resolved a critical deadlock in file-tree watching where concurrent callers looped without suspending, eliminating intermittent app beachballs and UI freezes during agent file edits.
- **Process tree & memory management** (`Ensembyte-swift/`): Implemented recursive process-tree tracking via kernel APIs (`proc_pidinfo`, `proc_listchildpids`) ensuring child and grandchild agent processes cleanly terminate on cancellation without leaking memory or leaving orphan zombies. Added 32MB input queue and 256MB backlog safety limits.
- **Claude background task sync** (`Ensembyte-swift/`): Fixed unprompted turn synchronization when Claude Code completes background commands, and added real-time "Waiting on a background task" mini spinner indicators to the sidebar.
- **Hydra multi-chat isolation** (`Ensembyte-swift/`): Added spent-branch tracking and dedicated ref namespaces (`refs/ensembyte/sent/`, `refs/ensembyte/merged/`) to prevent cross-chat write claiming and race conditions when multiple chat threads operate concurrently.
- **Offline Antigravity guard** (`Ensembyte-swift/`): Added network reachability checks to guard headless usage queries when offline, preventing unexpected browser sign-in popups.

## [1.1.1] - 2026-10-07

Ensembyte 1.1.1 updates the default working line style to a clean line, improves Hydra thread-mode status indicators and animations, and introduces dynamic platform adaptation on the website.

### New features
- **Working line default** (`Ensembyte-swift/`): Changed the default working line style in Conversation settings to a clean line ("Line") instead of "Card".
- **Hydra thread-mode indicators** (`Ensembyte-swift/`): Live rotating working vocabulary ticker, animated mini thinking spinners, persona glyphs, and smooth spring physics transitions for child heads in the sidebar.
- **Dynamic platform landing page** (`website/`): Website now automatically detects the user's operating system (macOS, Windows, Linux) and dynamically updates platform highlights, hero text, and call-to-actions.

### Bug fixes
- Stabilized Swift CodeQL build workflow and updated codeql-action to v4.
- Resolved Rust clippy warnings and restored backward-compatible environment variable fallbacks.

## [1.1.0] - 2026-10-06

Ensembyte 1.1.0 introduces Hydra Thread View to the sidebar and live status glyphs for child heads.

### New features
- **Hydra Thread View** (`Ensembyte-swift/`): Hydra heads can now run in a new dedicated thread on the sidebar instead of a floating panel. Right-click any lead thread with Hydra enabled and choose "Switch to Thread View" to migrate heads into individual sidebar rows with full status glyphs. Switch back to floating panel mode anytime from the same menu.
- **Head row status** (`Ensembyte-swift/`): Each Hydra head now shows its live status glyph (thinking, done, error) directly in its sidebar row, matching the floating panel indicator.

### Bug fixes
- Fixed sidebar layout for threads with many Hydra heads in thread mode.

## [1.0.1] - 2026-10-04

### Fixed
- **Ensembyte for macOS** (`Ensembyte-swift/`): Fixed installer DMG background styling and wordmark.

## [1.0.0] - 2026-10-03

### Added
- Initial unified release of Ensembyte.
- **Ensembyte for macOS** (`Ensembyte-swift/`) — native Swift 6 / SwiftUI app for
  Apple silicon on macOS 26+: multi-agent orchestration (Codex, Claude, Cursor,
  OpenCode, Grok, DeepSeek, Meta, Antigravity, and more), thread isolation in
  git worktrees, integrated terminal, turn-by-turn diff viewer, command palette,
  26 tinted-glass themes, and full MCP support.
- **Ensembyte Desktop** (`Ensembyte-rust/`) — native Rust + GPUI app for Linux
  and Windows: local-first session store, optional multi-device sync, real-time
  Markdown editor with live preview and syntax highlighting, built-in terminal,
  multi-agent harness, and Model Context Protocol (MCP) server integration.
- Unified documentation: umbrella `README.md`, `LICENSE`, `THIRD_PARTY_NOTICES.md`,
  `TRADEMARK.md`, `CODE_OF_CONDUCT.md`, `CONTRIBUTING.md`, `SECURITY.md`, and
  `CHANGELOG.md` in this directory.

---

Ensembyte uses [semantic versioning](https://semver.org/).
