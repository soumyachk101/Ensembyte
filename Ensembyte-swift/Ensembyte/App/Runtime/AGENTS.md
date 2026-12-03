# Runtime/
> L2 | Parent: ../../../../AGENTS.md

- AutoContinue.swift schedules account-bound waits, verifies claims, and reconciles interrupted continuations.
- HydraRuntimeGraph.swift binds heads to scheduler attempts and preserves terminal work outcomes across reporting and landing.
- LimitHandoff.swift creates unsent drafts from approved text and source Git metadata.
- RuntimeConversation.swift tracks request resolution, continuation delivery, stream batching and transcript positions.
- RuntimeLifecycle.swift coordinates assigned provider generations and terminal turn ownership.
- ThreadRuntime.swift verifies persisted continuations before provider send. It streams legacy heads and admits validated task graphs.
- VoiceController.swift coordinates voice input and audio capture for the thread.

[PROTOCOL]: Update this header on change, then check AGENTS.md
