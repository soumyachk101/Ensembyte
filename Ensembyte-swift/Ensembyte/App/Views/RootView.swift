/**
 * [INPUT]: Uses the app library state, selected workspace, runtime registry, recovery actions, and active Debug fixture.
 * [OUTPUT]: Presents the workspace, recovery status, and global feedback. Prebuilds hidden chat hosts only for existing runtimes and reports host lifecycle events to the displayed Debug fixture.
 * [POS]: Keeps library recovery and orphaned Hydra checkpoints accessible above the workspace.
 * [PROTOCOL]: Update this header on change, then check AGENTS.md
 */
import AppKit
import SwiftUI

// MARK: - AgentActivityOverview

struct AgentActivityOverview: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        ScrollViewReader { proxy in
            activityScrollView(proxy)
        }
    }

    private func activityScrollView(_ proxy: ScrollViewProxy) -> some View {
        ScrollView {
            VStack(spacing: 22) {
                HydraMissionControlView(scrollProxy: proxy).frame(maxWidth: 680)
                if activeThreadGroups.isEmpty {
                    emptyState
                } else {
                    ForEach(activeThreadGroups) { group in
                        ChromeSection(title: group.threadTitle) {
                            ChromeCard {
                                ForEach(group.heads) { info in
                                    if info != group.heads.first { ChromeRowDivider() }
                                    AgentHeadRow(info: info)
                                }
                            }
                        }
                        .frame(maxWidth: 580)
                    }
                }
            }
            .padding(.horizontal, 48)
            .padding(.vertical, 24)
        }
        .scrollIndicators(.never)
        .scrollBounceBehavior(.basedOnSize)
    }

    private var emptyState: some View {
        VStack(spacing: 12) {
            Image(systemName: "antenna.radiowaves.left.and.right")
                .font(.system(size: 36, weight: .light))
                .foregroundStyle(Chrome.secondaryText)
            Text("No active agents")
                .font(.system(size: 15))
                .foregroundStyle(Chrome.secondaryText)
            Text("Active Hydra heads across all projects will appear here.")
                .font(.system(size: 12))
                .foregroundStyle(Chrome.secondaryText.opacity(0.6))
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 60)
    }

    private var activeThreadGroups: [HydraThreadGroup] {
        // The groups are the library's, revision-cached on the model: one head's write
        // costs that head's cell, not a rescan of every thread and team.
        model.hydraActivityGroups().compactMap { group in
            let heads = group.headIDs.compactMap { headID -> HydraHeadDisplayInfo? in
                guard let thread = model.thread(headID), let info = thread.hydra else { return nil }
                let liveInfo = HydraLiveInfo.shown(info, model.existingRuntime(for: headID))
                return HydraHeadDisplayInfo(
                    id: headID,
                    persona: liveInfo.persona,
                    displayName: liveInfo.displayName,
                    task: liveInfo.task,
                    status: liveInfo.status,
                    activity: liveInfo.activity,
                    toolCalls: liveInfo.toolCalls,
                    startedAt: liveInfo.startedAt,
                    finishedAt: liveInfo.finishedAt,
                    summary: liveInfo.summary,
                    kind: liveInfo.kind
                )
            }
            guard !heads.isEmpty else { return nil }
            return HydraThreadGroup(
                threadID: group.threadID,
                threadTitle: group.threadTitle,
                heads: heads
            )
        }
    }
}

private struct HydraThreadGroup: Identifiable {
    var id: UUID { threadID }
    let threadID: UUID
    let threadTitle: String
    let heads: [HydraHeadDisplayInfo]
}

private struct HydraHeadDisplayInfo: Identifiable, Equatable {
    let id: UUID
    let persona: HydraPersona
    let displayName: String
    let task: String
    let status: HydraHeadInfo.Status
    let activity: String?
    let toolCalls: Int
    let startedAt: Date
    let finishedAt: Date?
    let summary: String?
    let kind: HydraHeadInfo.Kind
}

private struct AgentHeadRow: View {
    let info: HydraHeadDisplayInfo

    var body: some View {
        let isRunning = info.status == .running
        HStack(alignment: .top, spacing: 12) {
            HydraGlyph(persona: info.persona, size: 22, isRunning: isRunning, status: isRunning ? nil : info.status)

            VStack(alignment: .leading, spacing: 3) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(verbatim: info.displayName)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.primary)

                    statusBadge

                    if isRunning {
                        MiniSpinner(cellSize: 2.2)
                    }

                    Spacer(minLength: 4)

                    // A head at work ticks its own label once a second off the timeline; a
                    // finished one stays static.
                    if isRunning {
                        TimelineView(.periodic(from: .now, by: 1)) { context in
                            elapsedLabel(now: context.date)
                        }
                    } else {
                        elapsedLabel(now: .now)
                    }
                }

                if !info.task.isEmpty {
                    Text(verbatim: info.task)
                        .font(.system(size: 11))
                        .foregroundStyle(Chrome.secondaryText)
                        .lineLimit(2)
                        .truncationMode(.tail)
                }

                if isRunning, let activity = info.activity, !activity.isEmpty {
                    Text(verbatim: activity)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(Chrome.secondaryText.opacity(0.85))
                        .lineLimit(1)
                        .truncationMode(.tail)
                }

                if info.toolCalls > 0 {
                    HStack(spacing: 4) {
                        Text("\(info.toolCalls) step\(info.toolCalls == 1 ? "" : "s")")
                            .font(.system(size: 10).monospacedDigit())
                            .foregroundStyle(Chrome.secondaryText.opacity(0.7))
                        if isRunning {
                            Text("· elapsed")
                                .font(.system(size: 10))
                                .foregroundStyle(Chrome.secondaryText.opacity(0.5))
                        }
                    }
                }
            }

            Spacer(minLength: 8)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 11)
    }

    @ViewBuilder
    private var statusBadge: some View {
        let (text, color): (String, Color) = switch info.status {
        case .running: ("working", Chrome.accent)
        case .completed: ("done", Chrome.success)
        case .failed: ("failed", Chrome.danger)
        case .stopped: ("stopped", Chrome.secondaryText)
        }
        Text(verbatim: text)
            .font(.system(size: 10, weight: .medium))
            .foregroundStyle(color)
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(
                Capsule(style: .continuous)
                    .fill(color.opacity(0.15))
            )
    }

    /// The head's lifetime: a running label walks forward once a second off the
    /// timeline's date; a finished one is static, measured to its `finishedAt`.
    private func elapsedLabel(now: Date) -> some View {
        let seconds = info.status == .running
            ? Int(now.timeIntervalSince(info.startedAt))
            : (info.finishedAt.map { Int($0.timeIntervalSince(info.startedAt)) } ?? 0)
        let text: String = {
            guard seconds > 0 else { return "" }
            if seconds < 60 { return "\(seconds)s" }
            return "\(seconds / 60)m \(seconds % 60)s"
        }()
        return Text(verbatim: text)
            .font(.system(size: 11).monospacedDigit())
            .foregroundStyle(Chrome.secondaryText.opacity(0.6))
            .frame(minWidth: 32, alignment: .trailing)
    }
}

// MARK: - WelcomeView with activity toggle

struct WelcomeView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var showsActivity = false

    var body: some View {
        ScrollView {
            VStack(spacing: 30) {
                VStack(spacing: 14) {
                    Image(nsImage: NSApp.applicationIconImage)
                        .resizable()
                        .frame(width: 104, height: 104)
                    Text("Ensembyte")
                        .font(.system(size: 34, weight: .semibold))
                    Text("The coding app by Soumya Chakraborty. A calm, native home for your coding agents.")
                        .font(.system(size: 15))
                        .foregroundStyle(Chrome.secondaryText)
                }

                viewToggle

                if showsActivity {
                    AgentActivityOverview()
                        .transition(
                            reduceMotion ? .identity : .asymmetric(
                                insertion: .scale(scale: 0.95).combined(with: .opacity),
                                removal: .scale(scale: 0.96).combined(with: .opacity)
                            )
                        )
                } else {
                    welcomeContent
                        .transition(
                            reduceMotion ? .identity : .asymmetric(
                                insertion: .scale(scale: 0.95).combined(with: .opacity),
                                removal: .scale(scale: 0.96).combined(with: .opacity)
                            )
                        )
                }
            }
            .padding(48)
            .frame(maxWidth: .infinity)
            .animation(Chrome.panelSlide, value: showsActivity)
        }
        .scrollIndicators(.never)
        .scrollBounceBehavior(.basedOnSize)
    }

    private var viewToggle: some View {
        ChromeSection(title: "View") {
            ChromeCard {
                ChromeSegmentedPicker(
                    options: [
                        ChromeSegmentedOption(value: false, title: "Welcome", symbol: "house"),
                        ChromeSegmentedOption(value: true, title: "Agent Activity", symbol: "antenna.radiowaves.left.and.right"),
                    ],
                    selection: $showsActivity
                )
                .padding(.vertical, 4)
            }
        }
        .frame(maxWidth: 480)
    }

    private var welcomeContent: some View {
        @Bindable var settings = model.settings
        return VStack(spacing: 30) {
            VStack(spacing: 10) {
                HStack(spacing: 10) {
                    Button {
                        model.chooseProjectFolder()
                    } label: {
                        Label("Add a project", systemImage: "folder.badge.plus")
                            .padding(.horizontal, 6)
                    }
                    .buttonStyle(.glassProminent)
                    .controlSize(.extraLarge)
                    Button {
                        GitHubClonePanel.shared.present(model: model)
                    } label: {
                        Label {
                            Text("Clone from GitHub")
                        } icon: {
                            Image("mcp-github").resizable().scaledToFit()
                                .frame(width: 16, height: 16)
                        }
                        .padding(.horizontal, 6)
                    }
                    .buttonStyle(.glass)
                    .controlSize(.extraLarge)
                }
                Text("Or drop a folder anywhere in this window.")
                    .font(.system(size: 12))
                    .foregroundStyle(Chrome.secondaryText)
            }
            ChromeSection(title: "Activity list") {
                ChromeCard {
                    ChromeRow(title: "Project mark", detail: settings.activityThreadStyle.detail) {
                        ChromeVisualPicker(options: ActivityThreadStyle.allCases.map { ($0, $0.title) }, selection: $settings.activityThreadStyle) { style in
                            Image(systemName: style == .icon ? "list.bullet" : "text.alignleft")
                        }
                    }
                }
            }
            .frame(maxWidth: 480)
            ChromeSection(title: "Providers") {
                ProviderChecklist()
            }
            .frame(maxWidth: 480)
        }
        .transition(.softAppear)
    }
}

struct RootView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var detailSize: CGSize = .zero
    /// The width the browser section held when its edge was grabbed, the anchor every
    /// drag translation measures against.
    @State private var browserDragStart: CGFloat = 0
    /// The width the drag is holding right now: written per event, committed to settings
    /// only on release, so a drag costs one defaults write, not one per frame.
    @State private var liveBrowserWidth: CGFloat?
    /// The width the IDE section held when its edge was grabbed, the anchor every
    /// drag translation measures against.
    @State private var ideDragStart: CGFloat = 0
    /// The width the drag is holding right now: written per event, committed to settings
    /// only on release, so a drag costs one defaults write, not one per frame.
    @State private var liveIDEWidth: CGFloat?
    /// The voice stage's arrival, 0 hidden to 1 covering the chat, and whether it is drawn.
    @State private var voiceReveal: CGFloat = 0
    @State private var voiceStageShown = false
    @State private var isShowingOrphanHydraRecovery = false

    var body: some View {
        @Bindable var model = model
        let sidebar = model.sidebar
        // Settings takes the window over: its page list stands in the sidebar's place and
        // the page fills the detail pane. The chats stay laid out underneath, out of sight
        // and out of reach, so going back finds the thread, its scroll and the sidebar as
        // they were.
        let settingsShown = SettingsNavigation.shared.isPresented
        // With the sidebar floating, the collapsed column hands its list to a panel over
        // the chat rather than the toolbar popover; only-floating drops the column altogether.
        let onlyFloats = model.settings.sidebarFloats && model.settings.sidebarOnlyFloats
        let floats = model.settings.sidebarFloats && (onlyFloats || !sidebar.isVisible) && !settingsShown
        // The section follows the open thread's own runtime, not a global flag, so it
        // stays closed in a thread whose flag was never flipped and reopens where it
        // was left. No thread selected means no runtime to observe, hence off.
        let browserSectionOn = model.selectedThreadID.map { model.runtime(for: $0).isBrowserSectionVisible } ?? false
        let ideSectionOn = model.selectedThreadID.map { model.runtime(for: $0).isIDESectionVisible } ?? false
        HStack(spacing: 0) {
            ZStack(alignment: .leading) {
                // The rows are laid out at the sidebar's width once, and the slide moves the clip
                // alone, so no row re-wraps per frame.
                SidebarView()
                    .frame(width: sidebar.width)
                    .frame(width: onlyFloats ? 0 : sidebar.renderedWidth, alignment: .trailing)
                    .clipped()
                    .onGeometryChange(for: CGFloat.self, of: { $0.size.width }) { sidebar.noteLaidOutWidth($0) }
                    .overlay(alignment: .trailing) {
                        SidebarResizeHandle(
                            isActive: !onlyFloats && sidebar.isVisible && !settingsShown,
                            onBegin: { sidebar.beginDrag() },
                            onChange: { sidebar.drag(by: $0) },
                            onEnd: { sidebar.endDrag() }
                        )
                        .frame(width: SidebarResizeHandle.hitWidth)
                        .padding(.top, Chrome.trafficLightTop + Chrome.trafficLightDiameter)
                    }
                    .opacity(settingsShown ? 0 : 1)
                    .allowsHitTesting(!settingsShown)
                    .accessibilityHidden(settingsShown)
                if settingsShown {
                    SettingsSidebar()
                        .frame(width: settingsSidebarWidth)
                        .transition(.offset(x: -16).combined(with: .opacity))
                }
            }
            .frame(width: settingsShown ? settingsSidebarWidth : nil, alignment: .leading)

            ZStack {
                DetailView()
                    .frame(minWidth: 0, maxWidth: .infinity)
                    // The stage has no fill of its own on the glass: what it covers fades out
                    // and only the window shows through.
                    .opacity(1 - voiceReveal)
                    .overlay {
                        if voiceStageShown {
                            VoiceStage(reveal: voiceReveal)
                        }
                    }
                    // The sheet keeps to its own bounds. A conversation gliding sideways to make
                    // room for a panel (`ReserveSlide` carries it on an offset), a panel settling
                    // into a corner of a pane that just changed size, and rows re-wrapping in a
                    // live resize all reach past the sheet for a few frames, and drew over the
                    // sidebar or off the window's edge until they landed.
                    .clipped()
                    .onGeometryChange(for: CGSize.self, of: { $0.size }) { detailSize = $0 }
                    .overlay(alignment: .topLeading) {
                        if floats, detailSize != .zero {
                            FloatingSidebarPanel(area: detailSize, canClose: !onlyFloats) { sidebar.toggle() }
                                .transition(.scale(scale: 0.94).combined(with: .opacity))
                        }
                    }
                    .animation(Chrome.panelSlide, value: floats)
                if settingsShown {
                    SettingsDetail()
                        .transition(.offset(x: 16).combined(with: .opacity))
                }
            }
            .padding(.leading, settingsShown || (sidebar.isVisible && !onlyFloats) ? 0 : Chrome.sheetInset)
            // When the section sits behind the chat, the column ends at the section's edge,
            // so the sheet's trailing inset is what separates them.
            .padding(.trailing, (browserSectionOn || ideSectionOn) && !settingsShown ? 0 : Chrome.sheetInset)
            .padding(.vertical, Chrome.sheetInset)

            // The browser's own column: an opaque section beside the chat, sized by the
            // persisted width and resized live by its leading edge. Only beside the chat,
            // never under a settings page.
            if browserSectionOn && !settingsShown {
                BrowserSectionView()
                    .frame(width: liveBrowserWidth ?? model.settings.browserSectionWidth)
                    .frame(maxHeight: .infinity)
                    .padding(.top, Chrome.sheetInset)
                    .padding(.bottom, Chrome.sheetInset)
                    .overlay(alignment: .leading) {
                        // The section's left edge: dragging left widens it, so the handle's
                        // (window-space) translation is inverted from the sidebar's.
                        SidebarResizeHandle(
                            isActive: true,
                            onBegin: { browserDragStart = model.settings.browserSectionWidth },
                            onChange: { translation in
                                liveBrowserWidth = min(960, max(280, browserDragStart - translation))
                            },
                            onEnd: {
                                if let live = liveBrowserWidth {
                                    model.settings.browserSectionWidth = live
                                }
                                liveBrowserWidth = nil
                                browserDragStart = 0
                            }
                        )
                        .frame(width: SidebarResizeHandle.hitWidth)
                        .padding(.top, Chrome.trafficLightTop + Chrome.trafficLightDiameter)
                    }
                    .transition(.opacity)
            }

            // The IDE's own column: an opaque section beside the chat, sized by the
            // persisted width and resized live by its leading edge. Only beside the chat,
            // never under a settings page.
            if ideSectionOn && !settingsShown {
                IDESectionView()
                    .frame(width: liveIDEWidth ?? model.settings.ideSectionWidth)
                    .frame(maxHeight: .infinity)
                    .padding(.top, Chrome.sheetInset)
                    .padding(.bottom, Chrome.sheetInset)
                    .overlay(alignment: .leading) {
                        // The section's left edge: dragging left widens it, so the handle's
                        // (window-space) translation is inverted from the sidebar's.
                        SidebarResizeHandle(
                            isActive: true,
                            onBegin: { ideDragStart = model.settings.ideSectionWidth },
                            onChange: { translation in
                                liveIDEWidth = min(960, max(280, ideDragStart - translation))
                            },
                            onEnd: {
                                if let live = liveIDEWidth {
                                    model.settings.ideSectionWidth = live
                                }
                                liveIDEWidth = nil
                                ideDragStart = 0
                            }
                        )
                        .frame(width: SidebarResizeHandle.hitWidth)
                        .padding(.top, Chrome.trafficLightTop + Chrome.trafficLightDiameter)
                    }
                    .transition(.opacity)
            }
        }
        .animation(Chrome.panelSlide, value: browserSectionOn || ideSectionOn)
        // A hidden section's web view stops loading (its tabs are kept) and resumes where
        // the user left it on the way back; a thread switch moves with this the same way.
        .onChange(of: browserSectionOn) { _, on in
            if let thread = model.selectedThreadID {
                if on { model.browser.resume(in: thread) } else { model.browser.pause(in: thread) }
            }
        }
        // While the sidebar is hidden, dragging the window's leading edge pulls it back out.
        .overlay(alignment: .leading) {
            SidebarResizeHandle(
                isActive: !onlyFloats && !sidebar.isVisible && !settingsShown,
                onBegin: { sidebar.beginDrag() },
                onChange: { sidebar.drag(by: $0) },
                onEnd: { sidebar.endDrag() }
            )
            .frame(width: SidebarResizeHandle.hitWidth)
            .padding(.top, Chrome.trafficLightTop + Chrome.trafficLightDiameter)
        }
        // Going to another thread from Settings (⌘1 to ⌘9, a new thread, the palette, a
        // notification) leaves Settings for it. Not the first selection: the library loads
        // after launch and restores the last thread then, which must not close a Settings
        // page a relaunch opened on purpose. The palette and notifications go back
        // themselves for that case.
        .onChange(of: model.selectedThreadID) { old, _ in
            if old != nil { WindowManager.shared.hideSettings() }
        }
        .background { WindowBackdrop(opacity: model.settings.backdropOpacity, wallpaper: WallpaperStore.shared.image) }
        .background { WindowChromeConfigurator(sidebarVisible: settingsShown || sidebar.holdsTrafficLights, sidebarDragging: sidebar.isDragging) }
        // Clipped after the backdrop is painted, so the glass and its edge stop at the window's own curve.
        .clipShape(RoundedRectangle(cornerRadius: Chrome.windowCornerRadius, style: .continuous))
        .ignoresSafeArea()
        .coordinateSpace(.named(GenieAnimator.coordinateSpace))
        .overlay { GenieLayer() }
        .overlay { RowGlideLayer() }
        .sheet(isPresented: $model.isHydraMissionControlPresented) {
            VStack(alignment: .trailing, spacing: 8) {
                Button("Done") { model.isHydraMissionControlPresented = false }
                    .keyboardShortcut(.cancelAction)
                ScrollViewReader { proxy in
                    ScrollView { HydraMissionControlView(focusesOnEntry: true, scrollProxy: proxy) }
                }
            }
            .padding(18)
            .frame(minWidth: 510, idealWidth: 680, minHeight: 360, idealHeight: 540)
        }
        .overlay {
            if model.isCommandPalettePresented {
                CommandPalette()
            }
        }
        .safeAreaInset(edge: .top, spacing: 0) {
            if let message = model.libraryRecovery?.reason.message ?? model.libraryStartupError {
                libraryRecoveryBanner(message)
            } else {
                orphanHydraRecoveryBanner
            }
        }
        .overlay(alignment: .bottom) {
            if let toast = model.toast {
                ToastPill(message: toast.message)
                    .padding(.bottom, 24)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(Chrome.panelSlide, value: model.toast?.id)
        .onChange(of: model.voice.stageOpen, initial: true) { _, open in
            if open {
                voiceStageShown = true
                withAnimation(reduceMotion ? nil : VoiceStageMetrics.enter) { voiceReveal = 1 }
            } else if reduceMotion {
                voiceReveal = 0
                voiceStageShown = false
            } else {
                withAnimation(VoiceStageMetrics.exit) {
                    voiceReveal = 0
                } completion: {
                    if !model.voice.stageOpen { voiceStageShown = false }
                }
            }
        }
        .dropDestination(for: URL.self) { urls, _ in
            handleDrop(urls)
        }
        .alert(
            model.alert?.title ?? "",
            isPresented: Binding(
                get: { model.alert != nil },
                set: { if !$0 { model.alert = nil } }
            ),
            presenting: model.alert
        ) { _ in
            Button("OK", role: .cancel) {}
        } message: { alert in
            Text(alert.message)
        }
    }

    private func libraryRecoveryBanner(_ message: String) -> some View {
        HStack(spacing: 12) {
            Image(systemName: "exclamationmark.triangle")
                .foregroundStyle(Chrome.danger)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text("Library recovery").font(.headline)
                Text(message).font(.caption)
            }
            Spacer()
            Button("Show library files") { model.showLibraryFiles() }
            Button("Retry") { Task { await model.bootstrap() } }
            if model.libraryRecovery?.canRestore == true {
                Button("Restore backup") { Task { await model.restoreLibraryBackup() } }
            }
        }
        .padding(12)
        .background(.regularMaterial)
        .disabled(model.isRecoveringLibrary)
    }

    @ViewBuilder
    private var orphanHydraRecoveryBanner: some View {
        let recoveries = model.orphanHydraRecoveries
        if !recoveries.isEmpty || model.hydraInventoryFailure != nil {
            HStack(spacing: 12) {
                Label("Hydra recovery", systemImage: "exclamationmark.triangle").font(.headline)
                if let failure = model.hydraInventoryFailure {
                    Text(failure).font(.caption)
                }
                Spacer()
                if !recoveries.isEmpty {
                    Button("Review orphaned checkpoints (\(recoveries.count))") {
                        isShowingOrphanHydraRecovery = true
                    }
                    .popover(isPresented: $isShowingOrphanHydraRecovery) {
                        ScrollView {
                            VStack(alignment: .leading, spacing: 12) {
                                ForEach(model.orphanHydraRecoveries) { recovery in
                                    orphanHydraRecoveryRow(recovery)
                                }
                            }
                            .padding(12)
                        }
                        .frame(width: 460, height: 320)
                    }
                }
            }
            .padding(12)
            .background(.regularMaterial)
        }
    }

    private func orphanHydraRecoveryRow(_ recovery: AppModel.OrphanHydraRecovery) -> some View {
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
                    isWorking: isWorking
                )
                .id(checkpoint.id)
            } else {
                Text("Hydra journal \(recovery.id.uuidString)")
                    .font(.caption.monospaced())
                    .textSelection(.enabled)
            }
            if let status = recovery.status {
                Text(status).font(.caption).foregroundStyle(.secondary)
            }
            if recovery.checkpoint == nil {
                if isWorking {
                    ProgressView("Reading Hydra journal").controlSize(.small)
                } else {
                    Button("Refresh checkpoint") { Task { await model.refreshOrphanHydraGoal(recovery.id) } }
                        .controlSize(.small)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @discardableResult
    private func handleDrop(_ urls: [URL]) -> Bool {
        var folders: [URL] = []
        var files: [URL] = []
        for url in urls {
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) else { continue }
            if isDirectory.boolValue { folders.append(url) } else { files.append(url) }
        }
        var lastProject: Project?
        for folder in folders { lastProject = model.addProject(at: folder) }
        if let lastProject { model.newThread(in: lastProject) }
        if !files.isEmpty {
            // With no thread selected, a dropped file would vanish. Open a thread the way a
            // dropped folder does — in the current project — and attach to it.
            let threadID: UUID? = model.selectedThreadID ?? {
                guard model.newThread(in: model.currentProject) != nil else {
                    model.showToast("No thread open to attach the files to — open a project first")
                    return nil
                }
                return model.selectedThreadID
            }()
            if let threadID {
                Storage.attach(files.map(AttachmentSource.file), to: Bindable(model.runtime(for: threadID)).draft.attachments)
            }
        }
        return !folders.isEmpty || !files.isEmpty
    }

    /// The Settings page list keeps the chat sidebar's width, so the swap leaves the page
    /// edge where the chat's was, but never narrower than its longest row needs.
    private var settingsSidebarWidth: CGFloat {
        max(model.sidebar.width, 212)
    }
}

/// A short notice floating over the window: glass, one or two lines, never in the way of a click.
struct ToastPill: View {
    let message: String

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "info.circle")
                .font(.system(.callout))
                .foregroundStyle(Chrome.secondaryText)
            Text(verbatim: message)
                .font(.system(.callout))
                .foregroundStyle(Chrome.primaryText)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 9)
        .frame(maxWidth: 560)
        .chromeGlassFieldCapsule()
        .allowsHitTesting(false)
        .accessibilityElement(children: .combine)
    }
}

/// Whether the chat column a view sits in is the one on screen. The columns of the threads
/// visited last stay built behind the selected one (see `ThreadColumns`), so a view that
/// would react to appearing or disappearing reacts to this instead.
extension EnvironmentValues {
    @Entry var chatColumnIsShown = true
}

struct DetailView: View {
    @Environment(AppModel.self) private var model
    @Environment(WindowLiveResize.self) private var liveResize
    /// Threads whose columns are built behind the selection, ahead of a click on them.
    @State private var prebuilt: [UUID] = []
    @State private var hasPrebuiltTopRows = false
    /// `kCGAnyInputEventType`, which Quartz leaves out of the Swift enum.
    private static let anyInput = CGEventType(rawValue: ~0)!

    var body: some View {
        if let threadID = model.selectedThreadID, model.thread(threadID) != nil {
            let running = Set(model.liveRuntimes.compactMap { $0.isRunning ? $0.threadID : nil })
            ThreadColumns(
                threadID: threadID, prebuilt: prebuilt, running: running,
                runtimeEvictionRevision: model.runtimeEvictionRevision,
                isCovered: SettingsNavigation.shared.isPresented, model: model, liveResize: liveResize
            )
                .onChange(of: threadID) { _, _ in prebuilt = [] }
                .task(id: threadID) {
                    // The neighbours, and at launch the sidebar's top rows, one at a time, once
                    // the reader has settled on the thread and nothing streams in it: each is a
                    // frame's worth of building.
                    try? await Task.sleep(for: .milliseconds(1500))
                    var candidates = model.neighbors(of: threadID)
                    if !hasPrebuiltTopRows {
                        hasPrebuiltTopRows = true
                        candidates += model.sidebarThreads.prefix(ThreadColumns.topRowsBuiltAtLaunch).map(\.id)
                    }
                    for id in candidates where !Task.isCancelled {
                        // Never under the reader's hands: a build holds the main thread for a
                        // frame or a few, which a keystroke would wait on.
                        while !Task.isCancelled, CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: Self.anyInput) < 1 {
                            try? await Task.sleep(for: .milliseconds(300))
                        }
                        guard !Task.isCancelled, model.selectedThreadID == threadID,
                              model.existingRuntime(for: threadID)?.isRunning != true else { return }
                        guard !prebuilt.contains(id), ThreadColumns.canPrebuild(id, model: model) else { continue }
                        prebuilt.append(id)
                        try? await Task.sleep(for: .milliseconds(400))
                    }
                }
        } else {
            Group {
                if model.projects.isEmpty {
                    WelcomeView()
                } else {
                    NoThreadView()
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .detailSheet()
            .transition(.opacity)
        }
    }
}

/// The chat column, hosted on its own per thread. The columns of the threads visited last
/// stay in the pane, hidden, so switching back to one is a change of visibility rather
/// than a rebuild of the timeline, the composer and the panels: the rows of a long thread
/// took a quarter of a second to build each time. Hosting each column apart also keeps
/// every view tree small: SwiftUI walks a tree whole whenever a focusable view appears in
/// it or the pointer moves over it. Hidden rather than detached, because a hosting view
/// taken out of the window disappears to its views, and every task of the column starts
/// over when it comes back.
struct ThreadColumns: NSViewRepresentable {
    /// How many of the sidebar's top rows are built behind the first thread shown.
    static let topRowsBuiltAtLaunch = 6

    let threadID: UUID
    let prebuilt: [UUID]
    /// Threads with a turn under way. A hidden column of one goes: its rows would stream
    /// unseen, at the same cost as on screen.
    let running: Set<UUID>
    /// A changed value invalidates the representable so the hidden-column sweep runs without a selection change.
    let runtimeEvictionRevision: UInt64
    /// Settings is over the pane: the columns go hidden once it has faded in, so none of
    /// their buttons answers a chord meant for a page.
    let isCovered: Bool
    let model: AppModel
    let liveResize: WindowLiveResize

    func makeNSView(context: Context) -> NSView {
        #if DEBUG
        if InteractivePerformanceFixture.active != nil {
            let pane = BenchmarkPane()
            pane.coordinator = context.coordinator
            return pane
        }
        #endif
        return NSView()
    }

    func updateNSView(_ pane: NSView, context: Context) {
        let columns = context.coordinator
        columns.cover(pane, isCovered)
        columns.show(threadID, in: pane, model: model, liveResize: liveResize)
        #if DEBUG
        let probe = InteractivePerformanceFixture.active?.threadHostProbe(in: pane.window)
        probe?.observe(revision: runtimeEvictionRevision, in: pane)
        #endif
        columns.dropHidden(where: { running.contains($0) || model.thread($0) == nil || model.existingRuntime(for: $0) == nil })
        columns.prebuild(prebuilt, in: pane, model: model, liveResize: liveResize)
    }

    @MainActor
    fileprivate static func canPrebuild(_ id: UUID, model: AppModel) -> Bool {
        guard id != model.selectedThreadID, let thread = model.thread(id), !thread.isArchived, !thread.isInPanel,
              let runtime = model.existingRuntime(for: id) else { return false }
        return !runtime.isRunning
    }

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    #if DEBUG
    private final class BenchmarkPane: NSView {
        weak var coordinator: Coordinator?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            coordinator?.registerBenchmarkHosts(in: self)
        }
    }
    #endif

    @MainActor final class Coordinator {
        /// How many columns stay built behind the shown one.
        private static let keptLimit = 8
        /// Hidden columns keep the size they were built at and take the pane's size only
        /// when shown: resizing every hidden column per frame during a sidebar slide or
        /// live resize is what made them lag.
        private var columns: [UUID: FrameHostingView] = [:]
        /// The threads with a column, the one to drop first at the front and the shown one
        /// last. A column built ahead of a click goes in at the front: it is the first to
        /// make room for the columns the reader has been to.
        private var order: [UUID] = []
        private var shown: UUID?
        /// What was asked for ahead of a click, so a column dropped since is not built over
        /// and over on every update.
        private var requested: Set<UUID> = []
        /// Columns dropped, kept until the switch that dropped them has been drawn: taking
        /// a view tree down costs a frame's worth of time, better spent after the frame.
        private var retired: [FrameHostingView] = []
        private var retirement: Task<Void, Never>?
        private var covering: Task<Void, Never>?

        /// Hides the pane once Settings has faded in over it, and shows it the moment
        /// Settings starts to go, so the chat fades back in under it.
        func cover(_ pane: NSView, _ isCovered: Bool) {
            guard isCovered else {
                covering?.cancel()
                covering = nil
                pane.isHidden = false
                return
            }
            guard !pane.isHidden, covering == nil else { return }
            covering = Task { [weak pane] in
                try? await Task.sleep(for: .milliseconds(450))
                guard !Task.isCancelled else { return }
                pane?.isHidden = true
            }
        }

        func show(_ id: UUID, in pane: NSView, model: AppModel, liveResize: WindowLiveResize) {
            guard id != shown else { return }
            if let shown, let previous = columns[shown] {
                previous.isHidden = true
                previous.autoresizingMask = []
                if model.existingRuntime(for: shown) != nil {
                    previous.rootView = Self.root(shown, isShown: false, model: model, liveResize: liveResize)
                }
            }
            if let kept = columns[id] {
                kept.rootView = Self.root(id, isShown: true, model: model, liveResize: liveResize)
                kept.frame = pane.bounds
                kept.autoresizingMask = [.width, .height]
                kept.isHidden = false
            } else {
                make(id, isShown: true, in: pane, model: model, liveResize: liveResize)
            }
            shown = id
            order.removeAll { $0 == id }
            order.append(id)
            while order.count > Self.keptLimit + 1 { drop(order[0]) }
        }

        /// Drops the hidden columns the test names; each is built afresh when its thread is
        /// next selected.
        func dropHidden(where goes: (UUID) -> Bool) {
            for id in Array(columns.keys) where id != shown && goes(id) { drop(id) }
        }

        /// Builds the columns asked for, hidden and laid out at the pane's size, so a click
        /// on one of the threads finds its rows made. Each is built once per request: one
        /// dropped to make room for the columns visited since stays dropped.
        func prebuild(_ ids: [UUID], in pane: NSView, model: AppModel, liveResize: WindowLiveResize) {
            var eligible: Set<UUID> = []
            for id in ids {
                guard ThreadColumns.canPrebuild(id, model: model),
                      eligible.insert(id).inserted, !requested.contains(id), columns[id] == nil else { continue }
                let started = ContinuousClock.now
                make(id, isShown: false, in: pane, model: model, liveResize: liveResize).layoutSubtreeIfNeeded()
                SwitchLatency.note("prebuilt \(model.thread(id)?.title.prefix(24) ?? "?") in \(started.duration(to: .now))")
                order.insert(id, at: 0)
                while order.count > Self.keptLimit + 1 { drop(order[0]) }
            }
            requested = eligible
        }

        @discardableResult
        private func make(_ id: UUID, isShown: Bool, in pane: NSView, model: AppModel, liveResize: WindowLiveResize) -> FrameHostingView {
            let column = FrameHostingView(rootView: Self.root(id, isShown: isShown, model: model, liveResize: liveResize))
            column.frame = pane.bounds
            column.isHidden = !isShown
            column.autoresizingMask = isShown ? [.width, .height] : []
            pane.addSubview(column)
            columns[id] = column
            #if DEBUG
            InteractivePerformanceFixture.active?.threadHostProbe(in: pane.window)?.register(column, thread: id, in: pane)
            #endif
            return column
        }

        #if DEBUG
        func registerBenchmarkHosts(in pane: NSView) {
            guard let probe = InteractivePerformanceFixture.active?.threadHostProbe(in: pane.window) else { return }
            for (id, column) in columns { probe.register(column, thread: id, in: pane) }
        }
        #endif

        private static func root(_ id: UUID, isShown: Bool, model: AppModel, liveResize: WindowLiveResize) -> AnyView {
            AnyView(
                ChatView(runtime: model.runtime(for: id))
                    .environment(\.chatColumnIsShown, isShown)
                    .modifier(HostedEnvironment(model: model, liveResize: liveResize))
            )
        }

        private func drop(_ id: UUID) {
            order.removeAll { $0 == id }
            guard let column = columns.removeValue(forKey: id) else { return }
            retired.append(column)
            #if DEBUG
            InteractivePerformanceFixture.active?.threadHostProbe.retire(column, thread: id)
            #endif
            retirement?.cancel()
            retirement = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(500))
                guard !Task.isCancelled, let self else { return }
                for column in retired {
                    #if DEBUG
                    let probe = InteractivePerformanceFixture.active?.threadHostProbe
                    let wasAttached = probe?.tracks(column) == true && column.superview != nil
                    #endif
                    column.removeFromSuperview()
                    #if DEBUG
                    if wasAttached { probe?.detach(column) }
                    #endif
                }
                retired.removeAll()
            }
        }
    }
}

struct ProviderChecklist: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        ChromeCard {
            ForEach(Array(ProviderKind.allCases.enumerated()), id: \.element) { index, provider in
                if index > 0 { ChromeRowDivider() }
                ProviderStatusRow(provider: provider)
            }
        }
    }
}

private struct ProviderStatusRow: View {
    @Environment(AppModel.self) private var model
    let provider: ProviderKind

    var body: some View {
        let status = model.providers.status(provider)
        HStack(spacing: 12) {
            ProviderIcon(provider: provider, size: 18)
                .foregroundStyle(Chrome.primaryText)
                .frame(width: 22)
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: provider.displayName)
                    .font(.system(size: 13))
                Text(verbatim: status.isChecking ? "Checking…" : status.summary)
                    .font(.system(size: 11))
                    .foregroundStyle(Chrome.secondaryText)
            }
            Spacer()
            if status.isChecking {
                ProgressView()
                    .controlSize(.small)
            } else if !status.isInstalled {
                if provider.isAPIKeyBased {
                    // Nothing to install: the key is typed in Settings, so the row opens it
                    // rather than sending the reader to a web page for it.
                    OpenProvidersSettingsButton()
                } else {
                    Link("Install", destination: provider.installURL)
                        .buttonStyle(.glass)
                }
            } else if status.auth == .signedOut {
                if provider.isAPIKeyBased {
                    OpenProvidersSettingsButton()
                } else {
                    Button("Login") { Workspace.openTerminal(running: provider.loginCommand) }
                        .buttonStyle(.glass)
                }
            } else {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(Chrome.success)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 11)
    }
}

/// Takes the reader to the Providers page, where a key-based provider's key is typed.
private struct OpenProvidersSettingsButton: View {
    var body: some View {
        Button("Add key") {
            WindowManager.shared.showSettings(page: .providers)
        }
        .buttonStyle(.glass)
        .help("Open Settings > Providers")
    }
}

struct NoThreadView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var showsActivity = false

    var body: some View {
        ScrollView {
            VStack(spacing: 24) {
                viewToggle

                if showsActivity {
                    AgentActivityOverview()
                        .transition(
                            reduceMotion ? .identity : .asymmetric(
                                insertion: .scale(scale: 0.95).combined(with: .opacity),
                                removal: .scale(scale: 0.96).combined(with: .opacity)
                            )
                        )
                } else {
                    VStack(spacing: 16) {
                        Image(systemName: "bubble.left.and.text.bubble.right")
                            .font(.system(size: 46, weight: .light))
                            .foregroundStyle(Chrome.secondaryText)
                        Text("Pick a thread or start a new one")
                            .font(.system(size: 17, weight: .medium))
                        Button {
                            model.newThread()
                        } label: {
                            Label("New thread", systemImage: "square.and.pencil")
                        }
                        .buttonStyle(.glassProminent)
                        .controlSize(.large)
                        // The chord as the store has it now, so a remap never leaves a stale key here.
                        if let chord = ShortcutStore.label(for: .newThread) {
                            Text(verbatim: chord)
                                .font(.system(size: 11))
                                .foregroundStyle(Chrome.secondaryText)
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .transition(.softAppear)
                }
            }
        }
        .animation(Chrome.panelSlide, value: showsActivity)
        .scrollIndicators(.never)
        .scrollBounceBehavior(.basedOnSize)
    }

    private var viewToggle: some View {
        ChromeSection(title: "View") {
            ChromeCard {
                ChromeSegmentedPicker(
                    options: [
                        ChromeSegmentedOption(value: false, title: "Threads", symbol: "bubble.left.and.text.bubble.right"),
                        ChromeSegmentedOption(value: true, title: "Agent Activity", symbol: "antenna.radiowaves.left.and.right"),
                    ],
                    selection: $showsActivity
                )
                .padding(.vertical, 4)
            }
        }
        .frame(maxWidth: 480)
    }
}
