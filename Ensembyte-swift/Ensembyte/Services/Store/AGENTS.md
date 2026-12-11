# Store/
> L2 | Parent: ../../../../AGENTS.md

- HydraGoalStore.swift inventories lead journals during startup and commits checkpoints under the lead's record lock before external work starts.
- LocalSearchCorpus.swift admits redacted user and completed assistant prose plus authorized workspace-relative Markdown and text artifacts. It rechecks the artifact revision before returning an editor URL.
- LocalSearchIndex.swift commits source stamps and text together in a bounded SQLite cache and returns only matching identifiers.
- LocalSearchService.swift refreshes committed transcripts and authorized artifact bytes, removes obsolete scopes, and reads redacted excerpts from matching revisions.
- LibraryStore.swift validates and versions library snapshots (projects, sidebar groups, and threads), preserves prior revisions, and restores selected recovery candidates.
- Storage.swift writes turn evidence and thread heads under a record lock. It rejects stale snapshot writers and preserves the stored continuation checkpoint. It consumes an in-place switch draft and records its replacement turn in one transaction. DiskWriter exposes the same lock for goals. Local search reads bounded committed revisions and observes changes after head writes or deletes.
- TokenLedger.swift aggregates local provider usage and persists daily token spend.

- WorkspaceImportJournal.swift tracks pending import writes and reconciles them against the committed library.
- WorkspaceArchive.swift validates portable text transcripts and creates fresh import identities.

[PROTOCOL]: Update this header on change, then check AGENTS.md
