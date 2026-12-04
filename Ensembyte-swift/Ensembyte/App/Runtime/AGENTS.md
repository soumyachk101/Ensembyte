# Runtime/
> L2 | Parent: ../../../../AGENTS.md

- AutoContinue.swift schedules account-bound waits, verifies claims, and reconciles interrupted continuations.
- LimitHandoff.swift creates unsent drafts from approved text and source Git metadata.
- RuntimeConversation.swift tracks request resolution, continuation delivery, stream batching and transcript positions.
- RuntimeLifecycle.swift coordinates assigned provider generations and terminal turn ownership.
- ThreadRuntime.swift binds provider sessions to accounts and verifies persisted continuation state before provider send.
- VoiceController.swift coordinates voice input and audio capture for the thread.

[PROTOCOL]: Update this header on change, then check AGENTS.md
