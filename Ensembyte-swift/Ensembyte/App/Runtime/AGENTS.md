# Runtime/
> L2 | Parent: ../../../../AGENTS.md

- AutoContinue.swift schedules account-bound waits, routes serialized automatic failover to the originating thread and manual handoffs to a separate destination with fail-closed Codex principal checks and attachment preservation without blocking on idle unmerged Hydra checkouts, verifies claims, emits switch and limit sound cues cleanly, and keeps detailed usage-limit notices in the transcript.
- HydraRuntimeGraph.swift binds heads to scheduler attempts and serializes versioned goal transitions before side effects. Orphan actions load the displayed revision under the ownership lock.
- LimitHandoff.swift creates unsent or auto-start handoff drafts with bounded visited-account chains from approved text and source Git metadata.
- RuntimeConversation.swift binds live approvals to a provider generation and turn and tracks saved approval evidence, continuation delivery, stream batching and transcript positions.
- RuntimeLifecycle.swift coordinates provider generations, validates interrupted-turn reads, and claims terminal turn ownership.
- RuntimeStreamPacing.swift sets transcript flush cadence from prose size and scrolling, finishes the scroll interval when a flush wakes early, and shares a monotonic activity budget among streaming heads.
- ThreadRuntime.swift resolves native effort for launch and dispatch, applies guided effort only to ordinary outbound prompts, verifies continuations and interrupted provider ownership, installs synchronous/async fork continuations (`installForkContinuation(_:)` / `installContinuation(_:)`), withholds session account lock-in during pre-send warmup, routes project-scoped/generation-monotonic manual account switches with attachment preservation and reverse-scanned limit notice matching, deduplicates proposed-plan approval cues, snapshots and resumes paused turns from their exact stopping point while auto-draining queued follow-ups, versions timeline data for warm grouping, flushes buffered stream text on teardown/retirement, retires the exhausted session, durably claims the next turn on the original transcript, and isolates reused provider item IDs, forwards auto-merge verification requirements into Hydra head report turns, and scopes Mission Control actions and verification to the displayed goal. The Debug fixture records stream timing.
- VoiceController.swift coordinates voice input and audio capture for the thread and exposes live phase test hooks so sound cues stay muted during calls.

[PROTOCOL]: Update this header on change, then check AGENTS.md
