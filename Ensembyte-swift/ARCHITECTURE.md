# Ensembyte — Architecture

## Overview

Ensembyte is an umbrella project for a native coding-agent client. The two apps that live under it do the same job — give you a window onto the CLI-based coding agents (Claude Code, Codex, Cursor, and others) that you already pay for — but they pick different stacks so you can pick the one that matches your platform.

- **Ensembyte for macOS** — a native Swift / SwiftUI app for **macOS 26+** (Apple silicon). Lives in `Ensembyte-swift/`.
- **Ensembyte Desktop** — a native Rust / gpui app for **macOS, Windows, and Linux**. Lives in `Ensembyte-rust/`.

Ensembyte is the umbrella that owns the brand, the website, and the cross-project documentation. Author: Soumya Chakraborty.

Both apps share the same product concepts:

- A persistent **project, thread, and worktree** surface.
- A **provider adapter** layer that shells out to the CLI tools you already have installed and signed in, on your own subscriptions. Neither app embeds a model.
- **Hydra** multi-head orchestration in Ensembyte for macOS, where a single chat fans out into parallel agent worktrees that are merged back as one result.
- A **Model Context Protocol (MCP)** integration layer with a catalog of preconfigured servers, stdio/HTTP/SSE transports, and an OAuth flow.
- **Local-first state** with crash-safe writes, versioned migrations, and a theme system.
- **Provider-aware credit and plan-limit tracking** so you can see quota state inline.

The two implementations diverge where the platforms demand it: SwiftUI for the polished macOS experience, Rust + gpui for cross-platform reach and an optional multi-device sync layer backed by Cloudflare Durable Objects.

---

## Repository Layout

```
Ensembyte/
├── Ensembyte-swift/             macOS-native Swift / SwiftUI client
│   ├── Ensembyte/           App target (App, Core, Services, UI layers)
│   ├── Resources/          Bundled assets
│   ├── docs/               Architecture, audits, plans
│   ├── scripts/            Release automation
│   └── release/            DMG packaging, signing, notarization
│
├── Ensembyte-rust/                  Cross-platform Rust + gpui client
│   ├── Cargo.toml          Workspace definition
│   ├── crates/             Core library crates
│   ├── apps/ensembyte/      The binary (headed default, `headless` subcommand)
│   ├── edge/               TypeScript Cloudflare Worker + Durable Objects
│   ├── docs/               Architecture, research, plans
│   ├── dist/               Platform distribution assets
│   └── scripts/            Packaging and CI scripts
│
└── Ensembyte/               Umbrella project
    ├── README.md
    └── docs/ARCHITECTURE.md  This document
```

The umbrella repository owns the brand, the website, and the cross-project documentation. Each app is developed in its own folder with its own build, tests, and release pipeline.

---

## Implementation 1: Ensembyte for macOS (Swift / SwiftUI)

Ensembyte for macOS is a native macOS coding-agent client. The Swift codebase is organized into four layers with a strict one-way dependency rule: each lower layer knows nothing of the layers above it.

### Four-Layer Architecture

```
App  (entry, model, runtime, windows, captures, every feature view)
  |
  +-- Services (Git, Store, Providers)
  |     |
  |     +-- Core (models, pure support)
  |
  +-- UI (Chrome, Common, Markdown, Theme, Sound)
        |
        +-- Core (models, pure support)
```

#### Core

Pure domain logic with zero app-level imports. Every other layer depends on it.

- **Projects and threads** — the fundamental workspace units.
- **Timeline** — the turn-by-turn record of a conversation.
- **Provider kinds** — the enum that identifies which CLI is driving a session.
- **Hydra** — the multi-head orchestration model (launch, status, report, merge).
- **Shortcuts** — keyboard shortcut definitions.
- **Process I/O** — stdio wrappers, JSON-RPC framing, login shell helpers.

Core has no external app dependency and is unit-testable in isolation.

#### Services

Stateful subsystems that own persistence and external tool integration. Depends on Core only.

- **Git** — repository operations, GitHub requests and cloning, and Keychain-backed GitHub credentials. Installation tokens belong to the configured App key and installation.
- **Store** — on-disk JSON persistence with versioned migrations, crash-safe writes (tmp-then-rename).
- **IDE files** — bounded UTF-8 and BOM-marked UTF-16 reads and revision-checked edits through Core workspace authorization. Saves preserve the source encoding. Save Copy creates a new UTF-8 file exclusively. An approved conflict overwrite uses the reviewed disk encoding and keeps the exact displaced bytes beside the file.
- **Providers** — adapters for each supported coding-agent CLI. Each adapter translates that tool's protocol into the app's unified event model.
- **MCP** — the Model Context Protocol integration: catalog, store, bridge source, keychain, OAuth, proxy, wire protocol, and external sync.

#### UI

Renderer-agnostic presentation logic. Depends on Core only.

- **Window chrome** — resizable panels, draggable splitters, veil effects.
- **Common controls** — buttons, sliders, palette, toggles, working indicators, attachment previews, render budget.
- **Markdown rendering** — streaming-aware markdown with tool-call plans, to-do lists, error blocks, reasoning disclosure.
- **Theme** — 26 tinted-glass themes, including System, Catppuccin, Dracula, Claude, and Codex.
- **Sound** — synthesized semantic lifecycle chimes (`EventChimes`, `SoundCuePlayer`, `FinishChime`, `SettleChime`, `ToneSynth`) controlled by the `Event sound effects` and `Sound when settling` switches.

#### App

The top-level assembly. Knows about everything.

- App entry and lifecycle, settings model and defaults. GitHubConnection supplies GitHub credentials to the login environment for app-owned GitHub operations. The login environment checks expiry at use and keeps the credential out of terminal and provider processes.
- Project library, thread runtime, and capture system.
- The runtime layer: `ThreadRuntime`, `AutoContinue`, and `LimitHandoff` that drive background agent execution and recovery.
- Hydra Mission Control reads the selected lead's committed journal or live runtime from the app layer. It pages the journal inventory and routes goal controls through the lead runtime with the selected goal ID. It uses the existing chat and diff views for reviewing saved work.
- Account-capable sessions keep their launch account for reuse and reopen. Usage observations retain their account and reading time. Recent history stays in memory and clears when the observed login changes. Account checks coalesce by slot. Each Terminal login runs a private, single-use script. The account watcher waits for that invocation to succeed, discards earlier checks and verifies identity and supported meters again. An inconclusive CLI response preserves the prior observation and suspends automatic selection until another check succeeds. Usage and banked resets in a chat follow its bound account.
- After a workspace credit refusal, automatic switching, manual continuation and restored sends exclude accounts that share the blocked Codex workspace. The registry stores an in-memory digest. A local account hint can exclude a workspace but cannot authorize a reset. A low used percentage alone cannot clear a direct refusal. Usage and settings selectors target the open chat and let the user reselect a default that differs from its owner. A member-only limit still allows a healthy teammate. A fresh destination principal check catches a login replaced in the same home. A first request refused before the provider accepts a turn uses a local handoff identity that cannot authorize upstream resume.
- A thread document stores the continuation under a per-thread lock. A claim compares the expected disk state before it commits. Automatic continuation checks the bound upstream session and a provider principal. Codex supplies the principal when its account endpoint provides the user ID. A confirmed terminal failure cancels only its matching claim. Interrupted turns and claims with unknown outcomes require review after restart.
- Interrupted Codex turns can be checked explicitly against the original workspace, session, and verified account. Bound Codex dispatch commits its recovery identity with the turn before sending. Saved process fingerprints classify stale identities. The turn transaction stores only an opaque ID and an app-owned label for a pending approval. Codex correlates each live request with its upstream thread and turn before the runtime accepts a response.
- An approved handoff commits its destination identity with cancellation of the source wait. Startup restores the unsent draft to that destination and preserves any existing draft or explicit discard. Recovery checks the destination login again. The intent records whether the user must reattach files. Queued items stay in place while a recovered handoff draft awaits review. The first edit to the staged draft, including clearing it or changing attachments, records a manual Send requirement in the destination document. Undo, wake and restart preserve that decision. The app stores no extra copy of the edited composer. On restart the composer stays blank for review. Only explicit Send or discard can consume that handoff. A single disk transaction consumes the handoff and records the outgoing turn.
- `ThreadRuntime` owns per-thread observable history, timed flush tasks, provider dispatch and durable commits. `RuntimeLifecycle` decides which session generations and turn completions it accepts. `RuntimeConversation` determines live request ownership, saved approval evidence and transcript ordering. `RuntimeStreamPacing` owns the flush interval and shared head budget that previously lived in the runtime. The runtime still controls when rows become visible and when writes occur.
- `AppModel` owns library mutations, runtime lookup, startup reconciliation and project authorization. `ChatView` renders observed runtime state and routes user actions to that model or runtime. It keeps view-local focus, selection and panel state.
- Every feature view: sidebar, chat, composer, changes, terminal, palette, settings, usage, tour.
- `IDEEditorStore` restores workspace-scoped drafts and presents both the editor and disk changes against the last saved version before overwrite approval. Rename, deletion, and unreadable disk copies leave the editor buffer available for Save Copy when workspace access permits.
- `IDETextEditor` uses one native undo manager per mounted buffer. AppKit typing and undo/redo completion update the same workspace buffer and use the same save-time revision checks. The Changes tab polls Git independently of editor buffers.
- A single background writer coalesces draft changes, replaces the bounded recovery snapshot in order, and flushes pending writes before quit. Unreadable or oversized snapshots stay in place. Older drafts whose workspace is unknown can be exported explicitly without adopting their original paths.
- Welcome tour on first launch (six pages of real captures).
- Notification and permission handling.
- App updater and update checker.
- Legacy migration for upgrading older store shapes.

The dependency rule is enforced by convention: Core has no imports from outside the standard library; Services and UI depend only on Core; App depends on everything.

---

## Implementation 2: Ensembyte Desktop (Rust / gpui)

Ensembyte Desktop is a cross-platform client in Rust with a gpui UI. One binary, headed by default or headless via subcommand. macOS, Windows, and Linux from a single codebase.

### Topology

```
gpui UI ─ in-proc/localhost RPC ─ engine A ══ DeviceRoom DO relay ══ engine B ─ RPC ─ gpui UI
                    │       optional edge Worker: auth, rooms, R2        │
                    └── optional chat2 sync ──  ChatRoom DO (per chat) ──┘
                                          └─ Workspace registry room ────┘
```

- **Engine** is the Rust backend: runs agents, owns auth, terminals, repos/worktrees, diff sync, and doc hosting. Pure Rust daemon, fully functional headless.
- **UI** is the gpui frontend: renders engine state. Talks the same typed RPC whether the engine is in-process or a separate daemon. Organized around **spaces** — (device, folder) pairs, local or synced according to the active profile.
- **Edge** (TypeScript, Cloudflare Workers) hosts Durable Objects for session rooms, device rooms, chat rooms, workspace registry, R2 attachments, and WorkOS auth. Postgres, the Hono server, and the WebRTC signaling stack are all gone.

### Headed and Headless Modes

Single binary `ensembyte`:

- `ensembyte` — headed. If a local engine daemon is already listening on the IPC port, connect to it; otherwise run the engine **in-process** (RPC over an in-memory duplex — same protocol, zero serialization shortcuts) **and serve that same engine on the IPC port**. The embedded engine is not private: any other viewport can attach to the running app without it first being restarted as a daemon. Binding is best-effort — if the port is taken, the window still opens, having lost only the ability to host peers.
- `ensembyte headless` — engine only. A clean installation immediately serves its local profile over localhost IPC; when a saved account selects the synced profile at startup and a bearer is available, it also hosts its DeviceRoom for remote control. A VPS can run this while a laptop's UI drives it.

### Local-First Workspace Profiles

Authentication and workspace selection are deliberately separate state machines:

- `AuthState` is live credential state: `SignedOut`, `NeedsOrganization`, or `SignedIn`. It may change after login, refresh, revocation, or logout.
- `WorkspaceScope` is the immutable storage and transport boundary captured once at engine startup: `Local`, `Synced`, or explicit `Development`.

The engine never re-resolves an open store because `AuthState` changed. This prevents a sign-in, token refresh, or revocation from silently swapping databases or attaching online transports to a runtime that started local-only.

| Startup condition                                     | `WorkspaceScope` | Online transports |
|-------------------------------------------------------|------------------|-------------------|
| WorkOS enabled, no parseable saved `session.json`     | `Local`          | Disabled          |
| Parseable saved WorkOS session                        | `Synced`         | Enabled when a bearer is available; organization onboarding completes before opening the store when needed |
| WorkOS disabled without a dev bearer                  | `Development`    | Disabled          |
| Explicit non-empty dev bearer                         | `Development`    | Enabled           |

`ensembyte login` and `ensembyte logout` operate on `session.json` while the engine is stopped. Login selects `Synced` for the next start; logout selects `Local` for the next start. The UI may update live authentication status, but the active `WorkspaceScope` still changes only after restart.

The resolved profile selects the session snapshots, registry snapshot, run journals, and attachment cache that may contain workspace data:

| Scope         | Store and journals                              | Uploads                                                   |
|---------------|-------------------------------------------------|-----------------------------------------------------------|
| `Local`       | `{data_dir}/profiles/local/`                    | `{data_dir}/profiles/local/uploads/`                      |
| `Synced`      | `{data_dir}/orgs/{org_id}/{user_id}/`           | `{data_dir}/orgs/{org_id}/{user_id}/uploads/`             |
| `Development` | `{data_dir}/orgs/{org_id}/{user_id}/`           | `{data_dir}/orgs/{org_id}/{user_id}/uploads/`             |

The synced and development store roots preserve the historical cloud layout while their attachment caches are account-scoped. Local identity lives in `{data_dir}/local-profile.json`; its UUID is stable across restarts and is not an account or development identity.

### Cargo Workspace

```
Ensembyte-rust/
  Cargo.toml                Workspace definition
  crates/
    proto/      ensembyte-proto (proto)     Wire types: AgentEvent, ToolCall, RunRequest, Model,
                                entities, RPC envelopes (serde; ndjson framing);
                                `view` = the pure derivations both frontends share
                                (sort orders, staleness gating, grouping, boot gate)
    doc/        ensembyte-doc (doc)       Session-doc + workspace-registry schemas, mirror layer,
                                parts fold, continuations, command ledger, sidecars
    sync/       ensembyte-sync (sync)      Loro room client (join/VV backfill/fragments/backoff),
                                ephemeral presence, DocsStore (SQLite snapshots +
                                processed-command ledger)
    harness/    ensembyte-harness (harness)   Harness trait + claude-code (stream-json subprocess),
                                codex (app-server JSON-RPC), mock; steering mailbox,
                                requestInput, models/reasoning/options catalogs
    engine/     ensembyte-engine (engine)    Sessions engine (pub/sub, run journal, recovery,
                                stall watchdog), doc host + command executor,
                                repos/worktrees, checkout-diff sync, terminals
                                (portable-pty), uploads, agent accounts (cred swap),
                                auth (WorkOS via edge), device-room host/peers,
                                identity
    rpc/        ensembyte-rpc (rpc)       UiRpc/ControlRpc: typed req/resp/stream over WS
                                (tokio-tungstenite) + in-memory transport;
                                device-room virtual sockets ({s,k,to,from} frames)
    theme/      ensembyte-theme (theme)     Source-neutral theme schema + built-in/custom registry,
                                validation, provenance, and local VS Code compiler
    voice/      ensembyte-voice (voice)     Desktop-local optional Parakeet model, capture and
                                inference; no RPC/sync
    ui/         ensembyte-ui (ui)        gpui app: shell, sidebar, conversation, composer,
                                terminal view, diff pane, settings, animation kit
    markdown/   ensembyte-markdown (markdown)  Streaming markdown renderer
    syntax/     ensembyte-syntax (syntax)    Syntax highlighting
    mcp/        ensembyte-mcp (mcp)       Model Context Protocol integration
    text/       ensembyte-text (text)      Text processing utilities
    mobile/     ensembyte-mobile (mobile)    Mobile companion support
    client/     ensembyte-client (client)    Client crate
    update/     ensembyte-update (update)    Auto-update support
    preview/    ensembyte-preview (preview)   Preview components
  apps/
    ensembyte/                  The binary (headed default, `headless` subcommand)
  edge/                        TypeScript Worker + Durable Objects (session rooms,
                               device rooms, chat rooms, registry rooms, R2,
                               WorkOS auth)
  docs/                        Architecture, research, plans
  scripts/                     Packaging and CI scripts
  dist/                        Platform distribution assets
```

The engine async runtime is **tokio** throughout; the UI bridges via `gpui_tokio` (`Tokio::spawn` futures surfaced as gpui `Task`s). In-process mode runs the engine on its own tokio runtime thread; the UI never blocks on it.

### Data Model — Loro CRDTs

Ensembyte Desktop uses two persistent document kinds. When sync is enabled, session docs ride the chat2 row protocol (Loro updates as append-only rows plus Range-resumable checkpoints, ChatRoom DO) and the registry rides its own row-frame protocol; local-only profiles persist the same docs without joining rooms.

1. **Session doc** (per chat) — the transcript and durable command queue. Schema is a Rust port of the session-doc package: `meta` map, `messages` list (parts as list-of-maps with **LoroText bodies** — the measured 1.03× oplog shape; never LWW value rewrites), `commands` list with ledger rules (append-only per-device entries; host-only outcomes; dedupe/TTL/supersede evaluation). Continuation splitting at 256KB, render-only tool parts (full inputs stay in the host's local run journal), tail/diff sidecars. Constants carried over: `STREAM_COMMIT_MS=120`, `DO_FLUSH_MS=5s`, compaction at 8MB, retain 30d, tail 64.

2. **Workspace registry doc** (per profile) — the `registry1` snapshot stores spaces (id, deviceId, path, name?, gitDetected, checkoutId), the chats index (id, deviceId, title, archived, cwd, branch, checkoutId, spaceId, lastSeenAt, lastMessagePreview/At, config), devices, session-status rows, and checkout-diff summary pointers. A space is a device+folder pair in the active profile; the owning device stamps git presence so branch pickers and the diff sidebar can gate without another RPC. Local scope keeps the registry entirely in its profile store. Synced and development scopes join `/registry/{orgId}/ws`, backed by the private per-user room `reg1/{orgId}/{userId}`; rows are never visible to every member of an organization.

   Writer discipline: each device writes its own device and session-status rows, rows for chats it hosts, and git stamps for spaces it owns. Creates, renames, archives, and seen marks are LWW sets accepted from any device. `deleteSpace` tombstones the space and every chat/session row in it in one commit. Presence uses ephemeral room frames rather than durable heartbeat writes.

3. **Mirror layer** (`doc`) — Rust equivalent of loro-mirror: typed structs for the schema, **incremental** application of `doc.subscribe` diffs into cached state (no full re-hydration per change), and a diff-reconcile write path. The UI renders mirror state directly with per-entry change notifications.

### Command Plane

Send / steer / interrupt / respondInput = durable command entries in the session doc (`QueueCommand`), executed by the chat's **host** device. Executor is gated on chat ownership; the entry is marked processed before execute; steer with no live run dispatches as the next turn. Offline sends queue in the doc.

---

## Shared Architecture Concepts

### Provider Adapter System

Both implementations shell out to the CLI tools the user already has installed and signed in, on their own subscriptions. Each provider adapter translates that tool's native protocol into the app's unified streaming event model.

#### Provider Lifecycle

The lifecycle is common to both implementations:

1. **Detection** — on startup, the registry scans for installed CLIs on `$PATH` and checks authentication state.
2. **Registration** — each found provider is registered in the application store.
3. **Session creation** — when a thread is assigned a provider, a session object is spawned. The session owns the child process (or HTTP client for native APIs).
4. **Event streaming** — stdout / stderr (or SSE) is parsed into structured events: text chunks, reasoning blocks, tool calls, plans, errors.
5. **Teardown** — on thread close or app exit, the child process is terminated and the PTY/pipe is closed.

#### Adapters

| Provider    | CLI / Auth                          | Protocol                          | macOS app  | Desktop |
|-------------|-------------------------------------|-----------------------------------|:----------:|:-----:|
| Claude      | `claude`                            | stream-json with permission prompts | yes        | yes   |
| Codex       | `codex`                             | app-server JSON-RPC               | yes        | yes   |
| OpenCode Zen | `opencode`                          | Agent Client Protocol             | yes        | —     |
| OpenCode Go | `opencode`, Go credential | Agent Client Protocol | yes | — |
| Cursor      | `cursor-agent`                      | Agent Client Protocol             | yes        | yes   |
| Grok        | `grok`                              | Agent Client Protocol             | yes        | yes   |
| Antigravity | `agy`                               | stream-json headless              | yes        | yes   |
| Copilot     | `copilot`                           | headless JSON-RPC (Copilot SDK)   | yes        | —     |
| Command Code| `cmd`                               | headless print mode (NDJSON)      | yes        | —     |
| Pi          | `pi`                                | RPC mode (JSONL over stdio)       | yes        | yes   |
| omp         | `omp` | RPC UI | yes | — |
| Devin       | `devin` | Agent Client Protocol on macOS | yes | yes |
| Hermes      | `hermes`                            | local agent                       | —          | yes   |
| Z.ai | `ZAI_API_KEY` | OpenAI-compatible HTTP | yes | — |
| DeepSeek    | `DEEPSEEK_API_KEY` | OpenAI-compatible HTTP            | yes        | —     |
| Meta        | `MODEL_API_KEY` at `api.meta.ai/v1` | Muse Spark HTTP                   | yes        | —     |

DeepSeek, Meta and Z.ai use native HTTP sessions. Command Code accepts a Settings key or its CLI login. The registry keeps an in-memory revision per effective credential. A change retires the old meter reads and prevents session reuse. Native sessions check that revision before each HTTP attempt.

#### Credits and plan limits

- Codex, Claude and Grok support multiple logins and automatic switching in the current chat. Grok has no usage meter. Timed retries require a verified Codex identity. A fresh composer send after a successful turn starts a new switch chain.
- Automatic handoff merges eligible short text once. Attachments, held prompts, changed text and incomplete drafts stay in the source queue for review. The timeline stores the cancellation ID with the limit notice.
- Codex, Claude, Copilot, Antigravity, Command Code, Pi, omp and Z.ai report usage windows. Missing measurements stay unavailable. DeepSeek and Command Code report prepaid balances.
- Codex checks owner, workspace and credit on the connection that spends a reset. When both observations lack a workspace, only a named credit with a verified owner qualifies. Z.ai reads the current quota and available cards again before spending. Z.ai skips a cleared period and checks the credential revision around each confirmation read. Only the selected period can confirm a reset.
- A failed login probe is inconclusive. An explicit rejection clears the old observations. The failover picker excludes accounts that failed their check.

The macOS composer and Models settings use the same effort slider. `EffortScale` orders the levels the provider advertises and preserves their wire values. For models with fewer than two distinct levels, Quick and Thorough add a preference to the outgoing prompt. Balanced leaves it unchanged. The thread stores guidance separately from native effort. The transcript keeps the original message.

---

### Hydra: One Chat, Many Heads

Hydra is a Ensembyte feature that turns a single conversation into parallel agent work. When enabled, the lead agent writes briefs, dispatches heads in parallel, and lands their results back into the checkout as one merge.

```
Lead agent (your chat)
  ├── brief generator  →  writes per-head task descriptions
  ├── head launcher    →  spawns N isolated worktrees
  │     ├── Head 0  (Provider A, model X)
  │     ├── Head 1  (Provider A, model X)
  │     └── Head N  (Provider B, model Y)   ← cross-provider allowed
  └── merge driver     →  lands all heads, resolves conflicts
```

**Key invariants:**

- Each head runs in its own copy of the project (a git worktree).
- A Hydra pair configures the lead's model and the heads' model independently.
- The pair can cross providers: a strong lead on one, quick heads on another.
- The paired slider adjusts the lead. The caption shows the heads’ effort. An explicit worker setting takes precedence over inherited effort.
- Heads can be queued (run one at a time) or launched in parallel.
- The lead's floating panel shows each head's status, tool calls, and token spend.

In the Swift app, Hydra's delegation models, stream parser, and scheduler live in Core. A `hydra` fence sends independent tasks to the parallel head queue as their entries arrive. A `hydra-graph` fence requires the complete, valid graph and a successful lead turn before dispatch. `HydraTaskScheduler` reserves each lead's head slots, CPU and memory capacity units, and provider slots. Capacity units are scheduling weights. Execution time and provider-reported token counts remain separate from those weights.

`AppModel+Hydra` saves worktree ownership before creating the copy and records landing intent before applying the patch. A clean completion makes dependents ready. A failed or stopped prerequisite blocks its descendants. Empty preparation directories are removed on failure. Only a worktree preparation failure can use the task's bounded retries.

`HydraGoalStore` keeps the lead's current graph in a versioned checkpoint. Startup reconciles journals under the per-lead ownership lock before worktree cleanup or publication. Orphaned journals appear in the workspace recovery banner. Inspect, Preserve Work, and Cancel verify the displayed checkpoint under the ownership lock. Recorded worktrees and unresolved publication fences survive cancellation. An unavailable journal or an interrupted task without a project binding pauses startup maintenance. Refresh checks the complete inventory before maintenance can resume. Graph worktrees and their Git references survive interruption. Landing binds the original checkout identity, branch, and HEAD commit, records `preLandingDirtyPaths`, and retains `landedCheckpoint` tree evidence so `HydraMergeOwnership.checkpointGroups` can verify per-file ownership across uncontended `.local` checkouts, post-turn head landings, and secondary repositories while continuing to block pre-existing WIP, post-landing edits, and active/evicted sibling contention (resolving symlinks and case-insensitive volumes). Git calculates the expected landing tree with a temporary index and checkpoints only an exact match from the destination. Publication records the candidate's Git diff check and claims the exact repository, branches, and commit, supporting both pinned `gh` CLI PR creation and cancellation-bound GitHub HTTPS REST API fallback with repository-bound URL validation. `HydraPrompts` (`prMergeRule`, `autoMergeRule`, `soloPolicy`, `delegationRequest`, `reportMessage`) enforces lead checkout review and project test execution before app-owned auto-publication (`autoMerges: app.settings.hydraAutoMerge` in `ThreadRuntime.startHydraReportTurn`), while preserving a remote-bound direct existing-PR merge exception in chat without disturbing checked-out branches or unmerged team work, and `MergeRequestLink.prompt` uses the repository's default merge method. The journal records permission to launch before any remote process starts. Pause and cancel revoke the process launch gate (cancelling both subprocesses and in-flight REST requests). A saved request keeps publication in recovery even when the launch flag says the operation was unlaunched. Recovery can settle publication using the forge's verified merge commit for the recorded repository, branches, and candidate. A closed and unmerged request retains its fence so a later goal cannot publish its changes again. The Debug XCTest host can interrupt a child after a durable synthetic checkpoint and start another child on the same disposable profile.

---

### MCP Integration

Both implementations include a full Model Context Protocol integration layer.

- **Catalog** — 30+ preconfigured MCP tools across five categories: Developer, Browser, Knowledge, Database, Communication.
- **Connection manager** — add, update, delete, and monitor MCP server connections from Settings.
- **Transport support** — stdio, HTTP, and SSE transports.
- **Local proxy** — the app runs a local proxy so tools can reach MCP servers without exposing them externally.
- **OAuth authentication** — MCP servers that require OAuth are handled through the app's auth flow.

In Ensembyte for macOS, the MCP service layer manages the catalog, connections, transports, and credentials. In Ensembyte Desktop, the `mcp` crate provides the same surface.

---

### State Management

All persistent state lives in a single application store, serialized to disk.

**Ensembyte for macOS (AppStore):**

```
AppStore
  ├── library
  │     ├── projects: Vec<Project>
  │     ├── threads: Vec<ChatThread>
  │     ├── thread_documents: Vec<ThreadDocument>
  │     ├── hydra_pairs: Vec<HydraPair>
  │     └── mcp: MCPStore
  ├── settings: AppSettings
  ├── providers: Vec<Provider>
  ├── library_items: Vec<LibraryItem>
  └── mcp: MCPStore (connections)
```

**Ensembyte Desktop:**

Ensembyte Desktop uses two persistent document kinds, persisted via Loro CRDTs with SQLite snapshots for local-only profiles. When sync is enabled, the same docs ride Durable Object rooms in the edge.

```
Session doc (per chat) ─── transcript, commands, sidecars
Workspace registry doc (per profile) ─── spaces, chats, devices, status
```

**Persistence guarantees (both implementations):**

- **Crash-safe writes** — every save goes to a temporary file first, then renames. A crash mid-write cannot leave a partial file.
- **Versioned migrations** — the store file carries a version envelope. The migration layer detects old shapes and upgrades them on load.
- **Convenience fields** (Ensembyte for macOS) — top-level `projects`, `threads`, and `hydra_pairs` are convenience accessors kept in sync with `library` via `sync_convenience_fields()`.

---

### Data Flow

**Send a message (Ensembyte for macOS):**

```
User types in Composer
  │
  ├── Frontend validates input
  │
  ├── Invoke send_message(thread_id, text, attachments)
  │     │
  │     ├── Handler reads AppStore
  │     │     finds thread, finds provider
  │     │
  │     ├── Spawns provider session (child process or HTTP client)
  │     │
  │     ├── Writes message to provider stdin / sends HTTP request
  │     │
  │     ├── Spawns stdout parser
  │     │     │
  │     │     └── On each parsed event:
  │     │           emit message-chunk event
  │     │
  │     └── Returns ThreadUpdate to frontend
  │
  ├── Frontend receives message-chunk events
  │     appends to chat store
  │     re-renders ChatView
  │
  └── On completion:
        emit hydra-progress (if Hydra active)
        save checkpoint (if git repo)
        notify (if notify_when_finished)
```

**Ensembyte Desktop data flow:**

```
gpui UI ── in-memory or WebSocket RPC ── Engine
                                          │
                                          ├── Spawns harness
                                          │     (claude-code subprocess or codex JSON-RPC)
                                          ├── Streams AgentEvent / ToolCall / RunRequest over RPC
                                          ├── Writes session doc (Loro CRDT)
                                          ├── Writes workspace registry doc (Loro CRDT)
                                          └── Syncs via edge Durable Objects (when enabled)
```

Ensembyte Desktop's command plane uses durable command entries in the session doc. Send / steer / interrupt / respondInput are entries executed by the chat's host device, with offline sends queued in the doc. Executor is gated on chat ownership; entries are marked processed before execute; steer with no live run dispatches as the next turn.

---

### Theme System

Both implementations share the same design philosophy for themes: numbers drive layout, colors are paint.

**Ensembyte for macOS:** 26 tinted-glass themes including System, Catppuccin, Dracula, Claude, and Codex. Theme definitions include semantic colors, syntax palettes, terminal colors, and optional interaction-accent overlays.

**Ensembyte Desktop:** Independent light/dark resolved variants. Each variant is a completely resolved palette owned by the `theme` crate. Theme families group related variants; a `ThemeSelection` stores independent light and dark variant ids. `AccentSelection::ThemeDefault` preserves the variant's authored accent; `AccentSelection::Preset` derives a contrast-checked interaction overlay. Every variant records a recommended `SurfaceTreatment` (frost or opaque). `SurfacePreference` is a separate device-local choice that does not change appearance, theme, or accent selection.

The Ensembyte Desktop built-in registry contains 30 variants across 19 families (Ensembyte, VS Code, Catppuccin, Tokyo Night, Dracula, GitHub, Ayu, Gruvbox, Rosé Pine, Nord, One Dark Pro, Atom One Dark, Night Owl, Winter is Coming, Palenight, SynthWave '84, Shades of Purple, Cobalt2, Andromeda). The importer supports VS Code JSONC themes, TextMate plist files, workbench colors, semantic token colors, and terminal ANSI colors. Linked and editable sources reload explicitly; a failed reload stores a quiet warning and continues using the last successfully compiled family. Local VS Code file/package compilation and imported/linked custom families retain last-known-good persistence.

Both implementations honor `prefers-reduced-motion`. Hairline borders and bundled Geist/Geist Mono are shared presentation foundations in Ensembyte Desktop.

---

### Security Model

**Checkpoint security (Ensembyte for macOS):** Every diff generated by a thread is stored as a hidden git checkpoint. Checkpoints are secured with HMAC-SHA256 so they cannot be tampered with externally.

**Approval timeouts (both implementations):** Agent requests that require user approval have a configurable timeout. After the timeout expires, the request is auto-rejected (configurable behavior).

**Credential isolation (both implementations):** Provider credentials (API keys, OAuth tokens) are stored in the application settings and never logged or transmitted to any backend except the provider's own API endpoint. In Ensembyte for macOS the MCP keychain layer (`MCPKeychain.swift`) keeps MCP credentials isolated from the main store.

**Crash reporting (both implementations):** Crash reports are captured locally and can be submitted. Reports include the store state scrubbed of credentials and the crash traceback.

**Auto-update (both implementations):** Updates are signed and verified before installation. The public key for signature verification is shipped with the app.

**Ensembyte Desktop privacy boundary:** Local attachments remain jailed under the local upload root and are not readable through the synced attachment cache. Returning to local-only mode reopens the same local identity and data. Remote workspace file requests from trusted peers are resolved by the owning engine, which enforces workspace-relative path, containment, symlink, and write-conflict checks before touching its filesystem. `.git` remains unavailable regardless of ignored-file visibility options. Ignored-file visibility is not an authorization boundary; a remote peer may request ignored entries and then read or write them, including potentially sensitive files such as `.env`, when `includeIgnored` is enabled. Devices authenticated to the same synced account are trusted peers for remote workspace control; if those devices must no longer trust one another with the full workspace, that policy must be enforced by the owning engine for remote requests — hiding entries only in the UI is not a security control.

---

## Build and Release

### Ensembyte for macOS

```bash
cd Ensembyte-swift
xcodegen generate
open Ensembyte.xcodeproj
```

Swift Package Manager resolves SwiftTerm and its dependencies from the committed lockfile. The shared EnsembyteCoreTests scheme builds an unsigned test host. The native test runner isolates its home and skips interactive services. See the [Swift verification instructions](README.md#native-tests-and-ci).

`scripts/package_dmg.sh` stages HiDPI window backdrop, window geometry, and the app icon into every release DMG. Load-bearing invariants: the volume name must be `Ensembyte`, the background must be `/.background.tiff`, the app must be `Ensembyte.app`, and the symlink must be `Applications`. Any mismatch silently breaks Finder window styling.

`scripts/release.sh` archives an Apple silicon build, signs it with Developer ID, notarizes and staples both the app and a disk image, and checks Gatekeeper. The disk image lands in `build.noindex/` (Spotlight-skipped). `scripts/publish_release.sh` publishes the release.

### Ensembyte Desktop

```bash
cd Ensembyte-rust
cargo build --workspace
cargo run --bin ensembyte          # headed
cargo run --bin ensembyte headless # headless
```

Linux packaging: `scripts/package-linux.sh` with release profile. macOS bundling: `dist/macos/` (requires a Mac to execute). Windows packaging is driven from the same `dist/` tree.

---

## Cross-Project Direction

Both implementations are independently shipped. The umbrella project aligns them on:

- The shared provider matrix in this document.
- The shared MCP catalog and transport surface.
- The shared theme philosophy (numbers drive layout, colors are paint).
- The shared security posture: local-first state, isolated credentials, signed updates.

The implementations diverge where the platforms demand it: SwiftUI vs gpui, Apple-only vs cross-platform, single-machine vs optional multi-device sync. Both stay native; neither embeds a model.

---

Copyright (c) Soumya Chakraborty. MIT License.
