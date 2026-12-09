# Changelog

All notable changes to Ensembyte for macOS are documented here, newest first. The format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/); versions are the release tags without the `v`.

## [1.1.24] - 2026-12-09

### Multi-Account Switching & Manual Continuation
- **Seamless Manual & Automatic Account Failover (`AutoContinue`, `ThreadRuntime`, `UsageAccountSwitcher`, `LimitHandoffActions`, `ComposerView`)**: Prevents pre-send warmups from locking blank threads before first turn, adds one-click **Continue on…** / **Switch & continue on…** actions in notices, composer banner, and Usage popover, and hands off stopped threads (with attached files and follow-up text preserved) when you manually switch accounts and send.

### Bug Fixes & Isolation
- **Workspace Credit Depletion & Idle Hydra Unblock (`CodexSession`, `ClaudeSession`, `ACPSession`, `UsageLimitSignal`, `AutoContinue`)**: Detects backend `limitReached` (`ordinaryUsageAllowed = false`, `rateLimitReachedType`, `spendControlReached`), workspace quota signals, and ACP/Claude limit closures, stops treating idle finished Hydra heads with unmerged files as blockers to auto-switch, and carries inherited landed files safely across handoffs without sibling lock contention or false `alreadyDirty` flags.
- **Shell Auth Override Isolation (`ProviderAccountStore`)**: Strips conflicting shell environment overrides (`ANTHROPIC_AUTH_TOKEN`, `ANTHROPIC_API_KEY`, `ANTHROPIC_BASE_URL`, `CLAUDE_CODE_OAUTH_TOKEN`, `OPENAI_API_KEY`, `CODEX_API_KEY`, `OPENAI_BASE_URL`) from isolated non-default profiles while keeping default shell environments intact.

### Security, Concurrency & Picker Hardening
- **Reentrancy Locks, Scoped Redirects & Picker Hygiene (`AutoContinue`, `ProviderRegistry+Accounts`, `ThreadRuntime`, `TimelineRows`)**: Serializes concurrent handoffs across source threads and providers, enforces fail-closed Codex principal verification and normalized email deduplication across manual and UI paths, scopes manual redirects with monotonic selection generations (`lastManualSelection`) so other projects are never hijacked, syncs cooldown/failed-read/exhausted filtering across pickers, and scans only the latest failed turn in reverse for `.error`/`.warning` limit CTAs.

## [1.1.23] - 2026-12-06

### Software Updates & Verification
- **Dual-Mode Verified In-App Updater (`UpdateChecker`, `AppUpdater`, `ReleaseManifestVerifier`, `ReleaseUpdatePipeline`, `AboutUpdateViews`)**: Restores inline **Update & restart** for standard GitHub releases by verifying server-published SHA-256 `digest`, exact byte length, HTTPS GitHub release URLs, and anti-rollback version floors while preserving priority for Ed25519 `.manifest.json`/`.manifest.sig` sidecars when published.
- **Signature, Key Continuity & Live Refresh Hardening (`AppUpdater`, `UpdateChecker`)**: Re-fetches release metadata directly from GitHub before digest install, prioritizes `Ensembyte-<version>-<arch>.dmg` over generic names, merges fuller `/releases/latest` asset lists, enforces strict nested `codesign` validation without legacy identifiers, prevents Developer ID downgrades, and validates `ReleaseSigningPublicKey.txt` pin continuity.

## [1.1.22] - 2026-12-06

### Multi-Account & Continuation
- **Opt-In Automatic Account Failover (`AppSettings`, `SettingsView`, `AutoContinue`, `ThreadRuntime`)**: Added opt-in `"Auto-switch account on usage limit"` handling that automatically selects an unvisited signed-in account with headroom, binds a sanitized handoff thread, preserves queued follow-ups, and resumes execution seamlessly—falling back to same-account wait or manual notice when exhausted.

### Security, Reliability & Concurrency
- **Anti-Loop Guards & Principal Verification (`AutoSwitchPolicy`, `AccountCooldownTracker`, `ProviderRegistry+Accounts`)**: Enforces a 4-hop cap, persistent deduplicated `visitedAccountIDs`, quota freshness and probe-failure validation, normalized email and `ProviderAccountPrincipal` deduplication, and wake/restart verification of destination account health before auto-start.
- **Burst Failover Spread & Secret Redaction (`AutoContinue`, `ThreadRuntime`, `AppModel`, `ContinuationCheckpoint`)**: Linearizes concurrent sweeps with in-flight slot reservations to spread multi-thread failovers evenly, prevents follow-ups or Hydra leads with active children from misrouting, avoids background selection hijacking, hardens key/AWS/database-URL sanitization with pre-compiled regexes, and canonicalizes shared worktree checks on deletion.

## [1.1.21] - 2026-12-06

### Code & Search
- Native IDE Syntax Highlighting, Symbol Outline & Local LSP (`IDESyntaxHighlighter`, `IDECodeAnalyzer`, `LanguageServerClient`): Incremental syntax highlighting, outlines, workspace-scoped UTF-16 LSP diagnostics/definitions, and single-edit completion previews.
- Full-Text Conversation Search & Paged Command Palette (`ConversationSearchView`, `CommandPalette`): Private SQLite search over redacted transcripts and artifacts, Page Up/Down pagination, stable selected identity, and keyboard focus restoration.

### Reliability, Performance & Security
- Interrupted Turn & Hydra Goal Recovery (`HydraGoalJournal`, `HydraMissionControlSnapshot`, `IDEEditorStore`): Reconciles interrupted runs on startup/wake, authorizes Mission Control worktree reveals, and preserves dirty IDE conflict backups.
- Transcript Memory & Scroll Stream Pacing (`TimelineBlockCache`, `TimelineMinimap`, `RuntimeStreamPacing`, `ThreadRuntime`): Viewport-indexed anchors, `Canvas` minimap rendering, idle transcript eviction, and scroll-aware flushing with teardown/save delta preservation.
- Process Ownership & Bounded Streams (`StdioProcess`, `Shell`, `MCPWire`, `OpenAICompatibleSession`): Fingerprinted launch-bound `OwnershipRecord` process-tree reaping and `SSELineBuffer` / HTTP error / tool accumulator bounds.

### macOS Polish & Release Verification
- Accessibility & Window Restoration (`AppModel`, `AppDelegate`, `EnsembyteApp`, `UpdateChecker`, `DiffInspector`, `ComposerView`, `TerminalPanel`, `SettingsView`): Non-mutating thread restoration, MenuBar VoiceOver status labels, Reduce Motion support, and focus restoration.
- Release Bundle Gate (`check_swift_release_bundle.py`, `package_dmg.sh`): Pre-packaging thin-`arm64` Mach-O, symlink-free containment, pinned key/notice, and strict signature verification.

## [1.1.20] - 2026-11-14

### Multi-Agent & Turn Budgeting
- Accurate Dual-Clock Stop Reason Attribution (`AppModel+Hydra.swift`, `ThreadRuntime.swift`, `Hydra.swift`): Head cards and persisted history now explicitly distinguish whether a head was stopped by watchdog stall or by turn budget exhaustion (`HydraBudget.stoppedNote`), eliminating misleading activity labels and ensuring clear diagnosis in multi-agent runs.
- Capture Run Isolation (`AppModel+Hydra.swift`): Prohibits launching real Hydra heads during automated tour and capture runs (`CaptureRun.isEnabled`), writing an inline timeline note instead so work stays in-thread without spawning worktrees or mutating capture storage.
- Unified Quiescence Core (`ThreadRuntime.swift`): Consolidated dispersed idle, revert, prompt-queue, and Hydra batch checks into a single canonical `isQuiescent` property used across history archiving, merge readiness, and auto-continuation.

### Git & Working Tree
- Working Tree Inode Rewrite Detection (`WorkingTreeWatch.swift`): Extended `IndexStamp` to track volume file-identifiers (`inode` via `.fileIdentifierKey`), detecting Git index file rewrites even when file size and mtime are identical.
- Mid-Walk Double-Generation Check (`WorkingTreeWatch.swift`): Verifies settled generation before and after tree walks, discarding stale snapshots if background Git operations land during the walk, backed by bounded single-retry fallback.

### Providers & Reliability
- Crash Approval Drainage & Session Teardown (`ACPSession.swift`, `ClaudeSession.swift`, `CodexSession.swift`): Automatically resolves stranded tool approvals, drops orphaned permission requests, fails running turns with `.failed` status, and reconciles archive confirmation on unexpected provider disconnects.
- Generation-Guarded Credits Polling (`ProviderRegistry.swift`, `ProviderRegistry+Accounts.swift`, `ProviderRegistry+CLIUpdates.swift`): Guarded provider credit balance and account queries with generation sequences and a 25-second watchdog timer, preventing slow out-of-order balance fetches from overwriting newer post-spend balances.
- IDE Empty State Polish (`IDESectionView.swift`): Added empty workspace placeholder with project-opening controls when no directory is open, improved tab selection indicators, and refined diff drawer toggling.

## [1.1.19] - 2026-11-13

### New features
- IDE Mode (`Ensembyte/App/Views/IDE/`, `Ensembyte/Services/IDE/`): A third 'IDE' column beside the chat — filterable file tree with per-type icons, editable code view with unsaved markers and Cmd-S save, and a working-tree Changes tab with live diffs, a total +N / -M summary, and a language/line-count status bar.
- Terminal Tab in the IDE Pane (`IDESectionView+Terminal.swift`): The thread's own shell hosted beside the code, shared with the chat's bottom terminal, with a Restart control and an exited-shell placeholder.
- Pane State Persistence (`IDEEditorStore+Persistence.swift`): Open files, selection and dirty flags persist under Application Support across relaunch.

### Bug fixes
- Fable 5.1-to-5.2 Model Picker Consolidation (`ProviderRegistry.swift`, `CommandCodeAPI.swift`): The seeded Fable row and the live CLI catalog now fold into one Fable 5.2 entry; old `claude-fable-5-1` ids (threads, captures, Command Code tables) resolve to 5.2 through an alias.
- Cookbook & Capture Copy Updated to Fable 5.2 (`HydraCookbook.swift`): Hydra cookbook recipes and tour captures now name Fable 5.2 instead of 5.1.

## [1.1.18] - 2026-11-12

### Security & Identity
- Ensembyte[bot] Commit Attribution & Identity (`CommitCredit.swift`, `GitHubAppIdentity.swift`, `Shell.swift`): Fixed `ensembyte[bot]` user ID (`352044576`), updated App client ID (`Iv23lip8dk91VWKI1t22`), and installed `git-hooks` wrappers via `core.hooksPath` that run repository hooks first and append `Co-authored-by` trailers on agent commits.
- Per-Installation Bot Token Store & Keychain Override (`GitHubAppAuth.swift`, `GitHubSettingsSection.swift`): Switched installation token caching to per-installation `[Int: BotTokenCache]` storage, separated `humanOverlay` from `botOverlay`, and added an App Private Key Keychain override field in Settings.
- Plaintext Credential Fallback Removal (`AppSettings.swift`, `GitHubAuth.swift`): Dropped all `UserDefaults` plaintext fallbacks for API keys and GitHub tokens on Keychain refusal (`keychainUnavailable` state), tightened `gh` CLI cache TTL to 60s, and added 401 auth cache invalidation.
- MCP & OAuth Hardening (`MCPOAuth.swift`, `MCPProxy.swift`): Added proactive `TokenDecision` refresh when `expires_at` is omitted alongside a `refresh_token`, and capped non-SSE upstream `MCPProxy` response bodies at 32 MiB (`bodyLimit`).

### Architecture & Reliability
- Provider Stability & Concurrency (`ZaiAPI.swift`, `PlanLimits.swift`, `ProviderRegistry.swift`, `CopilotSession.swift`): Replaced fixed reset sleep with bounded `confirmReset` polling and `.pending` state, added `limitsReadGeneration` watchdog guards against stale limit writes, and bounded `CopilotSession` shutdown teardown to 2 seconds.
- Per-Directory Git Status LRU & Panel Reorder (`ChatView.swift`, `ReorderLayout.swift`): Isolated git status reads, in-flight coalescing, 32-entry LRU caching, and activity tracking per directory; extracted pure `ReorderLayout` math and cached `PanelScene.autoPoppedIDs`.
- Code Hygiene & Core Tests (`EnsembyteCoreTests`): Removed unused view/helper types (`DragHandle`, `HydraRunMetricsView`, `HydraDelegationBlock`, `OpenAICompatibleAPI`, `CopyCommandButton`, `AppZoomModifier`, `OrbTheme`, `latestTodos`) and added `CommitCreditTests`, `GitHubBotTokenCacheTests`, `MCPOAuthTests`, `ReorderLayoutTests`, and `ZaiResetConfirmTests`.

## [1.1.17] - 2026-11-04

### New features
- Ensembyte[bot] GitHub App Native Authentication: Direct RS256 JWT signing via Security framework (`.rsaSignatureMessagePKCS1v15SHA256`) and dynamic installation access token minting without external dependencies.
- Dedicated GitHub Connection Management: Settings UI sheets (`GitHubConnectView`, `GitHubSettingsSection`) to inspect App installation IDs, grant repository permissions, and test token validity.
- Direct Artifacts HUD Toggle: Chat chrome capsule button upgraded to direct **Artifacts** toggle with checklist symbol and smooth sliding drawer animation.

### Architecture & Performance
- Terminal Fixed-Pitch Grid Monospace Validation: Added `picked.isFixedPitch` monospace checks in `TerminalFont` to prevent proportional fonts from breaking SwiftTerm's character grid geometry.
- OpenCode Credential Matching Isolation: Hardened provider registry token matching to target exact `"opencode"` credentials, avoiding accidental capture of OpenCode Go tokens.

## [1.1.16] - 2026-11-01

### New features
- Interactive Timeline Tasks (`TodoCard`): Upgraded timeline checklist with dynamic progress calculation, elapsed execution time counter, and live in-flight agent tool tracking.
- Intelligent Task Folding & State Retention: Automatically folds completed steps past 6 items to keep active work in focus, preserving expanded row states during live list rewrites.
- Hydra Multi-Agent Activity Overviews (`HydraActivityGroup`): High-efficiency grouped view of lead threads and active subagent heads with automatic status sorting.
- High-DPI Glyph Caching (`GlyphCache`): Unified multi-scale caching for template and tinted dragon head glyphs across Markdown and AppKit link paragraphs.

### Architecture & Performance
- Async Non-Blocking Storage: Deserializes thread documents, turn records, and continuations on background queues (`readDocument`, `readRecentDocument`, `readTurns`), eliminating MainActor UI freezes.
- Strict Layered Attachment Bridge: Moved composer attachment bindings to `Storage+Attachments.swift` in the App layer to enforce one-way architecture boundaries.
- Boundary-Safe Git Patch Truncation: Diff patches truncate strictly at top-level file boundaries (`diff --git `), preventing malformed hunk generation.
- Background GitHub Token Warming: Main-thread safe authentication cache lookups with asynchronous background token resolution (`warmCache`, `cachedToken`).
- WebKit Tab Power Management: Auto-pauses and resumes in-flight web tab loads when browser panels are hidden or restored.

## [1.1.15] - 2026-10-31

### New features
- Floating HUD Panels (Independent Artifacts & Todos): Split task and artifact inspection into two independent, drag-and-dock HUD windows with automatic scene collision avoidance and window clamping.
- Artifact Floating Panel (`ArtifactPanel`): Draggable inspector for generated files, diffs, Markdown docs, and image outputs.
- Todo Floating Panel (`TodoPanel`): Draggable interactive checklist displaying live `.todos` tasks with quick checkboxes and status indicators.
- Per-Thread WebKit Browser Isolation: Browser visibility and multi-tab state are now scoped per thread; switching threads preserves or discards tabs cleanly without cross-thread contamination.
- Direct Markdown Link Interception: Web and localhost links in agent responses open directly in the active thread's browser section.

### Refinements
- Streamlined Top Chrome Hierarchy: Removed redundant top veil overlay constraints to improve scroll rendering and eliminate visual stacking artifacts.
- Responsive Panel Clamping: Free-floating HUD panels dynamically re-clamp to visible window boundaries on resize.

## [1.1.14] - 2026-10-30

### New features
- Thread Working Modes (Single Agent, Heads in Panel, Heads in Thread): Support three working modes per thread: single agent (solo work without secondary heads), heads in floating panel, or heads nested as child threads in the sidebar.
- Single-Agent Solo Mode: Enforces direct in-thread work with strict solo prompts instructing the model not to open hydra delegation blocks.
- Thread Tasks & Artifacts Section (`ThreadTaskSection`): Bottom collapsible sheet with dedicated Todos (interactive checklist) and Artifacts (syntax-highlighted code diff hunks, markdown, and image previews) tabs.
- Chat Header Panels Menu: Added a Panels capsule menu in the conversation header to quickly toggle between Todos and Artifacts.

### Bug fixes
- Header Title Overflow: Added an elastic spacer between thread titles and right-hand action capsules, ensuring long branch and thread titles truncate cleanly with an ellipsis without pushing buttons off-screen.

### Refinements
- Provider Solo Flag Propagation: Passes the solo thread mode flag directly into ACP, Codex, Command Code, and OpenAI-compatible provider sessions.
- Settings Working Mode Card: Visual picker in Hydra Settings to easily view and configure the active thread's working mode.

## [1.1.13] - 2026-10-30

### New features
- Native In-App Web Browser: Integrated a full-bleed web browser column beside the conversation thread powered by Apple's `WebKit` (`WKWebView`), featuring multi-tab management, tab switching, and custom glass theme styling.
- Live Artifact Cards Across Providers: Dynamically streams newly written or modified files as interactive preview cards directly in the timeline across ACP, Codex, Command Code, and OpenAI-compatible provider sessions.
- In-Turn Artifact Upsert: Rewrites the turn's active artifact card in place as files are edited or created, providing instant visual feedback without stacking duplicate rows.
- Address Bar & Normalization: Built-in address field with automatic scheme normalization (`http://` for local loopback development servers such as `localhost:3000`, `https://` for external web domains) and inline address validation.
- Chat Link Routing: Markdown web links clicked within conversation turns now seamlessly open directly inside the in-app browser without losing development context.
- Browser Keyboard Shortcuts: Added a dedicated Browser shortcuts section (`⇧⌘B` to toggle browser, `⌘L` to focus address bar, `⌘T` for new tab, `⇧⌘W` to close tab, `⌘[` / `⌘]` for history, and `⇧⌘R` to reload).

### Bug fixes
- Strict URL Scheme Policy: Added `BrowserURLPolicy` blocking embedded credentials (`user:pass@host`), invalid escape sequences, and unsupported protocol schemes to protect against link exploits.
- Loopback Dev Server Detection: Fixed port parsing on bare authority inputs so local development URLs resolve correctly to HTTP loopback rather than failing hostname lookup.

### Refinements
- Flexible Hydra Head Workspaces: Configure where parallel Hydra heads execute—either directly nested in-chat or organized in a dedicated floating panel.
- Browser Keyboard Shortcut Customization: Integrated the Browser shortcut command group into Settings with customizable hotkeys and quick reference labels.
- External Browser Handoff: Added a one-click button in the browser toolbar to instantly open the active page in the macOS system default browser.

## [1.1.12] - 2026-10-27

### New features
- Non-Interrupting Prompt Submission: Pressing Return in the composer while the lead agent is actively working now queues the draft as a follow-up prompt rather than interrupting the turn. Stopping the agent remains dedicated to the Stop button and `Esc` key.
- Hydra Head Dispatch on Return: When the opt-in "always dispatch to heads" setting is active, pressing Return while the lead is busy immediately routes the draft to a new parallel Hydra worker head.

### Bug fixes
- App Launch Queue Resumption: Queued follow-up prompts restored from persistent thread state at app launch now automatically flush and begin execution on an idle lead agent, even if the prior session was interrupted or aborted upon quitting.
- Queue Drain Resilience: Follow-up queues now reliably continue execution following completed or errored turns, preventing queued prompts from remaining stuck when a turn encounters an upstream model error.

### Refinements
- Refined Queue Defaults: Disabled automatic head queueing by default (`hydraQueueHeads = false`) for direct, predictable thread execution.
- Documentation & License Attribution: Updated upstream project credits and license notices across 3D Orb, Voice Controller, Stream Veil, and Working Indicators.

## [1.1.11] - 2026-10-26

### New features
- Native Unit Test Suite (`EnsembyteCoreTests`): Added complete native unit testing bundle for macOS covering foundational models and utilities (`StdioFramer`, `ThreadContinuation`, `JSONValue`, `ISO8601`, `HydraCookbook`).

### Bug fixes
- StdioFramer Memory Leak Prevention: Fixed buffer retention on oversized frames (>16MB) by resetting internal framing state on failure (`failTooLarge`), preventing memory bloat and stale buffer poisoning.
- Hydra Regex Performance & Hang Fix: Statically cached compiled regexes in `HydraPrompts` with fast string checks, eliminating dynamic regex re-parsing and resolving UI/thread hangs during context continuation processing.
- Continuation Ordering & Budget Preservation: Ensured forwarded threads retain the initial user request at the context boundary, cleanly positioning omission markers when context budget constraints require intermediate turn trimming.

## [1.1.10] - 2026-10-23

### New features
- Slash Command Autocompletion: Integrated `/hydra` into the composer slash command palette with quick toggling and instant status indications.
- Direct Task Dispatch: Fast-path delegation via `/hydra <task>` or `/spawn <task>` to immediately assign tasks directly to background worker heads without roundtrips.

### Bug fixes
- Universal Provider Spawning: Fixed Claude Code and other tool-calling providers bypassing delegation blocks by enforcing strict anti-inline tool execution instructions when delegating.
- Resilient Block Parsing: Relaxed parser key requirements in `HydraDelegationStream` to seamlessly handle `instructions`, `instruction`, `brief`, `description`, `title`, and `task_name` variations emitted by different LLMs.
- Flexible Fence Format Matching: Broadened delegation fence regex matching to accept info string variations (`hydra json`, `json:hydra`, `hydra:json`) and carriage-return delimiters.
- Explicit User Intent Detection: Automatically detects user delegation requests (e.g., "spawn hydra", "spawn heads") and injects explicit delegation prompts into the model turn.

## [1.1.9] - 2026-10-17

### New features
- WorkOS AuthKit Cloud Sync: Native authentication integration with loopback OAuth callbacks (`http://127.0.0.1:27641/callback`) and edge authentication routing.
- High-Resolution Branding: Updated application iconography and vector assets for high-DPI Retina displays.

## [1.1.8] - 2026-10-17

### New features
- Interactive Split & Unified Diff Review: Side-by-side diff review with synced scrolling, intra-line word/token-level diff highlighting, inline commenting on diff lines, and file action cards (`Accept` / `Revert`).
- Chat Thread Auto-Scroll: Intelligent bottom-following auto-scroll for streaming tokens, reasoning blocks, and tool executions with smart user scroll detection.

### Bug fixes
- Diff Cache Invalidation: Real-time diff cache invalidation on file revert and expanded popover viewport (`780×580`).

## [1.1.7] - 2026-10-17

### New features
- GitHub Repository Cloning: Added direct "Clone from GitHub" button on the Welcome screen, quick contextual popover on the sidebar "Add project" button, and `File › Clone from GitHub…` menu command.
- Command Palette Action: Searchable "Clone from GitHub" command in the Command Palette (`⌘K`).
- AppZoom Window Menu Shortcuts: Native `⌘+` (Zoom In), `⌘-` (Zoom Out), and `⌘0` (Actual Size) keyboard shortcuts in the Window menu.

## [1.1.6] - 2026-10-16

### New features
- Precision Effort Slider: Redesigned 28pt rectangular rounded track (`h-7`) with pearl-white elevated puck, drop shadow, center grip notch, and dynamic electric aura glow at Max effort.
- Dynamic Tier Gradients: Distinct refined palettes for Low (zinc/gray), Medium (sky blue), High (indigo), Extra High (violet), and Max (electric cyan/violet/fuchsia).
- Extended Thinking Integration: Added extended thinking toggle directly within the composer effort slider card.
- Thinking Shader Orb & Live Timer: Integrated rotating multi-gradient shader orb during reasoning, live counting timer pill ("Thinking…"), and auto-collapsing summary badge ("Thought for 12s").

## [1.1.5] - 2026-10-12

### Bug fixes
- Voice Token Refresh: Fixed voice eligibility probing by refreshing tokens on `account/read` (`refreshToken: true`), preventing premature session timeouts and spurious `chatgptRequired` rejections when starting Voice Mode sessions.
- Codex Voice Host Stability: Hardened realtime connection establishment and voice catalog listing across long-running background sessions.

## [1.1.4] - 2026-10-11

### New features
- Interactive Voice Mode & 3D Fluid Orb: Natural two-way voice conversations backed by `LocalDictationEngine` and real-time audio playback with interactive shader-driven 3D fluid Orb visualizer.
- Dynamic Model Picker: Split-view layout featuring a vertical provider rail with tile highlight and active provider model counts in the header.
- Multi-Account & Provider Management: Multi-account switching per provider directly in Settings and the Usage pane.
- GitHub Integration: Secure GitHub device authorization with macOS Keychain token storage and in-app repository clone panel.

## [1.1.3] - 2026-10-11

### Refinements
- Welcome tour artwork updates and liquid glass UI rendering refinements.

## [1.1.2] - 2026-10-08

### Bug fixes
- Fixed window frame positioning on multi-monitor setups and restored window state persistence across restarts.

## [1.1.1] - 2026-10-07

### Bug fixes
- Fixed model temperature and sampling parameters passing to background Claude CLI sessions.

## [1.1.0] - 2026-10-06

### New features
- Hydra multi-agent orchestration architecture allowing parallel background subagent execution.

## [1.0.1] - 2026-10-04

### Bug fixes
- Fix installer DMG window background displaying legacy project branding.

## [1.0.0] - 2026-10-03

Initial public release of Ensembyte for macOS: a high-performance native desktop app for coding agents. Apple silicon, macOS 26 or later.

### New features
- Multi-Agent Orchestration: Codex, Claude, Cursor, OpenCode, Grok, DeepSeek, Meta, Devin, and Antigravity in unified threads.
- Real-Time Streaming UI: Inline approval tabs, interactive prompts, and permission requests.
- Thread Isolation: Dedicated git worktree per thread so parallel agents never touch the same checkout.
- Integrated Terminal: Fast, low-latency native terminal attached under every thread.
- Turn-by-Turn Diff Viewer: Rich file inspection and side-by-side reviews for every agent turn.
- Command Palette: Instant fuzzy navigation across all projects, threads, and actions in one keystroke.
- Tinted-Glass Themes: 26 light and dark themes including Catppuccin, Dracula, Tokyo Night, Nord, Gruvbox, and Solarized.
- Model Context Protocol (MCP): Complete support for stdio and remote MCP servers, tools, and resources.
