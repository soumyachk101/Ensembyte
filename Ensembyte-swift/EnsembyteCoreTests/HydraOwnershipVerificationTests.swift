/**
 * [INPUT]: Uses HydraLanding, HydraMergeOwnership, AppModel, ThreadRuntime, TemporaryTestWorkspace, and real Git repositories.
 * [OUTPUT]: Verifies checkpoint selection across turn/head landings, solo local checkout ownership, contention detection, and post-landing tamper rejection.
 * [POS]: TDD regression suite for Hydra local checkout and head-landing ownership verification.
 * [PROTOCOL]: Update this header on change, then check AGENTS.md
 */
import Foundation
import XCTest

@testable import Ensembyte

final class HydraOwnershipVerificationTests: XCTestCase {
    // MARK: - Unit Tests (Backward-Compatible Decoding, Checkpoints, Contention)

    func testHydraLandingCodableBackwardCompatibilityWithCheckpointMetadata() throws {
        let legacyJSON = Data(#"{"files":[{"path":"a.swift","additions":2,"deletions":1}],"conflicts":[],"droppedBuildOutputFiles":0}"#.utf8)
        let legacy = try JSONDecoder().decode(HydraLanding.self, from: legacyJSON)
        XCTAssertTrue(legacy.landed)
        XCTAssertNil(legacy.landedCheckpoint)
        XCTAssertNil(legacy.landedAt)
        XCTAssertNil(legacy.preLandingDirtyPaths)

        var current = HydraLanding()
        current.files = [HydraLanding.File(path: "b.swift", additions: 5, deletions: 0)]
        current.landedCheckpoint = "abc123tree"
        current.landedAt = Date(timeIntervalSince1970: 1_760_000_000)
        current.preLandingDirtyPaths = ["dirty.swift"]

        let roundTripped = try JSONDecoder().decode(HydraLanding.self, from: try JSONEncoder().encode(current))
        XCTAssertEqual(roundTripped.landedCheckpoint, "abc123tree")
        XCTAssertEqual(roundTripped.landedAt, Date(timeIntervalSince1970: 1_760_000_000))
        XCTAssertEqual(roundTripped.preLandingDirtyPaths, ["dirty.swift"])
    }

    func testMergeOwnershipCheckpointResolutionSelectsLatestAuthoritativeCheckpoint() {
        let t1 = Date(timeIntervalSince1970: 1_000)
        let t2 = Date(timeIntervalSince1970: 1_100)
        let t3 = Date(timeIntervalSince1970: 1_200)

        let headA = HydraMergeOwnership.LandedHeadEvidence(
            files: ["shared.swift", "head-only.swift"],
            landedCheckpoint: "tree-head-A",
            landedAt: t2,
            cleanBasePaths: ["shared.swift", "head-only.swift"]
        )
        let headB = HydraMergeOwnership.LandedHeadEvidence(
            files: ["shared.swift"],
            landedCheckpoint: "tree-head-B",
            landedAt: t3,
            cleanBasePaths: ["shared.swift"]
        )

        let resolution = HydraMergeOwnership.checkpointGroups(
            for: ["lead.swift", "shared.swift", "head-only.swift", "unknown.swift"],
            lastTurnEndCheckpoint: "tree-turn-1",
            lastTurnCompletedAt: t1,
            landedHeads: [headA, headB]
        )

        XCTAssertEqual(resolution.groups["tree-turn-1"], ["lead.swift", "unknown.swift"])
        XCTAssertEqual(resolution.groups["tree-head-A"], ["head-only.swift"])
        XCTAssertEqual(resolution.groups["tree-head-B"], ["shared.swift"])
        // unknown.swift still falls back to lead turn checkpoint when non-nil because lead turn covers unlanded paths in same checkout.
        // Verify when no turn checkpoint exists, non-landed files have no checkpoint.
        let noTurn = HydraMergeOwnership.checkpointGroups(
            for: ["head-only.swift", "unowned.swift"],
            lastTurnEndCheckpoint: nil,
            lastTurnCompletedAt: nil,
            landedHeads: [headA]
        )
        XCTAssertEqual(noTurn.groups["tree-head-A"], ["head-only.swift"])
        XCTAssertEqual(noTurn.missingCheckpointPaths, ["unowned.swift"])
    }

    func testMergeOwnershipPrefersNewerTurnCheckpointOverOlderHeadLanding() {
        let t1 = Date(timeIntervalSince1970: 1_000)
        let t2 = Date(timeIntervalSince1970: 1_200)

        let head = HydraMergeOwnership.LandedHeadEvidence(
            files: ["shared.swift"],
            landedCheckpoint: "tree-head-older",
            landedAt: t1,
            cleanBasePaths: ["shared.swift"]
        )

        let resolution = HydraMergeOwnership.checkpointGroups(
            for: ["shared.swift"],
            lastTurnEndCheckpoint: "tree-turn-newer",
            lastTurnCompletedAt: t2,
            landedHeads: [head]
        )
        XCTAssertEqual(resolution.groups, ["tree-turn-newer": ["shared.swift"]])
        XCTAssertTrue(resolution.missingCheckpointPaths.isEmpty)
    }

    func testContentionDetectionAllowsSoloLocalCheckoutAndBlocksContendedSibling() {
        let targetCheckout = "/tmp/repo/main"
        XCTAssertFalse(
            HydraMergeOwnership.hasSharedCheckoutContention(
                checkout: targetCheckout,
                siblings: [
                    .init(effectiveCheckout: "/tmp/repo/wt-other", isRunning: true, hasInterruptedLocalEdits: false),
                    .init(effectiveCheckout: targetCheckout, isRunning: false, hasInterruptedLocalEdits: false),
                ]
            )
        )
        XCTAssertTrue(
            HydraMergeOwnership.hasSharedCheckoutContention(
                checkout: targetCheckout,
                siblings: [
                    .init(effectiveCheckout: targetCheckout, isRunning: true, hasInterruptedLocalEdits: false),
                ]
            )
        )
        XCTAssertTrue(
            HydraMergeOwnership.hasSharedCheckoutContention(
                checkout: targetCheckout,
                siblings: [
                    .init(effectiveCheckout: targetCheckout, isRunning: false, hasInterruptedLocalEdits: true),
                ]
            )
        )
    }

    // MARK: - Integration Tests (Real Local Repo & AppModel)

    @MainActor
    func testLocalWorkspaceHydraLeadAndPostTurnHeadLandingVerifyCleanly() async throws {
        let fixture = try LocalHydraFixture()
        defer { fixture.cleanUp() }

        let repoURL = fixture.projectURL
        let leadFile = repoURL.appending(path: "lead.txt")
        let headFile = repoURL.appending(path: "head.txt")
        try Data("lead v0\n".utf8).write(to: leadFile)
        try Data("head v0\n".utf8).write(to: headFile)

        let git = Git(repoURL.path)
        try await git.run(["init"])
        try await git.run(["config", "user.email", "test@example.test"])
        try await git.run(["config", "user.name", "Test"])
        try await git.run(["add", "."])
        try await git.run(["commit", "-m", "init"])

        // Local workspace chat (worktreePath == nil, default in Ensembyte!)
        let lead = try await fixture.makeLeadRuntime()

        // Lead starts turn and modifies lead.txt.
        let baseRef = Git.checkpointRef(thread: lead.threadID, turn: 0, phase: "base")
        try await git.captureCheckpoint(baseRef)
        try Data("lead edited\n".utf8).write(to: leadFile)
        let endRef = Git.checkpointRef(thread: lead.threadID, turn: 0, phase: "end")
        try await git.captureCheckpoint(endRef)

        lead.seedTurnForHydraTesting(
            baseCheckpoint: baseRef,
            endCheckpoint: endRef,
            completedAt: .now.addingTimeInterval(-5),
            touchedPaths: [leadFile.path]
        )

        // Head lands head.txt AFTER lead turn completed, onto clean HEAD base.
        try Data("head landed\n".utf8).write(to: headFile)
        let headLandedTree = try await git.captureTree(paths: ["head.txt"])
        let headThread = try XCTUnwrap(fixture.app.newThread(in: fixture.project, workspace: .local))
        fixture.app.updateThread(headThread.id) {
            $0.parentThreadID = lead.threadID
            $0.lastStatus = .completed
            var info = HydraHeadInfo(index: 0, task: "Update head.txt", kind: .ensembyte, origin: .delegated)
            info.status = .completed
            var landing = HydraLanding()
            landing.files = [HydraLanding.File(path: "head.txt", additions: 1, deletions: 1)]
            landing.landedCheckpoint = headLandedTree
            landing.landedAt = .now
            landing.preLandingDirtyPaths = []
            info.landing = landing
            $0.hydra = info
        }

        let work = await fixture.app.hydraWorkForTesting(of: lead.threadID)
        XCTAssertEqual(work.paths, ["head.txt", "lead.txt"])
        XCTAssertEqual(work.unverified, [])
    }

    @MainActor
    func testPostLandingUserModificationStillPausesAsUnverifiedInLocalCheckout() async throws {
        let fixture = try LocalHydraFixture()
        defer { fixture.cleanUp() }

        let repoURL = fixture.projectURL
        let headFile = repoURL.appending(path: "head.txt")
        try Data("head v0\n".utf8).write(to: headFile)

        let git = Git(repoURL.path)
        try await git.run(["init"])
        try await git.run(["config", "user.email", "test@example.test"])
        try await git.run(["config", "user.name", "Test"])
        try await git.run(["add", "."])
        try await git.run(["commit", "-m", "init"])

        let lead = try await fixture.makeLeadRuntime()

        let baseRef = Git.checkpointRef(thread: lead.threadID, turn: 0, phase: "base")
        try await git.captureCheckpoint(baseRef)
        lead.seedTurnForHydraTesting(
            baseCheckpoint: baseRef,
            endCheckpoint: baseRef,
            completedAt: .now.addingTimeInterval(-10),
            touchedPaths: []
        )

        try Data("head landed\n".utf8).write(to: headFile)
        let landedTree = try await git.captureTree(paths: ["head.txt"])
        // Simulate external manual edit after landing!
        try Data("user edited after head landed\n".utf8).write(to: headFile)

        let headThread = try XCTUnwrap(fixture.app.newThread(in: fixture.project, workspace: .local))
        fixture.app.updateThread(headThread.id) {
            $0.parentThreadID = lead.threadID
            $0.lastStatus = .completed
            var info = HydraHeadInfo(index: 0, task: "Update head.txt", kind: .ensembyte, origin: .delegated)
            info.status = .completed
            var landing = HydraLanding()
            landing.files = [HydraLanding.File(path: "head.txt", additions: 1, deletions: 1)]
            landing.landedCheckpoint = landedTree
            landing.landedAt = .now
            landing.preLandingDirtyPaths = []
            info.landing = landing
            $0.hydra = info
        }

        let work = await fixture.app.hydraWorkForTesting(of: lead.threadID)
        XCTAssertTrue(work.unverified.contains("head.txt"))
        XCTAssertFalse(work.paths.contains("head.txt"))
    }

    @MainActor
    func testPreExistingDirtyFileAndContendedSiblingStillPauseMerge() async throws {
        let fixture = try LocalHydraFixture()
        defer { fixture.cleanUp() }

        let repoURL = fixture.projectURL
        let dirtyFile = repoURL.appending(path: "dirty.txt")
        let cleanFile = repoURL.appending(path: "clean.txt")
        try Data("base\n".utf8).write(to: dirtyFile)
        try Data("base\n".utf8).write(to: cleanFile)

        let git = Git(repoURL.path)
        try await git.run(["init"])
        try await git.run(["config", "user.email", "test@example.test"])
        try await git.run(["config", "user.name", "Test"])
        try await git.run(["add", "."])
        try await git.run(["commit", "-m", "init"])

        // User already left dirty.txt uncommitted before Hydra ran.
        try Data("user pre-existing wip\n".utf8).write(to: dirtyFile)

        let lead = try await fixture.makeLeadRuntime()

        let baseRef = Git.checkpointRef(thread: lead.threadID, turn: 0, phase: "base")
        try await git.captureCheckpoint(baseRef)
        try Data("agent changed clean\n".utf8).write(to: cleanFile)
        let endRef = Git.checkpointRef(thread: lead.threadID, turn: 0, phase: "end")
        try await git.captureCheckpoint(endRef)

        lead.seedTurnForHydraTesting(
            baseCheckpoint: baseRef,
            endCheckpoint: endRef,
            completedAt: .now,
            touchedPaths: [dirtyFile.path, cleanFile.path]
        )

        let blockedWork = await fixture.app.hydraWorkForTesting(of: lead.threadID)
        XCTAssertTrue(blockedWork.unverified.contains("dirty.txt"))
        XCTAssertFalse(blockedWork.unverified.contains("clean.txt"))

        // Now add an active running sibling in the same local checkout -> clean.txt also contends cleanly!
        let sibling = try await fixture.makeLeadRuntime()
        sibling.rehearseTurn("Sibling working")
        let contendedWork = await fixture.app.hydraWorkForTesting(of: lead.threadID)
        XCTAssertTrue(contendedWork.unverified.contains("clean.txt"))
    }

    func testSymlinkedSiblingCheckoutIsDetectedAsContention() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "ensembyte-symlink-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }

        let realDir = root.appending(path: "real-checkout")
        let linkDir = root.appending(path: "alias-checkout")
        try FileManager.default.createDirectory(at: realDir, withIntermediateDirectories: false)
        try FileManager.default.createSymbolicLink(at: linkDir, withDestinationURL: realDir)

        XCTAssertTrue(
            HydraMergeOwnership.hasSharedCheckoutContention(
                checkout: realDir.path,
                siblings: [
                    .init(effectiveCheckout: linkDir.path, isRunning: true, hasInterruptedLocalEdits: false),
                ]
            )
        )
    }

    @MainActor
    func testMissingPreLandingDirtyEvidenceFailsClosedWhenCheckpointIsPresent() async throws {
        let fixture = try LocalHydraFixture()
        defer { fixture.cleanUp() }

        let repoURL = fixture.projectURL
        let file = repoURL.appending(path: "file.txt")
        try Data("v0\n".utf8).write(to: file)

        let git = Git(repoURL.path)
        try await git.run(["init"])
        try await git.run(["config", "user.email", "test@example.test"])
        try await git.run(["config", "user.name", "Test"])
        try await git.run(["add", "."])
        try await git.run(["commit", "-m", "init"])

        let lead = try await fixture.makeLeadRuntime()
        try Data("landed\n".utf8).write(to: file)
        let landedTree = try await git.captureTree(paths: ["file.txt"])

        let headThread = try XCTUnwrap(fixture.app.newThread(in: fixture.project, workspace: .local))
        fixture.app.updateThread(headThread.id) {
            $0.parentThreadID = lead.threadID
            $0.lastStatus = .completed
            var info = HydraHeadInfo(index: 0, task: "Update file", kind: .ensembyte, origin: .delegated)
            info.status = .completed
            var landing = HydraLanding()
            landing.files = [HydraLanding.File(path: "file.txt", additions: 1, deletions: 1)]
            landing.landedCheckpoint = landedTree
            landing.landedAt = .now
            // Missing preLandingDirtyPaths despite having a landedCheckpoint -> fail closed!
            landing.preLandingDirtyPaths = nil
            info.landing = landing
            $0.hydra = info
        }

        let work = await fixture.app.hydraWorkForTesting(of: lead.threadID)
        XCTAssertTrue(work.unverified.contains("file.txt"))
        XCTAssertFalse(work.paths.contains("file.txt"))
    }

    func testTwoThousandFiveHundredConcurrentOwnershipChecksAndGroupingsUnderLoad() async throws {
        let t1 = Date(timeIntervalSince1970: 1_000)
        let t2 = Date(timeIntervalSince1970: 1_100)
        let t3 = Date(timeIntervalSince1970: 1_200)
        let headA = HydraMergeOwnership.LandedHeadEvidence(
            files: ["shared.swift", "a.swift"],
            landedCheckpoint: "tree-A",
            landedAt: t2,
            cleanBasePaths: ["shared.swift", "a.swift"]
        )
        let headB = HydraMergeOwnership.LandedHeadEvidence(
            files: ["shared.swift", "b.swift"],
            landedCheckpoint: "tree-B",
            landedAt: t3,
            cleanBasePaths: ["shared.swift", "b.swift"]
        )

        let mismatched = await withTaskGroup(of: Bool.self) { group in
            for idx in 0..<2_500 {
                group.addTask {
                    let res = HydraMergeOwnership.checkpointGroups(
                        for: ["lead-\(idx).swift", "a.swift", "b.swift", "shared.swift"],
                        lastTurnEndCheckpoint: "tree-lead",
                        lastTurnCompletedAt: t1,
                        landedHeads: [headA, headB]
                    )
                    let contended = HydraMergeOwnership.hasSharedCheckoutContention(
                        checkout: "/tmp/repo-\(idx)",
                        siblings: [
                            .init(effectiveCheckout: "/tmp/other-\(idx)", isRunning: true, hasInterruptedLocalEdits: false),
                            .init(effectiveCheckout: "/private/tmp/repo-\(idx)/", isRunning: idx % 2 == 0, hasInterruptedLocalEdits: false),
                        ]
                    )
                    let groupsOK = res.groups["tree-lead"] == ["lead-\(idx).swift"]
                        && res.groups["tree-A"] == ["a.swift"]
                        && res.groups["tree-B"] == ["b.swift", "shared.swift"]
                    let contendedOK = contended == (idx % 2 == 0)
                    return !(groupsOK && contendedOK)
                }
            }
            var anyFailed = false
            for await bad in group {
                if bad { anyFailed = true }
            }
            return anyFailed
        }
        XCTAssertFalse(mismatched)
    }
}

@MainActor
private final class LocalHydraFixture {
    private let workspace: TemporaryTestWorkspace
    let app: AppModel
    let project: Project
    var projectURL: URL { URL(fileURLWithPath: project.path) }

    init() throws {
        let files = FileManager.default
        let environment = ProcessInfo.processInfo.environment
        guard EnsembyteApp.isUnitTestHost, let home = environment["CFFIXED_USER_HOME"],
              environment["HOME"] == home,
              files.homeDirectoryForCurrentUser.resolvingSymlinksInPath().path
                == URL(fileURLWithPath: home).resolvingSymlinksInPath().path else {
            throw XCTSkip("Hydra ownership tests require the isolated Swift test home.")
        }
        let workspace = try TemporaryTestWorkspace()
        if !files.fileExists(atPath: Storage.libraryURL.path) {
            try LibraryStore(root: Storage.root).save(Library())
        }
        let app = AppModel()
        app.settings.notifyWhenFinished = false
        self.workspace = workspace
        self.app = app
        self.project = app.addProject(at: workspace.directory)
    }

    func makeLeadRuntime() async throws -> ThreadRuntime {
        let thread = try XCTUnwrap(app.newThread(in: project, workspace: .local))
        app.updateThread(thread.id) {
            $0.hydraEnabled = true
            $0.worktreePath = nil
        }
        let runtime = app.runtime(for: thread.id)
        await runtime.ensureLoaded()
        return runtime
    }

    func cleanUp() {
        app.removeProject(project)
        workspace.cleanUp()
    }
}
