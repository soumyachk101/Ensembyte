# Models/
> L2 | Parent: ../../../../AGENTS.md

- AntiSlopPolicy.swift defines output style guidance for provider prompts.
- AutoSwitchPolicy.swift selects eligible fallback accounts (enforcing headroom and backend limit-reached flags), tracks rate-limit cooldowns, and builds sanitized hop chains with follow-up, attachment-count, and unmerged-checkout awareness without ping-pong loops.
- Browser.swift validates browser addresses and routes links to the browser panel.
- ContinuationCheckpoint.swift records account-bound waits, outcomes of claimed turns and whether the user must reattach files after recovery. Manual handoffs name a destination thread. Automatic handoffs can retain the source thread ID.
- EffortScale.swift orders distinct provider levels through Max, Ultra and Persistent. It separates an unknown default from a selection and scopes Quick or Thorough guidance to ordinary prompts.
- FileChangeSummary.swift counts file changes for turn summaries.
- GitHub.swift defines GitHub resource, authentication, pre-compiled redaction rules, and safe error models.
- Hydra.swift defines Hydra configuration, head records, landing checkpoint metadata (`HydraLanding`), checkpoint/contention ownership rules (`HydraMergeOwnership`), delegation briefs, auto-merge-gated project wording, manual publishing with user-requested direct PR merges, verified direct-PR merge and report prompt policies, and prompt admission.
- HydraCandidateVerification.swift binds locally approved commands and observed results to the exact candidate, target, and project.
- HydraCookbook.swift defines provider and model recipes for Hydra pairs.
- HydraDelegationStream.swift decodes legacy delegation entries as they arrive.
- HydraGoalCheckpoint.swift records owned operations and exact verification evidence and identifies the prerequisite that blocks a task. Recovery retains a publication fence when a recorded request conflicts with the launch flag.
- HydraTaskScheduler.swift validates dependencies and reserves capacity for live attempts.
- IDECodeAnalysis.swift reuses line lexer state and emits UTF-16 syntax and outline ranges for a bounded native editor buffer.
- LicenseNotice.swift defines authoritative `AppContact` endpoints, nonisolated `LicenseNoticeStore`, fenced-code-aware `TrademarkNoticeParser`, and strict canonical `LicenseContactRouter` URL/email validation.
- Library.swift defines persistent projects, user-defined sidebar groups (`SidebarGroup`), and threads (including optional effort guidance separate from native effort, `handoffSourceThreadID` lineage across continuation switches, `forkedFromThreadID`, `groupID`, and `expandsForks` / `foldsForks` fold state). Legacy thread records can supply interruption evidence for older turns.
- MCP.swift defines MCP transport, catalog, and connection models.
- MCPCatalog.swift declares supported MCP server catalog entries.
- MCPCustom.swift validates user-configured MCP servers.
- MergeRequestLink.swift parses forge merge request links and builds forge-default helper merge prompts.
- PausedTurnResume.swift captures paused turn context and constructs bounded, secret-free auto-resume plans from the exact stopping point.
- Provider.swift defines provider identities, runtime modes, models, and commands.
- ProviderAccount.swift defines provider slots, private CLI home entries and opaque principal identity.
- ProviderSettings.swift defines the settings interface shared by provider clients.
- Requests.swift defines tool approvals and interactive questions.
- Shortcuts.swift defines key chords and application shortcut configuration (including sidebar group creation).
- SoundCue.swift defines semantic lifecycle sound cue categories (`SoundCueKind`) and `EventSoundSettingsCopy` for General settings.
- TestReport.swift parses test reports for the thread timeline.
- ThreadContinuation.swift defines the context carried into a continuation.
- Timeline.swift defines conversation rows and versioned thread snapshots. It restores the manual Send requirement only for a handoff draft bound to this thread. Turn records retain provider recovery identity, dispatch state (`dispatchedToProvider`), and minimal pending approval summaries, and UserMessage marks synthetic paused-resume turns.
- TokenSpend.swift records provider-reported token usage.
- Voice.swift defines voice roles, phases, captions, and speaker activity.

[PROTOCOL]: Update this header on change, then check AGENTS.md
