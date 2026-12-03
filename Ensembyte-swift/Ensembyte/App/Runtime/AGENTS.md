# Runtime/
> L2 | Parent: ../../../../AGENTS.md

- AutoContinue.swift schedules conversation resumes when provider limits reset.
- HydraRuntimeGraph.swift binds running heads to current scheduler attempts and classifies landing results.
- LimitHandoff.swift transfers work after a provider reaches a usage limit.
- RuntimeConversation.swift tracks request resolution, continuation delivery, stream batching and transcript positions.
- RuntimeLifecycle.swift coordinates assigned provider generations and terminal turn ownership.
- ThreadRuntime.swift connects conversation state to AppModel, provider sessions, graph scheduling, persistence and timeline views.
- VoiceController.swift coordinates voice input and audio capture for the thread.

[PROTOCOL]: Update this header on change, then check AGENTS.md
