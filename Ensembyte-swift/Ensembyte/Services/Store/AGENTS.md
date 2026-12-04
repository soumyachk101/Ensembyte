# Store/
> L2 | Parent: ../../../../AGENTS.md

- HydraGoalStore.swift inventories lead journals during startup and commits checkpoints under the lead's record lock before external work starts.
- LocalSearchCorpus.swift limits searchable transcript content to redacted user and completed assistant prose.
- LocalSearchIndex.swift indexes scoped conversation entries in a bounded, rebuildable SQLite cache and returns only identifiers.
- LibraryStore.swift validates and versions library snapshots, preserves prior revisions, and restores selected recovery candidates.
- Storage.swift writes turn evidence and thread heads under a record lock. It rejects stale snapshot writers and preserves the stored continuation checkpoint. DiskWriter exposes the same lock for goals. Local search reads only the committed turn revisions within its own byte budget.
- TokenLedger.swift aggregates local provider usage and persists daily token spend.

- WorkspaceImportJournal.swift tracks pending import writes and reconciles them against the committed library.
- WorkspaceArchive.swift validates portable text transcripts and creates fresh import identities.

[PROTOCOL]: Update this header on change, then check AGENTS.md
