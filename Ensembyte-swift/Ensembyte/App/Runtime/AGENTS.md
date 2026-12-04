# Runtime/
> L2 | Parent: ../../../../AGENTS.md

- AutoContinue.swift schedules account-bound waits, verifies claims, and reconciles interrupted continuations.
- HydraRuntimeGraph.swift binds heads to scheduler attempts and serializes versioned goal transitions before side effects. Orphan actions load the displayed revision under the ownership lock.
- LimitHandoff.swift creates unsent drafts from approved text and source Git metadata.
- RuntimeConversation.swift binds live approvals to a provider generation and turn and tracks continuation delivery, stream batching and transcript positions.
- RuntimeLifecycle.swift coordinates provider generations, validates interrupted-turn reads, and claims terminal turn ownership.
- ThreadRuntime.swift verifies continuations before provider sends and checks interrupted Codex turns against the original workspace, account, and session. The Debug fixture feeds synthetic Codex fragments into its stream buffer. It journals exact Hydra verification through the store startup inventories. Controls from Mission Control require the displayed goal identity.
- VoiceController.swift coordinates voice input and audio capture for the thread.

[PROTOCOL]: Update this header on change, then check AGENTS.md
