# Git/
> L2 | Parent: ../../../../AGENTS.md

- DiffParser.swift decodes Git diffs into file and hunk records.
- FileChangeSummary+Diff.swift builds turn change summaries from parsed diff files.
- Git.swift runs repository, worktree, and checkpoint commands through Git admission and opens safe branch-aware pull requests across forges.
- GitHubAPI.swift sends GitHub API requests, creates/looks up pull requests over HTTPS REST with token redaction, and resolves user credentials.
- GitHubAppAuth.swift signs app assertions and exchanges them for installation credentials.
- GitHubAuth.swift resolves and stores GitHub user credentials in Keychain.
- GitPublication.swift binds worktree landings and forge writes to reviewed Git identities and launch authorization.
- HydraCandidateVerifier.swift executes locally approved validators in independent checkouts of the exact candidate commit and records observed results.
- RevertPreview.swift describes which changes a restore can apply without overwriting subsequent edits.
- TouchedPaths.swift normalizes and intersects paths reported by agents and Git.
- TurnDiff.swift combines checkpoint and provider evidence into the turn diff.
- WorkingTreeWatch.swift observes working-tree changes for snapshot invalidation.

[PROTOCOL]: Update this header on change, then check AGENTS.md
