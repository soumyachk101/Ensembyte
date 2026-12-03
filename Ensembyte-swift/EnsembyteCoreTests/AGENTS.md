# EnsembyteCoreTests/
> L2 | Parent: ../../AGENTS.md

The shared EnsembyteCoreTests scheme runs these XCTest cases in the Ensembyte app host. The synchronized EnsembyteCoreTests group registers Swift files with the test target.
- CommitCreditTests.swift tests co-author hook composition and commit behavior in temporary Git repositories.
- GitHubBotTokenCacheTests.swift tests installation ID isolation, token replacement, removal, and refresh windows.
- GitHubCredentialLifecycleTests.swift tests token expiry, rejection, replacement, and subprocess credential isolation with local fixtures.
- GitHubCredentialPolicyTests.swift tests bundle policy, credential helper selection, cache expiry, and error redaction with local fixtures.
- GitSafetyTests.swift checks leased pushes, checkout preservation, and forge merge identity with local fixtures.
- HydraCookbookTests.swift tests recipe structure, availability, and effort selection.
- HydraRuntimeGraphTests.swift tests attempt ownership, retries, cancellation, and clean landing before dependent dispatch.
- HydraTaskSchedulerTests.swift tests deterministic readiness, capacity, and state transitions at one, four, and eight head slots.
- HydraTaskSchedulingTests.swift checks legacy delegation, task identity, dependency references, and whole-block graph rejection.
- ISO8601Tests.swift tests timestamp parsing, rejection, and round trips.
- JSONValueTests.swift tests JSON parsing, conversion, and display.
- MCPProxyPolicyTests.swift checks session-scoped route authorization, revocation, expiry, and credential redirects.
- MCPOAuthTests.swift tests OAuth token refresh decisions.
- ProviderProcessLifecycleTests.swift exercises RPC deadlines, framing, shared stream backpressure, and child shutdown.
- ReleaseManifestTests.swift tests Ed25519 trust, release binding, file verification, download isolation, and redirect policy with synthetic data.
- ReleaseRollbackTests.swift exercises install failure rollback and cleanup in a temporary directory.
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
