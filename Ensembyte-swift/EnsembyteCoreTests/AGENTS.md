# EnsembyteCoreTests/
> L2 | Parent: ../../AGENTS.md

The shared EnsembyteCoreTests scheme runs these XCTest cases in the Ensembyte app host. The synchronized EnsembyteCoreTests group registers Swift files with the test target.
- AccountSessionOwnershipTests.swift checks account selection during session reuse and reset waits, new session ownership, and retired startup completion with local provider fixtures.
- BoundProviderSessionTests.swift covers legacy account bindings, exact resume, and unavailable account behavior with synthetic providers.
- CommitCreditTests.swift tests co-author hook composition and commit behavior in temporary Git repositories.
- ContinuationCheckpointTests.swift checks checkpoint compatibility, claims, cancellation, and restart decisions.
- ContinuationDiskClaimTests.swift verifies disk claims, stale-write rejection, and recovery of prior turn revisions.
- ContinuationHandoffRecoveryTests.swift verifies durable approval, safe draft content, and restart decisions.
- GitHubBotTokenCacheTests.swift tests installation ID isolation, token replacement, removal, and refresh windows.
- GitHubCredentialLifecycleTests.swift tests token expiry, rejection, replacement, and subprocess credential isolation with local fixtures.
- GitHubCredentialPolicyTests.swift tests source and bundle packaging policy, credential helper selection, expiry, and redaction.
- GitSafetyTests.swift checks leased pushes, including remote launch authorization, exact checkout and landing identity, and forge request and merge identity with local fixtures.
- IDEConflictOverwriteTests.swift checks byte-for-byte backups, review revisions, and editor state after an approved overwrite.
- IDESaveAsTests.swift checks exclusive file creation, source preservation, and workspace boundaries.
- Issue66Tests.swift tests draft recovery, workspace scope, rename and encoding handling, and native editor undo and redo around a concurrent disk edit.
- HydraCookbookTests.swift tests recipe structure, availability, and effort selection.
- HydraGoalEffectsTests.swift checks restart worktree preservation, project-scoped recovery fences, and exact forge publication evidence.
- HydraGoalInterruptionIntegrationTests.swift checks restart recovery across local worktree, fake provider, patch, push, and intercepted merge effects.
- HydraGoalCheckpointTests.swift tests durable task ownership, bounded retries, restart recovery, and publication evidence.
- HydraGoalStoreTests.swift checks durable competing claims, stale revisions, and preservation of unreadable goal journals.
- HydraRuntimeGraphTests.swift tests attempt ownership, retries, timeout reporting, landing ownership, and worktree cleanup.
- HydraRuntimeGoalTests.swift verifies durable runtime claims, stale rejection, and conservative restoration.
- HydraTaskSchedulerTests.swift tests deterministic readiness, capacity, and state transitions at one, four, and eight head slots.
- HydraTaskSchedulingTests.swift checks legacy streaming, graph fence admission, task identity, and dependency validation.
- ISO8601Tests.swift tests timestamp parsing, rejection, and round trips.
- JSONValueTests.swift tests JSON parsing, conversion, and display.
- MCPProxyPolicyTests.swift checks session-scoped route authorization, revocation, expiry, and credential redirects.
- MCPOAuthTests.swift tests OAuth token refresh decisions.
- ProviderProcessLifecycleTests.swift exercises RPC deadlines, framing, shared stream backpressure, and child shutdown.
- ProviderAccountUsageTests.swift checks scoped usage observations, stale reads, and bounded account history.
- ProviderAccountPrincipalTests.swift verifies authenticated principal comparison and account-home scoping.
- ReleaseManifestTests.swift tests Ed25519 trust, release binding, file verification, download isolation, and redirect policy with synthetic data.
- ReleaseRollbackTests.swift exercises install failure rollback and cleanup in a temporary directory.
- NativeStorageBenchmarkTests.swift measures isolated turn loading and partial salvage with synthetic transcripts.
- NativeRuntimeBenchmarkTests.swift measures isolated host resources, timeline grouping and assistant-row rasterization, transcript selection, library recovery, stream layout, and provider shutdown.
- PersistenceRecoveryTests.swift covers legacy library decoding and failed atomic writes in temporary storage.
- ReorderLayoutTests.swift tests index changes during reordering.
- RuntimeLifecycleTests.swift checks terminal turn claims and callback retirement with synthetic provider events.
- StdioFramerTests.swift tests line and length-prefixed framing, limits, and reset.
- TestFixtureIntegrationTests.swift exercises the isolated app host, fake CLI framing, and expiry-aware HTTP requests.
- TestFixtures.swift provides a temporary workspace, synthetic CLI, manual clock, and in-memory HTTP transport.
- ThreadContinuationTests.swift tests transcript selection, attachment retention, and continuation prompt limits.
- VersionedLibraryStoreTests.swift tests backup rotation, typed recovery, failed migration, integrity, and fail-closed attachment cleanup.
- WorkspaceArchiveTests.swift checks portable archive validation, redaction, independent thread identities, and interrupted import recovery.
- WorkspaceFileBoundaryTests.swift tests native and IDE workspace access, redacted denials, and bounded file reads and edits.
- ZaiResetConfirmTests.swift tests usage reset confirmation from allowance windows.
[PROTOCOL]: Update this header on change, then check AGENTS.md
