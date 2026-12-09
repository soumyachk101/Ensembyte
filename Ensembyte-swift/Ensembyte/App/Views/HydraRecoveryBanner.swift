/**
 * [INPUT]: Reads AppModel orphan Hydra recovery entries, HydraGoalCheckpoint state, and Chrome layout tokens.
 * [OUTPUT]: Derives recovery banner summaries, collapse state, Reduce Motion geometry, and renders OrphanHydraRecoveryBanner and OrphanHydraRecoveryPopover.
 * [POS]: Replaces the full-width top strip in RootView with a floating Liquid Glass recovery bar and .presentedChrome() popover.
 * [PROTOCOL]: Update this header on change, then check AGENTS.md
 */
import Foundation
import SwiftUI

struct HydraRecoveryBannerSummary: Equatable, Sendable {
    struct Entry: Equatable, Sendable {
        let id: UUID
        let checkpoint: HydraGoalCheckpoint?
        let status: String?

        init(id: UUID, checkpoint: HydraGoalCheckpoint?, status: String?) {
            self.id = id
            self.checkpoint = checkpoint
            self.status = status
        }

        @MainActor
        init(_ recovery: AppModel.OrphanHydraRecovery) {
            self.id = recovery.id
            self.checkpoint = recovery.checkpoint
            self.status = recovery.status
        }
    }

    enum Severity: Equatable, Sendable {
        case none
        case warning
        case error
    }

    struct RecoverySignature: Equatable, Hashable, Sendable {
        let recoveryIDs: [UUID]
        let hasInventoryFailure: Bool

        init(recoveryIDs: [UUID], hasInventoryFailure: Bool) {
            self.recoveryIDs = recoveryIDs.sorted { $0.uuidString < $1.uuidString }
            self.hasInventoryFailure = hasInventoryFailure
        }
    }

    let totalCount: Int
    let checkpointCount: Int
    let unreadableCount: Int
    let needsReviewCheckpointCount: Int
    let pausedCheckpointCount: Int
    let recoveryTaskCount: Int
    let recoveryPublicationCount: Int
    let inventoryFailure: String?
    let signature: RecoverySignature?

    let isVisible: Bool
    let severity: Severity
    let title: String
    let badgeText: String
    let summaryText: String
    let secondaryFailureText: String?
    let primaryActionTitle: String
    let collapsedTitle: String
    let collapsedCountText: String?
    let popoverSubtitle: String
    let barAccessibilityLabel: String
    let barAccessibilityValue: String
    let primaryActionAccessibilityLabel: String
    let primaryActionAccessibilityHint: String
    let collapseAccessibilityLabel: String
    let collapseAccessibilityHint: String
    let collapsedPillAccessibilityLabel: String
    let collapsedPillAccessibilityHint: String
    let expandAccessibilityLabel: String
    let expandAccessibilityHint: String

    init(recoveries: [Entry], inventoryFailure: String?) {
        let trimmedFailure = Self.normalizedText(inventoryFailure)
        let total = recoveries.count
        let checkpoints = recoveries.compactMap(\.checkpoint)
        let unreadable = total - checkpoints.count

        var needsReview = 0
        var paused = 0
        var taskCount = 0
        var pubCount = 0

        for checkpoint in checkpoints {
            if checkpoint.requiresRecovery {
                needsReview += 1
            } else if checkpoint.isPaused && !checkpoint.isCancelled {
                paused += 1
            }
            taskCount += Self.recoveryTaskCount(in: checkpoint)
            pubCount += Self.recoveryPublicationCount(in: checkpoint)
        }

        self.totalCount = total
        self.checkpointCount = checkpoints.count
        self.unreadableCount = unreadable
        self.needsReviewCheckpointCount = needsReview
        self.pausedCheckpointCount = paused
        self.recoveryTaskCount = taskCount
        self.recoveryPublicationCount = pubCount
        self.inventoryFailure = trimmedFailure

        let visible = total > 0 || trimmedFailure != nil
        self.isVisible = visible
        self.signature = visible
            ? RecoverySignature(recoveryIDs: recoveries.map(\.id), hasInventoryFailure: trimmedFailure != nil)
            : nil

        if !visible {
            self.severity = .none
        } else if total == 0 && trimmedFailure != nil {
            self.severity = .error
        } else {
            self.severity = .warning
        }

        self.title = "Hydra recovery"

        if total == 0 && trimmedFailure != nil {
            self.badgeText = "Scan failed"
        } else if total > 0 && needsReview == 0 && unreadable == 0 {
            self.badgeText = "\(total) paused"
        } else if total > 0 && checkpoints.isEmpty {
            self.badgeText = "\(total) unavailable"
        } else if total > 0 {
            self.badgeText = "\(total) interrupted"
        } else {
            self.badgeText = ""
        }

        let summary = Self.buildSummaryText(
            recoveries: recoveries,
            checkpoints: checkpoints,
            needsReview: needsReview,
            paused: paused,
            unreadable: unreadable,
            recoveryTasks: taskCount,
            recoveryPublications: pubCount,
            inventoryFailure: trimmedFailure
        )
        self.summaryText = summary

        self.secondaryFailureText = (total > 0 && trimmedFailure != nil)
            ? "Inventory scan failed: \(trimmedFailure!)"
            : nil

        if total == 1 {
            self.primaryActionTitle = "Review checkpoint"
        } else if total > 1 {
            self.primaryActionTitle = "Review checkpoints"
        } else if trimmedFailure != nil {
            self.primaryActionTitle = "Retry scan"
        } else {
            self.primaryActionTitle = ""
        }

        self.collapsedTitle = total > 0 ? "Hydra recovery" : "Hydra error"
        self.collapsedCountText = total > 0 ? "\(total)" : nil

        if total == 1 {
            self.popoverSubtitle = "1 orphaned goal checkpoint with preserved worktrees and drafts."
        } else if total > 1 {
            self.popoverSubtitle = "\(total) orphaned goal checkpoints with preserved worktrees and drafts."
        } else if trimmedFailure != nil {
            self.popoverSubtitle = "Hydra goal journals could not be scanned cleanly."
        } else {
            self.popoverSubtitle = ""
        }

        self.barAccessibilityLabel = badgeText.isEmpty ? title : "\(title), \(badgeText)"
        self.barAccessibilityValue = secondaryFailureText.map { "\(summary) \($0)" } ?? summary
        self.primaryActionAccessibilityLabel = badgeText.isEmpty ? primaryActionTitle : "\(primaryActionTitle), \(badgeText)"
        self.primaryActionAccessibilityHint = total > 0
            ? "Opens a popover to inspect, preserve, or cancel interrupted Hydra checkpoints."
            : "Rescans Hydra goal journals on disk."
        self.collapseAccessibilityLabel = "Collapse Hydra recovery banner"
        self.collapseAccessibilityHint = "Minimizes the recovery notice to a compact badge."

        if total > 0 {
            let noun = total == 1 ? "checkpoint needs" : "checkpoints need"
            self.collapsedPillAccessibilityLabel = "Hydra recovery, \(total) \(noun) review"
        } else if trimmedFailure != nil {
            self.collapsedPillAccessibilityLabel = "Hydra recovery scan failed"
        } else {
            self.collapsedPillAccessibilityLabel = "Hydra recovery"
        }
        self.collapsedPillAccessibilityHint = total > 0
            ? "Opens the orphaned checkpoint review popover."
            : "Rescans Hydra goal journals on disk."
        self.expandAccessibilityLabel = "Expand Hydra recovery banner"
        self.expandAccessibilityHint = "Shows the full Hydra recovery summary bar."
    }

    static func isBannerVisible(libraryBlocked: Bool, recoveries: [Entry], inventoryFailure: String?) -> Bool {
        guard !libraryBlocked else { return false }
        return Self(recoveries: recoveries, inventoryFailure: inventoryFailure).isVisible
    }

    private static func normalizedText(_ text: String?) -> String? {
        guard let text else { return nil }
        let collapsed = text
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        return collapsed.isEmpty ? nil : collapsed
    }

    private static func recoveryTaskCount(in checkpoint: HydraGoalCheckpoint) -> Int {
        checkpoint.tasks.reduce(into: 0) { count, task in
            if case .recoveryRequired = task.state {
                count += 1
            } else if task.retainsLandingFence {
                count += 1
            }
        }
    }

    private static func recoveryPublicationCount(in checkpoint: HydraGoalCheckpoint) -> Int {
        checkpoint.publications.reduce(into: 0) { count, publication in
            switch publication.outcome {
            case .recoveryRequired, .abandoned, .closedWithoutMerge:
                count += 1
            case .inProgress, .finished:
                break
            }
        }
    }

    private static func buildSummaryText(
        recoveries: [Entry],
        checkpoints: [HydraGoalCheckpoint],
        needsReview: Int,
        paused: Int,
        unreadable: Int,
        recoveryTasks: Int,
        recoveryPublications: Int,
        inventoryFailure: String?
    ) -> String {
        if recoveries.isEmpty {
            return inventoryFailure ?? ""
        }
        if recoveries.count == 1, let entry = recoveries.first {
            if let checkpoint = entry.checkpoint {
                let objective = normalizedText(checkpoint.objective) ?? "Orphaned goal"
                let taskWord = recoveryTasks == 1 ? "task" : "tasks"
                let pubWord = recoveryPublications == 1 ? "publication" : "publications"
                if recoveryTasks > 0 && recoveryPublications > 0 {
                    return "\(objective): \(recoveryTasks) interrupted \(taskWord) and \(recoveryPublications) \(pubWord) need review."
                }
                if recoveryTasks > 0 {
                    let verb = recoveryTasks == 1 ? "needs" : "need"
                    return "\(objective): \(recoveryTasks) interrupted \(taskWord) \(verb) review."
                }
                if recoveryPublications > 0 {
                    let verb = recoveryPublications == 1 ? "needs" : "need"
                    return "\(objective): \(recoveryPublications) \(pubWord) \(verb) review."
                }
                if checkpoint.isPaused {
                    return "\(objective) is paused with worktrees preserved."
                }
                return "\(objective) has an orphaned checkpoint ready to review."
            }
            return normalizedText(entry.status) ?? "1 orphaned Hydra journal could not be read."
        }

        var parts: [String] = []
        if needsReview > 0 {
            let cpPhrase = needsReview == 1 ? "1 checkpoint needs review" : "\(needsReview) checkpoints need review"
            if recoveryTasks > 0 {
                let taskWord = recoveryTasks == 1 ? "task" : "tasks"
                parts.append("\(cpPhrase) across \(recoveryTasks) \(taskWord)")
            } else {
                parts.append(cpPhrase)
            }
        }
        if paused > 0 {
            parts.append("\(paused) paused")
        }
        if unreadable > 0 {
            let journalWord = unreadable == 1 ? "journal" : "journals"
            parts.append("\(unreadable) \(journalWord) unreadable")
        }
        if parts.isEmpty {
            return "Review \(recoveries.count) orphaned Hydra checkpoints."
        }
        return parts.joined(separator: ", ") + "."
    }
}

struct HydraRecoveryBannerState: Equatable, Sendable {
    private(set) var isCollapsed = false
    private(set) var acknowledgedSignature: HydraRecoveryBannerSummary.RecoverySignature?

    mutating func collapse(for signature: HydraRecoveryBannerSummary.RecoverySignature?) {
        guard let signature else { return }
        isCollapsed = true
        acknowledgedSignature = signature
    }

    mutating func expand() {
        isCollapsed = false
    }

    mutating func reconcile(with signature: HydraRecoveryBannerSummary.RecoverySignature?) {
        guard let signature else {
            isCollapsed = false
            acknowledgedSignature = nil
            return
        }
        guard isCollapsed else { return }
        guard let acknowledged = acknowledgedSignature else {
            acknowledgedSignature = signature
            return
        }
        let knownIDs = Set(acknowledged.recoveryIDs)
        let hasNewRecovery = !Set(signature.recoveryIDs).isSubset(of: knownIDs)
        let hasNewFailure = !acknowledged.hasInventoryFailure && signature.hasInventoryFailure
        if hasNewRecovery || hasNewFailure {
            isCollapsed = false
            acknowledgedSignature = nil
        } else {
            acknowledgedSignature = signature
        }
    }
}

enum HydraRecoveryMotion {
    static func transition(reduceMotion: Bool) -> AnyTransition {
        if reduceMotion {
            return .opacity
        }
        return .asymmetric(
            insertion: .scale(scale: 0.96, anchor: .top).combined(with: .opacity),
            removal: .scale(scale: 0.97, anchor: .top).combined(with: .opacity)
        )
    }

    static func animation(reduceMotion: Bool) -> Animation? {
        reduceMotion ? nil : .spring(response: 0.30, dampingFraction: 0.88)
    }

    static func pressScale(isPressed: Bool, reduceMotion: Bool) -> CGFloat {
        (!reduceMotion && isPressed) ? 0.97 : 1
    }

    static func topInset(hasSelectedThread: Bool) -> CGFloat {
        hasSelectedThread ? Chrome.chromeTopPadding + Chrome.capsuleHeight + 8 : Chrome.chromeTopPadding
    }

    static func leadingTrafficLightClearance(sidebarVisible: Bool, hasSelectedThread: Bool) -> CGFloat {
        (!sidebarVisible && !hasSelectedThread) ? Chrome.trafficLightsWidth + Chrome.trafficLightClearance : 0
    }

    static func detailTopClearance(isExpandedVisible: Bool, hasSelectedThread: Bool) -> CGFloat {
        (isExpandedVisible && !hasSelectedThread) ? 68 : 0
    }
}

struct OrphanHydraRecoveryBanner: View {
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage("performanceMode", store: CaptureRun.defaults ?? .standard) private var performanceMode = false

    let sidebarVisible: Bool
    var isCovered: Bool = false
    var onCollapseChange: ((Bool) -> Void)? = nil

    @State private var bannerState = HydraRecoveryBannerState()
    @State private var isShowingPopover = false
    @State private var isRetryingScan = false

    var body: some View {
        let entries = model.orphanHydraRecoveries.map(HydraRecoveryBannerSummary.Entry.init)
        let summary = HydraRecoveryBannerSummary(recoveries: entries, inventoryFailure: model.hydraInventoryFailure)
        let hasThread = model.selectedThreadID != nil

        Group {
            if summary.isVisible {
                Group {
                    if bannerState.isCollapsed {
                        collapsedPill(summary)
                            .transition(HydraRecoveryMotion.transition(reduceMotion: reduceMotion))
                    } else {
                        expandedBar(summary)
                            .padding(.leading, HydraRecoveryMotion.leadingTrafficLightClearance(
                                sidebarVisible: sidebarVisible,
                                hasSelectedThread: hasThread
                            ))
                            .transition(HydraRecoveryMotion.transition(reduceMotion: reduceMotion))
                    }
                }
                .frame(maxWidth: .infinity, alignment: bannerState.isCollapsed ? .topTrailing : .top)
                .padding(.horizontal, 16)
                .padding(.top, HydraRecoveryMotion.topInset(hasSelectedThread: hasThread))
                .animation(HydraRecoveryMotion.animation(reduceMotion: reduceMotion), value: bannerState.isCollapsed)
                .animation(HydraRecoveryMotion.animation(reduceMotion: reduceMotion), value: summary.isVisible)
            }
        }
        .onChange(of: summary.signature, initial: true) { _, signature in
            bannerState.reconcile(with: signature)
            if summary.totalCount == 0 {
                isShowingPopover = false
            }
        }
        .onChange(of: bannerState.isCollapsed, initial: true) { _, collapsed in
            onCollapseChange?(collapsed)
        }
        .onChange(of: isCovered) { _, covered in
            if covered { isShowingPopover = false }
        }
    }

    private func accentColor(for summary: HydraRecoveryBannerSummary) -> Color {
        summary.severity == .error ? Chrome.danger : Chrome.warning
    }

    private func expandedBar(_ summary: HydraRecoveryBannerSummary) -> some View {
        let accent = accentColor(for: summary)
        return HStack(spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(accent.opacity(0.14))
                    .overlay {
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .strokeBorder(accent.opacity(0.28), lineWidth: 0.75)
                    }
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(accent)
            }
            .frame(width: 28, height: 28)
            .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 7) {
                    Text(verbatim: summary.title)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(Chrome.primaryText)
                        .accessibilityAddTraits(.isHeader)

                    if !summary.badgeText.isEmpty {
                        Text(verbatim: summary.badgeText)
                            .font(.system(size: 11, weight: .semibold).monospacedDigit())
                            .foregroundStyle(accent)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background(
                                Capsule(style: .continuous)
                                    .fill(accent.opacity(0.14))
                            )
                            .overlay {
                                Capsule(style: .continuous)
                                    .strokeBorder(accent.opacity(0.24), lineWidth: 0.5)
                            }
                    }
                }

                Text(verbatim: summary.summaryText)
                    .font(.system(size: 12))
                    .foregroundStyle(Chrome.secondaryText)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)

                if let secondaryFailure = summary.secondaryFailureText {
                    Text(verbatim: secondaryFailure)
                        .font(.system(size: 11))
                        .foregroundStyle(Chrome.danger)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
            }
            .accessibilityElement(children: .combine)
            .accessibilityLabel(summary.barAccessibilityLabel)
            .accessibilityValue(summary.barAccessibilityValue)

            Spacer(minLength: 8)

            HStack(spacing: 6) {
                primaryActionButton(summary)
                collapseButton(summary)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .frame(maxWidth: 640)
        .floatingGlass(
            RoundedRectangle(cornerRadius: 16, style: .continuous),
            tint: accent.opacity(0.08),
            rim: accent.opacity(0.25)
        )
        .background { NoWindowDragArea() }
        .accessibilityElement(children: .contain)
    }

    @ViewBuilder
    private func primaryActionButton(_ summary: HydraRecoveryBannerSummary) -> some View {
        let action: () -> Void = {
            if summary.totalCount > 0 {
                isShowingPopover = true
            } else {
                rescanInventory()
            }
        }
        if performanceMode {
            Button(summary.primaryActionTitle, action: action)
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(summary.totalCount == 0 && isRetryingScan)
                .accessibilityLabel(summary.primaryActionAccessibilityLabel)
                .accessibilityHint(summary.primaryActionAccessibilityHint)
                .popover(isPresented: $isShowingPopover, arrowEdge: .bottom) {
                    OrphanHydraRecoveryPopover(summary: summary) {
                        isShowingPopover = false
                    }
                }
        } else {
            Button(summary.primaryActionTitle, action: action)
                .buttonStyle(.glassProminent)
                .controlSize(.small)
                .disabled(summary.totalCount == 0 && isRetryingScan)
                .accessibilityLabel(summary.primaryActionAccessibilityLabel)
                .accessibilityHint(summary.primaryActionAccessibilityHint)
                .popover(isPresented: $isShowingPopover, arrowEdge: .bottom) {
                    OrphanHydraRecoveryPopover(summary: summary) {
                        isShowingPopover = false
                    }
                }
        }
    }

    private func collapseButton(_ summary: HydraRecoveryBannerSummary) -> some View {
        Button {
            withAnimation(HydraRecoveryMotion.animation(reduceMotion: reduceMotion)) {
                bannerState.collapse(for: summary.signature)
            }
        } label: {
            Image(systemName: "chevron.up")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(Chrome.secondaryText)
                .frame(width: 24, height: 24)
                .contentShape(Circle())
        }
        .buttonStyle(HydraRecoveryPressButtonStyle(reduceMotion: reduceMotion))
        .help("Collapse recovery banner")
        .accessibilityLabel(summary.collapseAccessibilityLabel)
        .accessibilityHint(summary.collapseAccessibilityHint)
    }

    private func collapsedPill(_ summary: HydraRecoveryBannerSummary) -> some View {
        let accent = accentColor(for: summary)
        return ChromeCapsule {
            Button {
                if summary.totalCount > 0 {
                    isShowingPopover = true
                } else {
                    rescanInventory()
                }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(accent)
                        .accessibilityHidden(true)
                    Text(verbatim: summary.collapsedTitle)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(Chrome.primaryText)
                    if let countText = summary.collapsedCountText {
                        Text(verbatim: countText)
                            .font(.system(size: 11, weight: .semibold).monospacedDigit())
                            .foregroundStyle(accent)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1)
                            .background(
                                Capsule(style: .continuous)
                                    .fill(accent.opacity(0.16))
                            )
                    }
                }
                .padding(.horizontal, 9)
                .frame(height: Chrome.capsuleContentHeight)
                .contentShape(Capsule(style: .continuous))
            }
            .buttonStyle(HydraRecoveryPressButtonStyle(reduceMotion: reduceMotion))
            .disabled(summary.totalCount == 0 && isRetryingScan)
            .help(summary.collapsedPillAccessibilityHint)
            .accessibilityLabel(summary.collapsedPillAccessibilityLabel)
            .accessibilityHint(summary.collapsedPillAccessibilityHint)
            .popover(isPresented: $isShowingPopover, arrowEdge: .bottom) {
                OrphanHydraRecoveryPopover(summary: summary) {
                    isShowingPopover = false
                }
            }

            ChromeDivider()

            Button {
                withAnimation(HydraRecoveryMotion.animation(reduceMotion: reduceMotion)) {
                    bannerState.expand()
                }
            } label: {
                Image(systemName: "chevron.down")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(Chrome.secondaryText)
                    .frame(width: Chrome.capsuleContentHeight, height: Chrome.capsuleContentHeight)
                    .contentShape(Circle())
            }
            .buttonStyle(HydraRecoveryPressButtonStyle(reduceMotion: reduceMotion))
            .help("Expand recovery banner")
            .accessibilityLabel(summary.expandAccessibilityLabel)
            .accessibilityHint(summary.expandAccessibilityHint)
        }
    }

    private func rescanInventory() {
        guard !isRetryingScan else { return }
        isRetryingScan = true
        Task {
            _ = await model.reconcileHydraStartup()
            isRetryingScan = false
        }
    }
}

struct OrphanHydraRecoveryPopover: View {
    @Environment(AppModel.self) private var model
    let summary: HydraRecoveryBannerSummary
    let dismiss: () -> Void

    @State private var isRescanning = false

    private static let width: CGFloat = 480

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            PopoverScroll(maxHeight: 440, minHeight: 110) {
                VStack(alignment: .leading, spacing: 10) {
                    if let failure = summary.secondaryFailureText {
                        inventoryFailureStrip(failure)
                    }
                    ForEach(model.orphanHydraRecoveries) { recovery in
                        recoveryRow(recovery)
                    }
                }
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .frame(width: Self.width)
        .presentedChrome()
    }

    private var header: some View {
        let accent = summary.severity == .error ? Chrome.danger : Chrome.warning
        return HStack(alignment: .center, spacing: 10) {
            ZStack {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(accent.opacity(0.14))
                    .overlay {
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .strokeBorder(accent.opacity(0.28), lineWidth: 0.75)
                    }
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(accent)
            }
            .frame(width: 28, height: 28)
            .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(verbatim: summary.title)
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundStyle(Chrome.primaryText)
                        .accessibilityAddTraits(.isHeader)
                    if !summary.badgeText.isEmpty {
                        Text(verbatim: summary.badgeText)
                            .font(.system(size: 10.5, weight: .semibold).monospacedDigit())
                            .foregroundStyle(accent)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background(
                                Capsule(style: .continuous)
                                    .fill(accent.opacity(0.14))
                            )
                    }
                }
                if !summary.popoverSubtitle.isEmpty {
                    Text(verbatim: summary.popoverSubtitle)
                        .font(.system(size: 11.5))
                        .foregroundStyle(Chrome.secondaryText)
                        .lineLimit(2)
                }
            }

            Spacer(minLength: 8)

            if summary.inventoryFailure != nil {
                Button("Rescan") {
                    guard !isRescanning else { return }
                    isRescanning = true
                    Task {
                        _ = await model.reconcileHydraStartup()
                        isRescanning = false
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(isRescanning)
                .accessibilityHint("Rescans Hydra goal journals on disk.")
            }

            Button("Mission Control") {
                dismiss()
                model.isHydraMissionControlPresented = true
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .accessibilityHint("Opens Hydra Mission Control for full task dependency inspection.")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
    }

    private func inventoryFailureStrip(_ message: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.circle.fill")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(Chrome.danger)
                .accessibilityHidden(true)
            Text(verbatim: message)
                .font(.system(size: 11.5))
                .foregroundStyle(Chrome.primaryText)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Chrome.danger.opacity(0.10))
        )
        .overlay {
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(Chrome.danger.opacity(0.24), lineWidth: 0.75)
        }
        .accessibilityElement(children: .combine)
    }

    private func recoveryRow(_ recovery: AppModel.OrphanHydraRecovery) -> some View {
        let isWorking = model.orphanHydraActionsInProgress.contains(recovery.id)
        return VStack(alignment: .leading, spacing: 6) {
            if let checkpoint = recovery.checkpoint {
                HydraGoalRecoveryView(
                    checkpoint: checkpoint,
                    onCancel: { Task { await model.cancelOrphanHydraGoal(checkpoint) } },
                    onVerifyPublication: { operationID, requestURL in
                        await model.reconcileOrphanHydraPublication(checkpoint, operationID: operationID, requestURL: requestURL)
                    },
                    onInspect: { await model.inspectOrphanHydraGoal(checkpoint) },
                    onPreserve: { Task { await model.preserveOrphanHydraGoal(checkpoint) } },
                    isWorking: isWorking,
                    surface: .embedded
                )
                .id(checkpoint.id)
                if let status = recovery.status {
                    Label(status, systemImage: "info.circle")
                        .font(.caption)
                        .foregroundStyle(Chrome.secondaryText)
                        .padding(.horizontal, 4)
                }
            } else {
                unreadableJournalCard(recovery, isWorking: isWorking)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func unreadableJournalCard(_ recovery: AppModel.OrphanHydraRecovery, isWorking: Bool) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: "doc.badge.gearshape")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Chrome.warning)
                    .accessibilityHidden(true)
                Text("Unavailable journal")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(Chrome.primaryText)
                    .accessibilityAddTraits(.isHeader)
                Spacer(minLength: 4)
                Text("Journal")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(Chrome.warning)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(Capsule(style: .continuous).fill(Chrome.warning.opacity(0.14)))
            }

            Text("Hydra journal \(recovery.id.uuidString)")
                .font(.caption.monospaced())
                .foregroundStyle(Chrome.secondaryText)
                .textSelection(.enabled)

            if let status = recovery.status {
                Text(verbatim: status)
                    .font(.caption)
                    .foregroundStyle(Chrome.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack {
                if isWorking {
                    ProgressView("Reading Hydra journal")
                        .controlSize(.small)
                } else {
                    Button("Refresh checkpoint") {
                        Task { await model.refreshOrphanHydraGoal(recovery.id) }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .accessibilityHint("Reloads this orphaned Hydra journal from disk.")
                }
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Chrome.overlay(0.04))
        )
        .overlay {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Chrome.warning.opacity(0.24), lineWidth: 1)
        }
        .accessibilityElement(children: .contain)
    }
}

private struct HydraRecoveryPressButtonStyle: ButtonStyle {
    let reduceMotion: Bool
    @State private var isHovered = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background {
                if isHovered {
                    Capsule(style: .continuous)
                        .fill(Chrome.overlay(0.07))
                }
            }
            .scaleEffect(HydraRecoveryMotion.pressScale(isPressed: configuration.isPressed, reduceMotion: reduceMotion))
            .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: configuration.isPressed)
            .onHover { isHovered = $0 }
    }
}
