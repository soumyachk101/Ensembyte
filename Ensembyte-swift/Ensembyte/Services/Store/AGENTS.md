# Store/
> L2 | Parent: ../../../../AGENTS.md

- HydraGoalStore.swift inventories lead journals during startup and commits checkpoints under the lead's record lock before external work starts.
- LocalSearchCorpus.swift admits redacted user and completed assistant prose plus authorized workspace-relative Markdown and text artifacts. It rechecks the artifact revision before returning an editor URL.
- LocalSearchIndex.swift commits source stamps and text together in a bounded SQLite cache and returns only matching identifiers.
- LocalSearchService.swift refreshes committed transcripts and authorized artifact bytes, removes obsolete scopes, and reads redacted excerpts from matching revisions.
- LibraryStore.swift validates and versions library snapshots (projects, sidebar groups, and threads), preserves prior revisions, and restores selected recovery candidates.
- Storage.swift writes turn evidence and thread heads under a record lock. It rejects stale snapshot writers and preserves the stored continuation checkpoint. It commits the turn with the draft removal for both in-place and new-chat handoffs. A separate destination must have no prior turns or pending queue. An edit requires manual Send for that draft across restarts and concurrent saves until explicit discard or a committed send. DiskWriter exposes the same lock for goals. Local search reads bounded committed revisions and observes changes after head writes or deletes.
- TokenLedger.swift aggregates local provider usage and persists daily token spend.

- WorkspaceImportJournal.swift tracks pending import writes and reconciles them against the committed library.
- WorkspaceArchive.swift validates portable text transcripts and creates fresh import identities.

[PROTOCOL]: Update this header on change, then check AGENTS.md
