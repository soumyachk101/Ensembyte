# Store/
> L2 | Parent: ../../../../AGENTS.md

- HydraGoalStore.swift inventories lead journals during startup and commits checkpoints under the lead's record lock before external work starts.
- LibraryStore.swift validates and versions library snapshots, preserves prior revisions, and restores selected recovery candidates.
- Storage.swift writes turn revisions and replaces thread heads under a record lock. DiskWriter exposes the same lock for goals. Transcript saves preserve the stored continuation checkpoint.
- TokenLedger.swift aggregates local provider usage and persists daily token spend.

- WorkspaceImportJournal.swift tracks pending import writes and reconciles them against the committed library.
- WorkspaceArchive.swift validates portable text transcripts and creates fresh import identities.

[PROTOCOL]: Update this header on change, then check AGENTS.md
