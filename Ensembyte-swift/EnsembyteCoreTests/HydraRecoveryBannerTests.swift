/**
 * [INPUT]: Uses synthetic HydraGoalCheckpoint states, isolated AppModel reconciliation, and Chrome metrics.
 * [OUTPUT]: Verifies recovery banner visibility, count breakdowns, summary copy, collapse state, Reduce Motion, and VoiceOver metadata.
 * [POS]: TDD suite guarding the floating/inset Liquid Glass Hydra recovery banner and review popover presentation.
 * [PROTOCOL]: Update this header on change, then check AGENTS.md
 */
import AppKit
import Foundation
import SwiftUI
import XCTest
@testable import Ensembyte

@MainActor
final class HydraRecoveryBannerTests: XCTestCase {
    private let now = Date(timeIntervalSinceReferenceDate: 120)

    func testEmptyStateAndWhitespaceFailureRemainHidden() {
        let empty = HydraRecoveryBannerSummary(recoveries: [], inventoryFailure: nil)
        XCTAssertFalse(empty.isVisible)
        XCTAssertEqual(empty.severity, .none)
        XCTAssertEqual(empty.totalCount, 0)
        XCTAssertEqual(empty.badgeText, "")
        XCTAssertEqual(empty.summaryText, "")
        XCTAssertEqual(empty.primaryActionTitle, "")
        XCTAssertNil(empty.secondaryFailureText)
        XCTAssertNil(empty.signature)

        let whitespaceFailure = HydraRecoveryBannerSummary(recoveries: [], inventoryFailure: "  \n\t ")
        XCTAssertFalse(whitespaceFailure.isVisible)
        XCTAssertNil(whitespaceFailure.inventoryFailure)
        XCTAssertFalse(HydraRecoveryBannerSummary.isBannerVisible(libraryBlocked: false, recoveries: [], inventoryFailure: " "))
    }

    func testLibraryRecoveryTakesPrecedenceOverOrphanHydraBanner() throws {
        let goal = try makeReconciledGoal(objective: "Audit router")
        let entry = HydraRecoveryBannerSummary.Entry(id: goal.leadThreadID, checkpoint: goal, status: nil)
        XCTAssertTrue(HydraRecoveryBannerSummary.isBannerVisible(libraryBlocked: false, recoveries: [entry], inventoryFailure: nil))
        XCTAssertFalse(HydraRecoveryBannerSummary.isBannerVisible(libraryBlocked: true, recoveries: [entry], inventoryFailure: "disk error"))
    }

    func testSingleInterruptedCheckpointSummaryCountsAndCopy() throws {
        let goal = try makeReconciledGoal(objective: "  Refactor\nauth\tflow  ", taskCount: 2, activeTasks: 2)
        let entry = HydraRecoveryBannerSummary.Entry(id: goal.leadThreadID, checkpoint: goal, status: nil)
        let summary = HydraRecoveryBannerSummary(recoveries: [entry], inventoryFailure: nil)

        XCTAssertTrue(summary.isVisible)
        XCTAssertEqual(summary.severity, .warning)
        XCTAssertEqual(summary.totalCount, 1)
        XCTAssertEqual(summary.checkpointCount, 1)
        XCTAssertEqual(summary.unreadableCount, 0)
        XCTAssertEqual(summary.needsReviewCheckpointCount, 1)
        XCTAssertEqual(summary.pausedCheckpointCount, 0)
        XCTAssertEqual(summary.recoveryTaskCount, 2)
        XCTAssertEqual(summary.recoveryPublicationCount, 0)
        XCTAssertEqual(summary.title, "Hydra recovery")
        XCTAssertEqual(summary.badgeText, "1 interrupted")
        XCTAssertEqual(summary.primaryActionTitle, "Review checkpoint")
        XCTAssertEqual(summary.collapsedTitle, "Hydra recovery")
        XCTAssertEqual(summary.collapsedCountText, "1")
        XCTAssertTrue(summary.summaryText.contains("Refactor auth flow"))
        XCTAssertTrue(summary.summaryText.contains("2 interrupted tasks need review"))
        XCTAssertFalse(summary.summaryText.contains("\u{2014}"))
        XCTAssertFalse(summary.popoverSubtitle.contains("\u{2014}"))
        XCTAssertEqual(summary.barAccessibilityLabel, "Hydra recovery, 1 interrupted")
        XCTAssertEqual(summary.barAccessibilityValue, summary.summaryText)
        XCTAssertEqual(summary.primaryActionAccessibilityLabel, "Review checkpoint, 1 interrupted")
        XCTAssertFalse(summary.primaryActionAccessibilityHint.isEmpty)
        XCTAssertFalse(summary.collapseAccessibilityLabel.isEmpty)
        XCTAssertFalse(summary.collapseAccessibilityHint.isEmpty)
    }

    func testSinglePausedPublicationAndCleanPauseSummaries() throws {
        var pubGoal = try makeGoal(objective: "Ship release", taskCount: 1)
        let attemptID = UUID()
        XCTAssertTrue(pubGoal.beginTask("task-0", attemptID: attemptID, operationID: UUID(), at: now))
        XCTAssertTrue(pubGoal.advanceTask("task-0", attemptID: attemptID, to: .provider, operationID: UUID(), at: now))
        XCTAssertTrue(pubGoal.advanceTask("task-0", attemptID: attemptID, to: .landing, operationID: UUID(), at: now))
        XCTAssertTrue(pubGoal.finishTask("task-0", attemptID: attemptID, result: .succeeded(.verifiedNoChanges), at: now))
        XCTAssertTrue(pubGoal.beginPublication(
            operationID: UUID(), projectID: UUID(),
            candidateCommit: String(repeating: "a", count: 40),
            remote: "https://github.com/synthetic/repo",
            sourceBranch: "head", targetBranch: "main", at: now
        ))
        XCTAssertTrue(pubGoal.reconcileAfterRestart(at: now))

        let pubSummary = HydraRecoveryBannerSummary(
            recoveries: [.init(id: pubGoal.leadThreadID, checkpoint: pubGoal, status: nil)],
            inventoryFailure: nil
        )
        XCTAssertEqual(pubSummary.recoveryPublicationCount, 1)
        XCTAssertEqual(pubSummary.recoveryTaskCount, 0)
        XCTAssertEqual(pubSummary.badgeText, "1 interrupted")
        XCTAssertTrue(pubSummary.summaryText.contains("1 publication needs review"))

        var pausedGoal = try makeGoal(objective: "Background sweep", taskCount: 1)
        XCTAssertTrue(pausedGoal.pause())
        let pausedSummary = HydraRecoveryBannerSummary(
            recoveries: [.init(id: pausedGoal.leadThreadID, checkpoint: pausedGoal, status: nil)],
            inventoryFailure: nil
        )
        XCTAssertEqual(pausedSummary.needsReviewCheckpointCount, 0)
        XCTAssertEqual(pausedSummary.pausedCheckpointCount, 1)
        XCTAssertEqual(pausedSummary.badgeText, "1 paused")
        XCTAssertTrue(pausedSummary.summaryText.contains("paused with worktrees preserved"))
    }

    func testMultipleMixedRecoveriesAndInventoryFailureSummary() throws {
        let interrupted = try makeReconciledGoal(objective: "Goal A", taskCount: 2, activeTasks: 1)
        var paused = try makeGoal(objective: "Goal B", taskCount: 1)
        XCTAssertTrue(paused.pause())
        let unreadableID = UUID()

        let entries: [HydraRecoveryBannerSummary.Entry] = [
            .init(id: interrupted.leadThreadID, checkpoint: interrupted, status: nil),
            .init(id: paused.leadThreadID, checkpoint: paused, status: nil),
            .init(id: unreadableID, checkpoint: nil, status: "Locked by another process")
        ]
        let summary = HydraRecoveryBannerSummary(recoveries: entries, inventoryFailure: "  Permission denied  ")

        XCTAssertEqual(summary.totalCount, 3)
        XCTAssertEqual(summary.checkpointCount, 2)
        XCTAssertEqual(summary.unreadableCount, 1)
        XCTAssertEqual(summary.needsReviewCheckpointCount, 1)
        XCTAssertEqual(summary.pausedCheckpointCount, 1)
        XCTAssertEqual(summary.recoveryTaskCount, 1)
        XCTAssertEqual(summary.badgeText, "3 interrupted")
        XCTAssertEqual(summary.primaryActionTitle, "Review checkpoints")
        XCTAssertTrue(summary.summaryText.contains("1 checkpoint needs review across 1 task"))
        XCTAssertTrue(summary.summaryText.contains("1 paused"))
        XCTAssertTrue(summary.summaryText.contains("1 journal unreadable"))
        XCTAssertEqual(summary.secondaryFailureText, "Inventory scan failed: Permission denied")
        XCTAssertTrue(summary.barAccessibilityValue.contains("Permission denied"))
        XCTAssertEqual(summary.collapsedPillAccessibilityLabel, "Hydra recovery, 3 checkpoints need review")
    }

    func testInventoryFailureOnlyAndUnreadableJournalOnlyStates() {
        let errorOnly = HydraRecoveryBannerSummary(recoveries: [], inventoryFailure: "Hydra goal journals are unavailable.")
        XCTAssertTrue(errorOnly.isVisible)
        XCTAssertEqual(errorOnly.severity, .error)
        XCTAssertEqual(errorOnly.badgeText, "Scan failed")
        XCTAssertEqual(errorOnly.summaryText, "Hydra goal journals are unavailable.")
        XCTAssertEqual(errorOnly.primaryActionTitle, "Retry scan")
        XCTAssertEqual(errorOnly.collapsedTitle, "Hydra error")
        XCTAssertNil(errorOnly.collapsedCountText)
        XCTAssertNil(errorOnly.secondaryFailureText)
        XCTAssertEqual(errorOnly.collapsedPillAccessibilityLabel, "Hydra recovery scan failed")

        let unreadableCustom = HydraRecoveryBannerSummary(
            recoveries: [.init(id: UUID(), checkpoint: nil, status: "Owned by an active session.")],
            inventoryFailure: nil
        )
        XCTAssertEqual(unreadableCustom.badgeText, "1 unavailable")
        XCTAssertEqual(unreadableCustom.summaryText, "Owned by an active session.")

        let unreadableDefault = HydraRecoveryBannerSummary(
            recoveries: [.init(id: UUID(), checkpoint: nil, status: "  ")],
            inventoryFailure: nil
        )
        XCTAssertEqual(unreadableDefault.summaryText, "1 orphaned Hydra journal could not be read.")
    }

    func testCollapseAndExpandStateMachineTracksSignaturesAndAutoExpandsOnNewArrivals() {
        let idA = UUID(uuidString: "00000000-0000-0000-0000-00000000000A")!
        let idB = UUID(uuidString: "00000000-0000-0000-0000-00000000000B")!
        let idC = UUID(uuidString: "00000000-0000-0000-0000-00000000000C")!

        var state = HydraRecoveryBannerState()
        XCTAssertFalse(state.isCollapsed)

        let sigAB = HydraRecoveryBannerSummary.RecoverySignature(recoveryIDs: [idB, idA], hasInventoryFailure: false)
        XCTAssertEqual(sigAB.recoveryIDs, [idA, idB])

        state.collapse(for: sigAB)
        XCTAssertTrue(state.isCollapsed)
        XCTAssertEqual(state.acknowledgedSignature, sigAB)

        // Resolving idB while collapsed keeps the banner collapsed for remaining idA.
        let sigA = HydraRecoveryBannerSummary.RecoverySignature(recoveryIDs: [idA], hasInventoryFailure: false)
        state.reconcile(with: sigA)
        XCTAssertTrue(state.isCollapsed)
        XCTAssertEqual(state.acknowledgedSignature, sigA)

        // A brand-new interrupted checkpoint idC must re-expand the banner so it stays discoverable.
        let sigAC = HydraRecoveryBannerSummary.RecoverySignature(recoveryIDs: [idA, idC], hasInventoryFailure: false)
        state.reconcile(with: sigAC)
        XCTAssertFalse(state.isCollapsed)
        XCTAssertNil(state.acknowledgedSignature)

        // Newly appearing inventory failure while collapsed also auto-expands.
        state.collapse(for: sigA)
        let sigAFail = HydraRecoveryBannerSummary.RecoverySignature(recoveryIDs: [idA], hasInventoryFailure: true)
        state.reconcile(with: sigAFail)
        XCTAssertFalse(state.isCollapsed)

        // Manual expand and full clearance reset state cleanly.
        state.collapse(for: sigAFail)
        state.expand()
        XCTAssertFalse(state.isCollapsed)
        state.collapse(for: sigAFail)
        state.reconcile(with: nil)
        XCTAssertFalse(state.isCollapsed)
        XCTAssertNil(state.acknowledgedSignature)
    }

    func testReduceMotionAndChromeGeometryHelpers() {
        XCTAssertNil(HydraRecoveryMotion.animation(reduceMotion: true))
        XCTAssertNotNil(HydraRecoveryMotion.animation(reduceMotion: false))
        XCTAssertEqual(HydraRecoveryMotion.pressScale(isPressed: true, reduceMotion: false), 0.97)
        XCTAssertEqual(HydraRecoveryMotion.pressScale(isPressed: true, reduceMotion: true), 1.0)
        XCTAssertEqual(HydraRecoveryMotion.pressScale(isPressed: false, reduceMotion: false), 1.0)

        XCTAssertEqual(HydraRecoveryMotion.topInset(hasSelectedThread: true), Chrome.chromeTopPadding + Chrome.capsuleHeight + 8)
        XCTAssertEqual(HydraRecoveryMotion.topInset(hasSelectedThread: false), Chrome.chromeTopPadding)

        XCTAssertEqual(
            HydraRecoveryMotion.leadingTrafficLightClearance(sidebarHoldsTrafficLights: false, hasSelectedThread: false),
            Chrome.trafficLightsWidth + Chrome.trafficLightClearance
        )
        XCTAssertEqual(HydraRecoveryMotion.leadingTrafficLightClearance(sidebarHoldsTrafficLights: true, hasSelectedThread: false), 0)
        XCTAssertEqual(HydraRecoveryMotion.leadingTrafficLightClearance(sidebarHoldsTrafficLights: false, hasSelectedThread: true), 0)

        let sidebar = SidebarLayout()
        sidebar.noteLaidOutWidth(0)
        XCTAssertFalse(sidebar.holdsTrafficLights)
        XCTAssertEqual(
            HydraRecoveryMotion.leadingTrafficLightClearance(
                sidebarHoldsTrafficLights: sidebar.holdsTrafficLights,
                hasSelectedThread: false
            ),
            Chrome.trafficLightsWidth + Chrome.trafficLightClearance
        )
        sidebar.noteLaidOutWidth(SidebarLayout.trafficLightsFitWidth)
        XCTAssertTrue(sidebar.holdsTrafficLights)
        XCTAssertEqual(
            HydraRecoveryMotion.leadingTrafficLightClearance(
                sidebarHoldsTrafficLights: sidebar.holdsTrafficLights,
                hasSelectedThread: false
            ),
            0
        )

        XCTAssertEqual(
            HydraRecoveryMotion.detailTopClearance(isExpandedVisible: true, hasSelectedThread: false),
            Chrome.chromeTopPadding + 56 + 12
        )
        XCTAssertEqual(
            HydraRecoveryMotion.detailTopClearance(isExpandedVisible: true, hasSelectedThread: false, measuredBarHeight: 96),
            Chrome.chromeTopPadding + 96 + 12
        )
        XCTAssertEqual(HydraRecoveryMotion.detailTopClearance(isExpandedVisible: false, hasSelectedThread: false, measuredBarHeight: 96), 0)
        XCTAssertEqual(HydraRecoveryMotion.detailTopClearance(isExpandedVisible: true, hasSelectedThread: true, measuredBarHeight: 96), 0)
    }

    func testIntegrationWithAppModelReconcileAndSwiftUIHostingViews() async throws {
        let workspace = try TemporaryTestWorkspace()
        defer { workspace.cleanUp() }
        let store = HydraGoalStore(root: workspace.directory)
        let initial = try makeGoal(objective: "Recover orphaned pipeline", taskCount: 1)
        let wroteInitial = try await store.compareAndWrite(initial, replacing: nil)
        XCTAssertTrue(wroteInitial)

        var goal = initial
        XCTAssertTrue(goal.beginTask("task-0", attemptID: UUID(), operationID: UUID(), at: now))
        let wroteActive = try await store.compareAndWrite(goal, replacing: initial)
        XCTAssertTrue(wroteActive)

        let suite = "HydraRecoveryBannerTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        defer { defaults.removePersistentDomain(forName: suite) }
        let app = AppModel(hydraGoalStore: store, settings: AppSettings(defaults: defaults))
        _ = await app.reconcileHydraStartup()

        let entries = app.orphanHydraRecoveries.map(HydraRecoveryBannerSummary.Entry.init)
        let summary = HydraRecoveryBannerSummary(recoveries: entries, inventoryFailure: app.hydraInventoryFailure)
        XCTAssertTrue(summary.isVisible)
        XCTAssertEqual(summary.totalCount, 1)
        XCTAssertEqual(summary.recoveryTaskCount, 1)
        XCTAssertEqual(summary.badgeText, "1 interrupted")

        let checkpoint = try XCTUnwrap(app.orphanHydraRecoveries.first?.checkpoint)
        let card = HydraGoalRecoveryView(
            checkpoint: checkpoint,
            onCancel: {},
            surface: .embedded
        )
        let cardHost = NSHostingView(rootView: card.frame(width: 450))
        XCTAssertGreaterThan(cardHost.fittingSize.height, 0)

        let bannerHost = NSHostingView(
            rootView: OrphanHydraRecoveryBanner(sidebarHoldsTrafficLights: true)
                .environment(app)
                .frame(width: 720, height: 180)
        )
        XCTAssertGreaterThan(bannerHost.fittingSize.width, 0)

        let premeasuredScroll = PopoverScroll(maxHeight: 440, minHeight: 110, width: OrphanHydraRecoveryPopover.width) {
            OrphanHydraRecoveryListContent(
                summary: summary,
                recoveries: app.orphanHydraRecoveries,
                actionsInProgress: app.orphanHydraActionsInProgress,
                actions: OrphanHydraRecoveryActions(model: app)
            )
        }
        let scrollHost = NSHostingView(rootView: premeasuredScroll.frame(width: OrphanHydraRecoveryPopover.width))
        XCTAssertGreaterThan(scrollHost.fittingSize.height, 110)

        let popoverHost = NSHostingView(
            rootView: OrphanHydraRecoveryPopover(summary: summary, dismiss: {})
                .environment(app)
        )
        XCTAssertGreaterThan(popoverHost.fittingSize.height, 110)
    }

    private func makeGoal(objective: String, taskCount: Int) throws -> HydraGoalCheckpoint {
        let tasks = try (0..<taskCount).map { index in
            try HydraGoalCheckpoint.Task(
                delegation: .init(task: "Task \(index)", prompt: "Synthetic task \(index)", id: "task-\(index)"),
                provider: .codex
            )
        }
        return try HydraGoalCheckpoint(
            id: UUID(),
            leadThreadID: UUID(),
            sourceTurnID: UUID(),
            objective: objective,
            tasks: tasks,
            limits: .init(heads: max(1, taskCount), cpuUnits: max(1, taskCount), memoryUnits: max(1, taskCount)),
            createdAt: now
        )
    }

    private func makeReconciledGoal(objective: String, taskCount: Int = 1, activeTasks: Int = 1) throws -> HydraGoalCheckpoint {
        var goal = try makeGoal(objective: objective, taskCount: taskCount)
        for index in 0..<min(activeTasks, taskCount) {
            XCTAssertTrue(goal.beginTask("task-\(index)", attemptID: UUID(), operationID: UUID(), at: now))
        }
        XCTAssertTrue(goal.reconcileAfterRestart(at: now))
        return goal
    }
}
