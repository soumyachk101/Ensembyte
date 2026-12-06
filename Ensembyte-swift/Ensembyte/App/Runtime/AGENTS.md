# Runtime/
> L2 | Parent: ../../../../AGENTS.md

- AutoContinue.swift schedules account-bound waits, executes opt-in automatic cross-account failover, verifies claims, and keeps detailed usage-limit notices in the transcript.
- HydraRuntimeGraph.swift binds heads to scheduler attempts and serializes versioned goal transitions before side effects. Orphan actions load the displayed revision under the ownership lock.
- LimitHandoff.swift creates unsent or auto-start handoff drafts with bounded visited-account chains from approved text and source Git metadata.
- RuntimeConversation.swift binds live approvals to a provider generation and turn and tracks saved approval evidence, continuation delivery, stream batching and transcript positions.
- RuntimeLifecycle.swift coordinates provider generations, validates interrupted-turn reads, and claims terminal turn ownership.
- RuntimeStreamPacing.swift sets transcript flush cadence from prose size and scrolling, finishes the scroll interval when a flush wakes early, and shares a monotonic activity budget among streaming heads.
- ThreadRuntime.swift verifies continuations and interrupted provider ownership, versions timeline data for warm grouping, flushes buffered stream text on teardown/retirement, dispatches opt-in auto-switch handoff turns, and scopes Mission Control actions and verification to the displayed goal. The Debug fixture records stream timing.
- VoiceController.swift coordinates voice input and audio capture for the thread.

[PROTOCOL]: Update this header on change, then check AGENTS.md
