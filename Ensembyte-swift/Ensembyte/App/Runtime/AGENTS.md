# Runtime/
> L2 | Parent: ../../../../AGENTS.md

- AutoContinue.swift schedules conversation resumes when provider limits reset.
- HydraRuntimeGraph.swift binds heads to scheduler attempts and preserves terminal work outcomes across reporting and landing.
- LimitHandoff.swift transfers work after a provider reaches a usage limit.
- RuntimeConversation.swift tracks request resolution, continuation delivery, stream batching and transcript positions.
- RuntimeLifecycle.swift coordinates assigned provider generations and terminal turn ownership.
- ThreadRuntime.swift connects conversation state to provider sessions and persistence. It streams legacy heads and admits validated task graphs.
- VoiceController.swift coordinates voice input and audio capture for the thread.

[PROTOCOL]: Update this header on change, then check AGENTS.md
