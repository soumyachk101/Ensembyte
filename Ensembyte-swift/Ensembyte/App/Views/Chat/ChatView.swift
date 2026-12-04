/**
 * [INPUT]: Uses the selected thread, its runtime, and the saved Hydra goal checkpoint.
 * [OUTPUT]: Displays chat controls, provider and Hydra recovery, and publication verification.
 * [POS]: Connects chat controls to the selected thread runtime.
 * [PROTOCOL]: Update this header on change, then check AGENTS.md
 */

import AppKit
import SwiftUI

struct ChatView: View {
    @Environment(AppModel.self) private var model
    @Environment(WindowLiveResize.self) private var liveResize
    @Bindable var runtime: ThreadRuntime

    @State private var git = GitStatusModel()
    @State private var scrollChrome = ChromeScrollModel()
    @State private var scrollState = TimelineScrollState()
    /// Full column height. The timeline rail centres in this, so composer and
    /// queue growth never shifts it.
    @State private var columnHeight: CGFloat = 0
    /// The conversation pane (the timeline with the chat box, above any terminal), which
    /// the helper panel floats in.
    @State private var paneSize: CGSize = .zero
    /// The chat box with its tabs and cards, so a helper panel above it clears them.
    @State private var composerAreaHeight: CGFloat = 0
    /// The helper panel under the pointer while its handle is held; the same for the Hydra
    /// panel, and for the head popped out of it. Objects, so a move re-lays out one panel.
    @State private var subagentDrag = PanelDragState()
    @State private var hydraDrag = PanelDragState()
    @State private var poppedDrag = PanelDragState()
    @State private var usageDrag = PanelDragState()
    @State private var artifactDrag = PanelDragState()
    /// The automatic panels never move (their spot is the layout's), so one resting
    /// drag state serves them all.
    @State private var autoDrag = PanelDragState()
    /// One drag state per head with its own panel, made as they appear.
    @State private var autoDrags: [UUID: PanelDragState] = [:]
    /// What the usage panel's content asked for, so the panel is no taller than its rows
    /// (see `usagePanel`).
    @State private var usageContentHeight: CGFloat?
    /// One grip held at a time, whichever panel it is on.
    @State private var panelResize = PanelResizeState()
    /// When the team's panel came on screen, and whether it is lingering past its heads.
    /// Heads that go out and fall at the door leave the panel within a frame or two of
    /// its arrival, and a panel that flashed on and straight off again read as a glitch:
    /// once shown it stays at least `hydraMinimumPresence`, then goes with the same slide
    /// a finished head's panel goes with.
    /// Whether the panels and the room the chat makes for them follow the pointer with
    /// no spring: a panel grip, the sidebar's edge or the terminal's divider is held. A
    /// sidebar drag or a terminal-divider drag moves the pane every frame the way a live
    /// resize does; a spring restarted per frame lagged the panels behind and swam. The
    /// sidebar's open or close slide is held the same way for its run.
    private var panelsHeld: Bool {
        panelResize.isActive || model.sidebar.isDragging || model.sidebar.isSliding || runtime.isTerminalResizing
    }
    @State private var hydraShownSince: Date?
    @State private var hydraLingers = false
    @State private var hydraLingerTask: Task<Void, Never>?
    /// The thread the scene was last laid out for. A body pass on a different thread is a
    /// switch: panels and reserves snap to the new thread's layout rather than glide from
    /// the old one's, and the Hydra panel's linger is dropped rather than carried across.
    @State private var sceneThreadID: UUID?
    /// Where the box rests and what fades with it (see `ComposerDock`): centred under the
    /// prompt in a thread with no messages yet, docked at the bottom over the conversation
    /// otherwise. Set from `isNewThread` on its own clocks, so a switch or a first send
    /// animates these and nothing else in the column.
    @State private var composerCentred = false
    @State private var showsTranscript = true
    @State private var showsPrompt = false

    private static let hydraMinimumPresence: TimeInterval = 1.6

    var body: some View {
        let thread = model.thread(runtime.threadID)
        let project = thread.flatMap { model.project($0.projectID) }
        // The thread and project are read here, once, and passed down as values: the timeline
        // rows and the composer never observe them, so a change to either re-renders this
        // body alone and the children only where what they were handed changed.
        let workingDirectory = thread.flatMap { $0.worktreePath ?? project?.path }
        let directory = workingDirectory ?? LoginEnvironment.homeDirectory
        let title = thread?.title ?? ""
        // Who is in a panel comes from the model and changes rarely; the geometry
        // comes from the measured pane and changes every frame of a live resize.
        // Split, so a resize frame recomputes docks and reserves only, never the
        // thread lists.
        let members = PanelMembers(runtime: runtime, model: model)
        let scene = PanelScene(members: members, runtime: runtime, model: model, paneSize: paneSize, composerAreaHeight: composerAreaHeight, usageContentHeight: usageContentHeight, holdsHydra: hydraLingers, preferredSize: livePreferredSize, usageHeightOverride: panelResize.liveUsageHeight)
        // The team's panel as the model has it, before the linger below: what decides
        // whether the panel is held on a beat after its heads leave.
        let hydraPresent = !members.heads.isEmpty && scene.isMeasured
        let holds = panelsHeld
        let switching = sceneThreadID != runtime.threadID
        // A thread still reading its history, or a forwarded one explaining where it came
        // from, is not a new one: its box stays docked.
        let isNewThread = !runtime.hasEntries && !runtime.isRunning && !runtime.isLoadingHistory && runtime.continuation == nil
        let composerLift = composerCentred ? ComposerDock.lift(paneHeight: paneSize.height) : 0
        VStack(spacing: 0) {
            ThreadTimeline(
                runtime: runtime,
                scrollChrome: scrollChrome,
                scrollState: scrollState,
                projectName: project?.name,
                workingDirectory: workingDirectory,
                supportsRewind: thread?.provider.supportsRewind ?? false,
                columnHeight: columnHeight,
                // A panel docked on the left takes the rail's edge; the rail goes with it. So
                // does a pane too narrow for both: the column reads at up to 820 points and the
                // rail floats over its gutter, so under about 900 the two would overlap.
                showsMinimap: !scene.dockedSides.contains(.leading)
                    && (paneSize == .zero || paneSize.width - scene.reserve.leading - scene.reserve.trailing >= 900),
                showsNewThreadPrompt: false
            )
            .equatable()
            // Hover costs a responder walk and a render of this whole tree; a panel being
            // dragged sends one per pointer move and needs none of them (see
            // `MovingPanelGate`).
            .modifier(MovingPanelGate(
                subagentDrag: subagentDrag,
                hydraDrag: hydraDrag,
                poppedDrag: poppedDrag,
                usageDrag: usageDrag,
                artifactDrag: artifactDrag,
                autoDrags: autoDrags
            ))
            // The conversation rises into place as the box docks under it, and sinks away as
            // the box leaves for a new thread's centre (see `ComposerDock`).
            .opacity(showsTranscript ? 1 : 0)
            .offset(y: showsTranscript ? 0 : ComposerDock.transcriptDrop)
            // The timeline is the one part swapped per thread: the column around it (chrome
            // row, chat box, panels, git status, measured sizes) stays mounted, so a switch
            // re-lays out nothing else.
            .id(runtime.threadID)
            // A switch replaces the timeline in place, except into a new thread: there the
            // conversation left behind fades and sinks while the box rises from under it.
            .transaction(value: runtime.threadID) { transaction in
                transaction.animation = isNewThread && !composerCentred ? ComposerDock.phase(0, 0.25, docking: false) : nil
            }
            // The text size set in Settings, for the conversation alone: the row and the
            // chat box keep their own size. macOS ignores Dynamic Type, so the timeline
            // scales its fonts by this factor itself (see `Font.chat`).
            // The room the docked panels take from either side; the conversation and the
            // box centre in the rest, so they stay lined up with each other (see
            // `ReserveSlide` for how they get there without laying out on every frame).
            .modifier(ReserveSlide(reserve: scene.reserve, slides: scene.isMeasured && !liveResize.isActive && !holds && !switching))
            .safeAreaInset(edge: .top, spacing: 0) {
                VStack(spacing: 8) {
                    hydraGoalRecovery
                    providerRecovery
                }
            }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                composerBottomInset(workingDirectory: workingDirectory, scene: scene, composerCentred: composerCentred, composerLift: composerLift, holds: holds, switching: switching)
            }
            .overlay(alignment: .top) {
                if isNewThread || showsPrompt {
                    newThreadPrompt(projectName: project?.name, lift: composerLift, scene: scene, slides: scene.isMeasured && !liveResize.isActive && !holds && !switching)
                }
            }
            .overlay(alignment: .topLeading) {
                ZStack(alignment: .topLeading) {
                    // Not before the pane has a size: the panel's spot comes from it.
                    if let subagent = scene.subagent, scene.isMeasured {
                        subagentPanel(subagent, scene: scene, project: project)
                    }
                }
                .animation(switching ? nil : Chrome.panelSlide, value: scene.subagent?.id)
            }
            .overlay(alignment: .topLeading) {
                let showsHydraPanel = scene.showsHydra
                ZStack(alignment: .topLeading) {
                    if showsHydraPanel {
                        hydraPanel(scene: scene, workingDirectory: workingDirectory, project: project)
                            // Two threads with a team panel each: the panel is replaced,
                            // never one thread's heads morphed into the other's.
                            .id(runtime.threadID)
                    }
                }
                // Toggled from the Hydra button, dismissed, or its heads gone, the panel
                // fades and scales in place, whatever flipped it: keyed to the same flag
                // that shows it, so it can never leave in a frame under some other
                // transaction. The room the chat makes for it is animated by
                // `ReserveSlide` on its own, so nothing here reaches the column.
                .animation(switching ? nil : Chrome.panelSlide, value: showsHydraPanel)
                .onChange(of: HydraPresence(threadID: runtime.threadID, present: hydraPresent)) { old, new in
                    hydraLingerTask?.cancel()
                    // A switch: whatever the last thread's panel was doing stays with it.
                    if old.threadID != new.threadID {
                        hydraLingers = false
                        hydraShownSince = new.present ? .now : nil
                        return
                    }
                    if new.present {
                        hydraShownSince = .now
                        hydraLingers = false
                        return
                    }
                    // Hidden by the reader (the Hydra button, within a beat of the panel
                    // showing): nothing to hold. The members leave the hidden panel's heads
                    // out, so a held panel here was an empty one with a zero on it.
                    guard !runtime.isHydraPanelHidden else {
                        hydraLingers = false
                        return
                    }
                    let shown = hydraShownSince.map { Date.now.timeIntervalSince($0) } ?? .infinity
                    let remaining = Self.hydraMinimumPresence - shown
                    guard remaining > 0 else { return }
                    hydraLingers = true
                    hydraLingerTask = Task { @MainActor in
                        try? await Task.sleep(for: .seconds(remaining))
                        guard !Task.isCancelled else { return }
                        withAnimation(Chrome.panelSlide) { hydraLingers = false }
                    }
                }
                // The same tap while a held panel is still fading: it goes with the tap.
                .onChange(of: runtime.isHydraPanelHidden) { _, hidden in
                    guard hidden, hydraLingers else { return }
                    hydraLingerTask?.cancel()
                    withAnimation(Chrome.panelSlide) { hydraLingers = false }
                }
            }
            .overlay(alignment: .topLeading) {
                ZStack(alignment: .topLeading) {
                    if let popped = scene.popped, scene.showsPopped {
                        poppedPanel(popped, scene: scene, workingDirectory: workingDirectory, project: project)
                    }
                }
                .animation(switching ? nil : Chrome.panelSlide, value: scene.popped?.id)
            }
            .overlay(alignment: .topLeading) {
                ZStack(alignment: .topLeading) {
                    ForEach(scene.autoPopped) { auto in
                        autoPoppedPanel(auto, scene: scene, workingDirectory: workingDirectory, project: project)
                    }
                }
                .animation(switching ? nil : Chrome.panelSlide, value: scene.autoPoppedIDs)
            }
            .overlay(alignment: .topLeading) {
                ZStack(alignment: .topLeading) {
                    if let usage = scene.usage, scene.showsUsage {
                        usagePanel(usage, scene: scene)
                    }
                }
                .animation(switching ? nil : Chrome.panelSlide, value: scene.usage)
            }
            .overlay(alignment: .topLeading) {
                ZStack(alignment: .topLeading) {
                    if scene.showsArtifact {
                        artifactPanel(scene: scene)
                    }
                }
                .animation(switching ? nil : Chrome.panelSlide, value: scene.showsArtifact)
            }
            .onGeometryChange(for: CGSize.self, of: { $0.size }) { paneSize = $0 }
            // The browser section's open-or-toggle requests (see `BrowserCoordinator`): a URL
            // opens the section on a fresh tab, the toggle flag just flips it. The flag is
            // per-thread now, so a link-open or ⌘⇧B affects only this thread's section.
            .onReceive(NotificationCenter.default.publisher(for: Notification.Name.browserPanelRequested)) { note in
                if let url = note.userInfo?[BrowserNotificationKey.url] as? URL {
                    // Fired while this chat's runtime is alive, so it lands on this
                    // thread's tabs, which a thread switch will discard on its own.
                    model.browser.openPage(url: url, in: runtime.threadID)
                    withAnimation(Chrome.panelSlide) { runtime.isBrowserSectionVisible = true }
                } else if note.userInfo?[BrowserNotificationKey.toggle] as? Bool == true {
                    withAnimation(Chrome.panelSlide) { runtime.isBrowserSectionVisible.toggle() }
                }
            }
            // Free-floating panels are kept inside the pane while it shrinks, with no
            // animation; when the resize ends they land docked exactly (see below).
            .onChange(of: paneSize) {
                guard liveResize.isActive else { return }
                // The scene above was worked out for this pane size already.
                let layout = scene.layout
                subagentDrag.reclamp(in: layout)
                hydraDrag.reclamp(in: layout)
                poppedDrag.reclamp(in: layout)
                usageDrag.reclamp(in: layout)
                artifactDrag.reclamp(in: layout)
                for drag in autoDrags.values { drag.reclamp(in: layout) }
            }
            // A sidebar or terminal-divider drag reshapes the pane per frame the way a
            // live resize does; the sidebar's toggle slide reshapes the pane per frame too;
            // the timeline and composer read one signal for both.
            .onChange(of: model.sidebar.isDragging || model.sidebar.isSliding || runtime.isTerminalResizing, initial: true) { _, dragging in
                liveResize.isPaneResizing = dragging
            }
            // The pane's final size: docked panels land on their new docked spot, and
            // a free spot left outside is pulled back inside.
            .onChange(of: liveResize.isActive) { _, resizing in
                guard !resizing else { return }
                subagentDrag.reclamp(in: scene.layout)
                hydraDrag.reclamp(in: scene.layout)
                poppedDrag.reclamp(in: scene.layout)
                usageDrag.reclamp(in: scene.layout)
                artifactDrag.reclamp(in: scene.layout)
                for drag in autoDrags.values { drag.reclamp(in: scene.layout) }
            }
            .onChange(of: scene.autoPoppedIDs, initial: true) { _, ids in
                for id in ids where autoDrags[id] == nil { autoDrags[id] = PanelDragState() }
                for id in autoDrags.keys where !ids.contains(id) { autoDrags[id] = nil }
            }
            .overlay(alignment: .top) {
                PaneTopVeil(model: scrollChrome)
            }
            .overlay(alignment: .top) {
                ChatChromeRow(
                    runtime: runtime,
                    scrollChrome: scrollChrome,
                    title: title,
                    project: project,
                    directory: directory,
                    git: git
                )
            }

            if runtime.isTerminalVisible {
                TerminalPanel(runtime: runtime, directory: directory)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity)
        .detailSheet()
        // The column stays mounted across a thread switch; only the timeline is swapped
        // (see its `.id(runtime.threadID)`). That swap must replace in place, never
        // slide or fade. Any transition here displaces every row, the composer and
        // the chrome row mid-flight, clips leading text, unseats the traffic lights
        // the chrome keeps room for, and doubles the title against itself.
        .transition(.identity)
        .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { columnHeight = $0 }
        .animation(switching ? nil : Chrome.panelSlide, value: runtime.isTerminalVisible)
        // A merge or pull request link in this chat can hand its request to a helper, which
        // opens in the panel and lands it on the same provider and model as this thread.
        .environment(\.mergeRequestTarget, MergeRequestTarget(chatID: runtime.threadID) { link in
            model.spawnSubagent(from: runtime.threadID, title: link.title, prompt: link.prompt)
        })
        .task(id: directory) {
            await git.refresh(directory, force: false)
        }
        .task(id: runtime.threadID) {
            if thread?.isHelper == false { _ = await runtime.loadHydraGoal() }
        }
        .onChange(of: runtime.diffRevision) {
            // A diff revision means git state may have changed, so force a re-read
            // here despite the 30s freshness cache.
            Task { await git.refresh(directory) }
        }
        // The column is not rebuilt on a thread switch, so what belonged to the previous
        // thread's timeline and panels starts fresh here. The measured sizes
        // (`columnHeight`, `paneSize`, `composerAreaHeight`) are the pane's, not the
        // thread's, and stay.
        .onChange(of: runtime.threadID) {
            // Leaving a thread discards that thread's browser tabs: they never carry
            // over into the thread or project opened next.
            let previous = sceneThreadID
            sceneThreadID = runtime.threadID
            hydraLingerTask?.cancel()
            hydraLingers = false
            scrollChrome = ChromeScrollModel()
            scrollState = TimelineScrollState()
            subagentDrag = PanelDragState()
            hydraDrag = PanelDragState()
            poppedDrag = PanelDragState()
            usageDrag = PanelDragState()
            artifactDrag = PanelDragState()
            autoDrag = PanelDragState()
            autoDrags = [:]
            panelResize = PanelResizeState()
            if let previous { model.browser.resetThread(previous) }
        }
        .onAppear { sceneThreadID = runtime.threadID }
        .onChange(of: isNewThread, initial: true) { old, new in
            settleComposer(new: new, animated: old != new)
        }
    }

    @ViewBuilder
    private var providerRecovery: some View {
        let savedApprovals = runtime.recoveredProviderApprovals
        if runtime.interruptedProviderTurnID != nil || !savedApprovals.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                if runtime.interruptedProviderTurnID != nil {
                    HStack {
                        Label("Interrupted provider turn", systemImage: "exclamationmark.circle")
                        Spacer()
                        if runtime.isRecoveringProviderTurn {
                            ProgressView().controlSize(.small)
                                .accessibilityLabel("Checking Codex history")
                        } else if runtime.canRecoverProviderTurn {
                            let recoveringRuntime = runtime
                            Button("Check Codex History") {
                                Task { await recoveringRuntime.recoverInterruptedProviderTurn() }
                            }
                            .controlSize(.small)
                        }
                    }
                    if let message = runtime.providerRecoveryMessage {
                        Text(message).foregroundStyle(.secondary)
                    } else if !runtime.isRecoveringProviderTurn, !runtime.canRecoverProviderTurn {
                        Text("The saved conversation is available to inspect in this chat.")
                            .foregroundStyle(.secondary)
                    }
                }
                if !savedApprovals.isEmpty {
                    DisclosureGroup("Saved approvals with unknown outcomes") {
                        ForEach(Array(savedApprovals.enumerated()), id: \.offset) { item in
                            Text(item.element.title)
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                }
            }
            .font(.caption)
            .padding(12)
            .frame(maxWidth: 600)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
            .padding(.horizontal, 16)
            .padding(.top, runtime.persistedHydraGoal == nil && runtime.hydraGoalJournalFailure == nil
                     ? Chrome.chromeTopPadding + Chrome.capsuleHeight + 8 : 0)
        }
    }

    @ViewBuilder
    private var hydraGoalRecovery: some View {
        if let error = runtime.hydraGoalJournalFailure {
            Label(error, systemImage: "exclamationmark.triangle")
                .font(.caption)
                .padding(12)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
                .padding(.horizontal, 16)
                .padding(.top, Chrome.chromeTopPadding + Chrome.capsuleHeight + 8)
        } else if let checkpoint = runtime.persistedHydraGoal {
            let goalRuntime = runtime
            HydraGoalRecoveryView(
                checkpoint: checkpoint,
                onResume: {
                    runHydraGoalAction(on: goalRuntime, goalID: checkpoint.id) { await $0.resumeHydraGoal() }
                },
                onCancel: {
                    runHydraGoalAction(on: goalRuntime, goalID: checkpoint.id) { await $0.cancelHydraGoal() }
                },
                onPause: {
                    runHydraGoalAction(on: goalRuntime, goalID: checkpoint.id) { await $0.pauseHydraGoal() }
                },
                onRetry: { taskID in
                    runHydraGoalAction(on: goalRuntime, goalID: checkpoint.id) { await $0.retryHydraGoalTask(taskID) }
                },
                onAbandonInterruptedTask: { taskID, attemptID in
                    runHydraGoalAction(on: goalRuntime, goalID: checkpoint.id) {
                        await $0.abandonInterruptedHydraTask(taskID, attemptID: attemptID)
                    }
                },
                onAbandonPublication: { operationID in
                    runHydraGoalAction(on: goalRuntime, goalID: checkpoint.id) {
                        await $0.abandonInterruptedHydraPublication(operationID: operationID)
                    }
                },
                onVerifyPublication: { operationID, requestURL in
                    guard goalRuntime.persistedHydraGoal?.id == checkpoint.id else { return false }
                    let verified = await model.reconcileHydraPublication(
                        of: goalRuntime.threadID, operationID: operationID, requestURL: requestURL
                    )
                    if verified { model.showToast("Hydra confirmed the merge.") }
                    return verified
                }
            )
            .id(checkpoint.id)
            .padding(.horizontal, 16)
            .padding(.top, Chrome.chromeTopPadding + Chrome.capsuleHeight + 8)
        }
    }

    private func runHydraGoalAction(
        on goalRuntime: ThreadRuntime, goalID: UUID, action: @escaping @MainActor (ThreadRuntime) async -> Bool
    ) {
        Task { @MainActor in
            guard goalRuntime.persistedHydraGoal?.id == goalID else { return }
            guard await action(goalRuntime) else {
                model.showToast(goalRuntime.hydraGoalJournalFailure ?? "The Hydra goal could not perform that action in its current state.")
                return
            }
        }
    }

    // MARK: - New thread

    /// The prompt over a new thread's centred box, its bottom a fixed gap above the box's
    /// top (the changes tab included) and its top clear of the title bar.
    private func newThreadPrompt(projectName: String?, lift: CGFloat, scene: PanelScene, slides: Bool) -> some View {
        let boxTop = paneSize.height - composerAreaHeight + lift
        let room = max(0, boxTop - ComposerDock.promptGap - WindowChrome.titlebarHeight)
        return NewThreadPrompt(threadID: runtime.threadID, projectName: projectName)
            .frame(maxWidth: .infinity)
            .frame(height: room, alignment: .bottom)
            .padding(.top, WindowChrome.titlebarHeight)
            .animation(liveResize.isReshaping ? nil : .smooth(duration: 0.28), value: composerAreaHeight)
            .opacity(showsPrompt ? 1 : 0)
            .modifier(ReserveSlide(reserve: scene.reserve, slides: slides))
    }

    /// Moves the box between a new thread's centre and its docked spot, and trades the
    /// prompt for the conversation on the same clock. Reduce Motion lands each at once.
    private func settleComposer(new: Bool, animated: Bool) {
        guard animated, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else {
            var snap = Transaction()
            snap.disablesAnimations = true
            withTransaction(snap) {
                composerCentred = new
                showsPrompt = new
                showsTranscript = !new
            }
            return
        }
        let docking = !new
        withAnimation(ComposerDock.glide(docking: docking)) { composerCentred = new }
        // Docking: the prompt goes in the first quarter of the travel, while the spring
        // covers most of its way, and the conversation comes in behind the arriving box.
        // Returning: the conversation goes first, and the prompt unfolds near arrival.
        withAnimation(docking ? ComposerDock.phase(0, 0.25, docking: true) : ComposerDock.phase(0.5, 0.95, docking: false)) {
            showsPrompt = new
        }
        withAnimation(docking ? ComposerDock.phase(0.2, 0.65, docking: true) : ComposerDock.phase(0, 0.25, docking: false)) {
            showsTranscript = !new
        }
    }

    // MARK: - Floating panels

    /// The helper's panel, in its corner.
    private func subagentPanel(_ subagent: ChatThread, scene: PanelScene, project: Project?) -> some View {
        let slot = scene.slots[.subagent] ?? PanelScene.PanelSlot(corner: runtime.subagentPanelDock, below: 0, lift: 0)
        let rest = Self.rest(for: slot, scene: scene)
        return PlacedPanel(drag: subagentDrag, rest: rest, size: scene.layout.panelSize, content: SubagentPanel(
            thread: subagent,
            size: scene.layout.panelSize,
            // The helper works in the project folder, whatever this thread's worktree.
            workingDirectory: subagent.worktreePath ?? project?.path,
            projectName: project?.name,
            onDrag: { translation in
                let position = subagentDrag.move(by: translation, from: rest, in: scene.layout)
                dock(.subagent, \.subagentPanelDock, nearest: position, scene: scene)
                reorder(.subagent, at: position, corner: runtime.subagentPanelDock, scene: scene)
            },
            onDragEnd: {
                if let heading = subagentDrag.release() {
                    dock(.subagent, \.subagentPanelDock, nearest: heading, scene: scene)
                    reorder(.subagent, at: heading, corner: runtime.subagentPanelDock, scene: scene)
                }
            },
            close: {
                // The helper moves to the sidebar under this thread; its row opens with the
                // same slide as the panel leaving.
                withAnimation(Chrome.panelSlide) {
                    model.closeSubagent(subagent.id)
                }
            }
        )
        // Inside the offset, so the panel grows in and fades out in place.
        .transition(Self.panelTransition), resize: resizer(for: runtime.subagentPanelDock, scene: scene), isResizing: panelsHeld)
    }


    @ViewBuilder
    private func composerBottomInset(workingDirectory: String?, scene: PanelScene, composerCentred: Bool, composerLift: CGFloat, holds: Bool, switching: Bool) -> some View {
        ComposerArea(runtime: runtime, workingDirectory: workingDirectory, isHero: composerCentred)
            .overlay(alignment: .top) {
                JumpToLatestButton(scrollState: scrollState)
            }
            // The at-a-glance indicator of the step in flight, just above the box's
            // input: pinned to the area's bottom edge the way the jump button is, a
            // little further up. The pill hides itself when nothing is in flight, and
            // the settle that clears the active step is a rewrite of its own, so the
            // appearance tracks `revision` like the panel's rows do.
            .overlay(alignment: .bottom) {
                ActiveTodoPill(runtime: runtime)
                    .frame(maxWidth: .infinity)
                    .padding(.bottom, 46)
                    .frame(height: 0, alignment: .bottom)
                    .transition(.softAppear)
            }
            .animation(Chrome.panelSlide, value: runtime.todos.revision)
            .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { composerAreaHeight = $0 }
            .onChange(of: composerAreaHeight) { oldValue, newValue in
                guard newValue > oldValue + 0.5, !liveResize.isActive, oldValue > 0 else { return }
                scrollState.noteComposerAreaGrowth()
            }
            .modifier(ReserveSlide(reserve: scene.reserve, slides: scene.isMeasured && !liveResize.isActive && !holds && !switching, animatesWidth: true))
            .offset(y: composerLift)
    }

    /// The team's panel: next to the helper panel when that one is in the same corner.
    private func hydraPanel(scene: PanelScene, workingDirectory: String?, project: Project?) -> some View {
        let isFullScreen = runtime.isHydraPanelFullScreen
        let slot = scene.slots[.hydra] ?? PanelScene.PanelSlot(corner: runtime.hydraPanelDock, below: 0, lift: 0)
        let corner = slot.corner
        let dockedRest = Self.rest(for: slot, scene: scene)

        let margin: CGFloat = 12
        let fullOrigin = CGPoint(x: margin, y: margin)
        let fullSize = CGSize(
            width: max(320, scene.layout.pane.width - 2 * margin),
            height: max(220, scene.layout.pane.height - 2 * margin)
        )

        let rest = isFullScreen ? fullOrigin : dockedRest
        let size = isFullScreen ? fullSize : scene.layout.panelSize

        return PlacedPanel(drag: hydraDrag, rest: rest, size: size, content: HydraPanel(
            runtime: runtime,
            heads: scene.heads,
            size: size,
            workingDirectory: workingDirectory,
            projectName: project?.name,
            isFullScreen: isFullScreen,
            toggleFullScreen: {
                withAnimation(Chrome.panelSlide) {
                    runtime.isHydraPanelFullScreen.toggle()
                }
            },
            onDrag: { translation in
                guard !runtime.isHydraPanelFullScreen else { return }
                let position = hydraDrag.move(by: translation, from: rest, in: scene.layout)
                dock(.hydra, \.hydraPanelDock, nearest: position, scene: scene)
                reorder(.hydra, at: position, corner: runtime.hydraPanelDock, scene: scene)
            },
            onDragEnd: {
                guard !runtime.isHydraPanelFullScreen else { return }
                if let heading = hydraDrag.release() {
                    dock(.hydra, \.hydraPanelDock, nearest: heading, scene: scene)
                    reorder(.hydra, at: heading, corner: runtime.hydraPanelDock, scene: scene)
                }
            },
            popOut: { id in
                // The head's own panel opens docked across the column from the team
                // panel, so the two sit apart.
                withAnimation(Chrome.panelSlide) {
                    runtime.hydraPoppedHeadID = id
                    runtime.hydraPoppedPanelDock = runtime.hydraPanelDock.acrossTheColumn
                    if runtime.hydraSelectedHeadID == id { runtime.hydraSelectedHeadID = nil }
                }
            },
            dismiss: {
                withAnimation(Chrome.panelSlide) {
                    runtime.isHydraPanelFullScreen = false
                    model.dismissHydraHeads(of: runtime.threadID)
                }
            }
        )
        .modifier(HydraCaptureFrame(threadID: runtime.threadID, liveResize: liveResize))
        .transition(Self.panelTransition), resize: isFullScreen ? nil : resizer(for: corner, scene: scene), isResizing: panelsHeld)
    }

    /// Where the team's panel sits, for the tour's captures only: the Hydra page zooms on
    /// it. Attached only when captures are on, so the everyday panel carries no geometry
    /// reader. Skipped while the window is resized: the frame moves every frame and the
    /// capture map is never read mid-drag.
    private struct HydraCaptureFrame: ViewModifier {
        let threadID: UUID
        let liveResize: WindowLiveResize

        func body(content: Content) -> some View {
            if WebsiteCaptures.isEnabled {
                content.onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { frame in
                    guard !liveResize.isActive else { return }
                    WebsiteCaptures.hydraPanelFrames[threadID] = frame
                }
            } else {
                content
            }
        }
    }

    /// The popped-out head's panel: beyond whichever panels are in the same corner.
    private func poppedPanel(_ popped: ChatThread, scene: PanelScene, workingDirectory: String?, project: Project?) -> some View {
        let isFullScreen = runtime.isHydraPoppedFullScreen
        let slot = scene.slots[.popped] ?? PanelScene.PanelSlot(corner: runtime.hydraPoppedPanelDock, below: 0, lift: 0)
        let corner = slot.corner
        let dockedRest = Self.rest(for: slot, scene: scene)

        let margin: CGFloat = 12
        let fullOrigin = CGPoint(x: margin, y: margin)
        let fullSize = CGSize(
            width: max(320, scene.layout.pane.width - 2 * margin),
            height: max(220, scene.layout.pane.height - 2 * margin)
        )

        let rest = isFullScreen ? fullOrigin : dockedRest
        let size = isFullScreen ? fullSize : scene.layout.panelSize

        return PlacedPanel(drag: poppedDrag, rest: rest, size: size, content: HydraPanel(
            runtime: runtime,
            heads: [popped],
            size: size,
            workingDirectory: workingDirectory,
            projectName: project?.name,
            isPoppedOut: true,
            isFullScreen: isFullScreen,
            toggleFullScreen: {
                withAnimation(Chrome.panelSlide) {
                    runtime.isHydraPoppedFullScreen.toggle()
                }
            },
            onDrag: { translation in
                guard !runtime.isHydraPoppedFullScreen else { return }
                let position = poppedDrag.move(by: translation, from: rest, in: scene.layout)
                dock(.popped, \.hydraPoppedPanelDock, nearest: position, scene: scene)
                reorder(.popped, at: position, corner: runtime.hydraPoppedPanelDock, scene: scene)
            },
            onDragEnd: {
                guard !runtime.isHydraPoppedFullScreen else { return }
                if let heading = poppedDrag.release() {
                    dock(.popped, \.hydraPoppedPanelDock, nearest: heading, scene: scene)
                    reorder(.popped, at: heading, corner: runtime.hydraPoppedPanelDock, scene: scene)
                }
            },
            dismiss: {
                // Back into the team panel, and onto its stage.
                withAnimation(Chrome.panelSlide) {
                    runtime.isHydraPoppedFullScreen = false
                    runtime.hydraSelectedHeadID = popped.id
                    runtime.hydraPoppedHeadID = nil
                }
            }
        )
        .transition(Self.panelTransition), resize: isFullScreen ? nil : resizer(for: corner, scene: scene), isResizing: panelsHeld)
        .id(popped.id)
    }

    /// A head popped out because there was room; its X sends it back into the team
    /// panel and holds it there.
    private func autoPoppedPanel(_ head: ChatThread, scene: PanelScene, workingDirectory: String?, project: Project?) -> some View {
        let slot = scene.slots[.auto(head.id)] ?? PanelScene.PanelSlot(corner: runtime.hydraPanelDock.acrossTheColumn, below: 0, lift: 0)
        let rest = Self.rest(for: slot, scene: scene)
        let drag = autoDrags[head.id] ?? autoDrag
        return PlacedPanel(drag: drag, rest: rest, size: scene.layout.panelSize, content: HydraPanel(
            runtime: runtime,
            heads: [head],
            size: scene.layout.panelSize,
            workingDirectory: workingDirectory,
            projectName: project?.name,
            isPoppedOut: true,
            onDrag: { translation in
                let position = drag.move(by: translation, from: rest, in: scene.layout)
                dockAuto(head.id, nearest: position, scene: scene)
                reorder(.auto(head.id), at: position, corner: runtime.hydraAutoPanelDocks[head.id] ?? slot.corner, scene: scene)
            },
            onDragEnd: {
                if let heading = drag.release() {
                    dockAuto(head.id, nearest: heading, scene: scene)
                    reorder(.auto(head.id), at: heading, corner: runtime.hydraAutoPanelDocks[head.id] ?? slot.corner, scene: scene)
                }
            },
            dismiss: {
                withAnimation(Chrome.panelSlide) {
                    runtime.hydraAutoPopHeld.insert(head.id)
                    runtime.hydraSelectedHeadID = head.id
                }
            }
        )
        .transition(Self.panelTransition), resize: resizer(for: slot.corner, scene: scene), isResizing: panelsHeld)
        .id(head.id)
    }

    /// The usage panel: beyond whichever panels are in the same corner, so it is the last
    /// of a stack. Across the column from the heads by default, at the left.
    private func usagePanel(_ usage: PanelUsage, scene: PanelScene) -> some View {
        let slot = scene.slots[.usage] ?? PanelScene.PanelSlot(corner: model.settings.usagePanelDock, below: 0, lift: 0)
        let corner = slot.corner
        let rest = Self.rest(for: slot, scene: scene)
        let full = scene.layout.panelSize
        let minimum = PanelScene.usageMinimumHeight
        // The panel's own height, worked out with the scene (see `PanelScene.usageHeight`).
        let height = scene.usageHeight ?? full.height
        let size = CGSize(width: full.width, height: height)
        // A bottom-docked panel keeps its bottom edge where the full-height one would
        // sit; a top-docked one keeps its top.
        let origin = corner.isTop ? rest : CGPoint(x: rest.x, y: rest.y + (full.height - height))
        return PlacedPanel(drag: usageDrag, rest: origin, size: size, content: UsageFloatingPanel(
            runtime: runtime,
            provider: usage.provider,
            headsProvider: usage.headsProvider,
            size: size,
            onContentHeight: { wanted in if usageContentHeight != wanted { usageContentHeight = wanted } },
            onDrag: { translation in
                let position = usageDrag.move(by: translation, from: origin, in: scene.layout)
                dockUsage(nearest: position, scene: scene)
                reorder(.usage, at: position, corner: model.settings.usagePanelDock, scene: scene)
            },
            onDragEnd: {
                if let heading = usageDrag.release() {
                    dockUsage(nearest: heading, scene: scene)
                    reorder(.usage, at: heading, corner: model.settings.usagePanelDock, scene: scene)
                }
            },
            dismiss: {
                // For every chat; the usage popover's pop-out button brings it back.
                withAnimation(Chrome.panelSlide) {
                    model.settings.showsUsagePanel = false
                }
            }
        )
        .transition(Self.panelTransition), resize: usageResizer(for: corner, scene: scene, size: size, minimum: minimum), isResizing: panelsHeld)
    }

    /// The grips of a panel docked in `corner`. A pull on a free edge grows the panel away
    /// from its corner; the size is kept in Settings for every chat's panels, fitted to
    /// this pane's room, so it follows the pointer here and the window's size after.
    private func resizer(for corner: PanelDockCorner, scene: PanelScene) -> PanelResize {
        PanelResize(
            corner: corner,
            onResize: { translation, axes in
                let start = panelResize.begin(at: scene.layout.panelSize)
                // The pointer's travel runs right and down; a panel docked at the right
                // grows leftwards, one docked at the bottom grows upwards.
                let acrossSign: CGFloat = corner.side == .trailing ? -1 : 1
                let downSign: CGFloat = corner.isTop ? 1 : -1
                var next = start
                if axes.contains(.width) { next.width += translation.width * acrossSign }
                if axes.contains(.height) { next.height += translation.height * downSign }
                panelResize.liveSize = scene.layout.fitted(next)
            },
            onResizeEnd: commitPanelResize,
            onReset: {
                withAnimation(Chrome.panelSlide) { model.settings.panelSize = nil }
            }
        )
    }

    /// The artifact panel: the files the agent edits, floating over the conversation; the
    /// todo panel's to-do list stands beside it.
    private func artifactPanel(scene: PanelScene) -> some View {
        let slot = scene.slots[.artifact] ?? PanelScene.PanelSlot(corner: runtime.artifactPanelDock, below: 0, lift: 0)
        let rest = Self.rest(for: slot, scene: scene)
        let size = scene.layout.panelSize
        return PlacedPanel(drag: artifactDrag, rest: rest, size: size, content: ArtifactPanel(
            runtime: runtime,
            size: size,
            onDrag: { translation in
                let position = artifactDrag.move(by: translation, from: rest, in: scene.layout)
                dock(.artifact, \.artifactPanelDock, nearest: position, scene: scene)
                reorder(.artifact, at: position, corner: runtime.artifactPanelDock, scene: scene)
            },
            onDragEnd: {
                if let heading = artifactDrag.release() {
                    dock(.artifact, \.artifactPanelDock, nearest: heading, scene: scene)
                    reorder(.artifact, at: heading, corner: runtime.artifactPanelDock, scene: scene)
                }
            },
            dismiss: {
                withAnimation(Chrome.panelSlide) {
                    runtime.isArtifactPanelVisible = false
                }
            }
        )
        .transition(Self.panelTransition), resize: resizer(for: slot.corner, scene: scene), isResizing: panelsHeld)
    }

    /// The usage panel's grips: its width is the panels' shared width, its height its own
    /// (see `AppSettings.usagePanelHeight`); a double-click puts it back to fitting its rows.
    private func usageResizer(for corner: PanelDockCorner, scene: PanelScene, size: CGSize, minimum: CGFloat) -> PanelResize {
        PanelResize(
            corner: corner,
            onResize: { translation, axes in
                let start = panelResize.begin(at: size)
                // The pointer's travel runs right and down; a panel docked at the right
                // grows leftwards, one docked at the bottom grows upwards.
                let acrossSign: CGFloat = corner.side == .trailing ? -1 : 1
                let downSign: CGFloat = corner.isTop ? 1 : -1
                if axes.contains(.width) {
                    var next = scene.layout.panelSize
                    next.width = start.width + translation.width * acrossSign
                    panelResize.liveSize = scene.layout.fitted(next)
                }
                if axes.contains(.height) {
                    panelResize.liveUsageHeight = max(minimum, start.height + translation.height * downSign)
                }
            },
            onResizeEnd: commitPanelResize,
            onReset: {
                withAnimation(Chrome.panelSlide) { model.settings.usagePanelHeight = nil }
            }
        )
    }

    /// The grip let go: the size it was pulled to is written to Settings once, exact.
    /// While the grip was held only `panelResize` changed, so the pointer moved the
    /// panel and the room it takes, not every chat's stored size.
    private func commitPanelResize() {
        if let size = panelResize.liveSize { model.settings.panelSize = size }
        if let height = panelResize.liveUsageHeight { model.settings.usagePanelHeight = height }
        panelResize.liveSize = nil
        panelResize.liveUsageHeight = nil
        panelResize.end()
    }

    /// The size the layout prefers while a grip is held, else nil for the stored one. The
    /// width is stepped to 12pt while held, so the timeline re-wraps a few times over a
    /// drag rather than every frame; the committed size keeps the exact value.
    private var livePreferredSize: CGSize? {
        guard panelResize.isActive, let live = panelResize.liveSize else { return nil }
        return CGSize(width: (live.width / 12).rounded() * 12, height: live.height)
    }

    /// A panel grows in and fades out in place.
    private static var panelTransition: AnyTransition {
        .asymmetric(
            insertion: .scale(scale: 0.92).combined(with: .opacity),
            removal: .scale(scale: 0.96).combined(with: .opacity)
        )
    }

    /// Docks a panel in the corner nearest to `position`. Called as the panel is held as
    /// well as when it is let go, so the chat makes room on the new side while the panel
    /// is still under the pointer, and the panel has its spot the moment it is dropped.
    private func dock(_ id: FloatingPanelID, _ corner: ReferenceWritableKeyPath<ThreadRuntime, PanelDockCorner>, nearest position: CGPoint, scene: PanelScene) {
        let wanted = scene.layout.dockCorner(nearest: position, keeping: runtime[keyPath: corner], docks: scene.docks)
        let locked = scene.lockedSide(excluding: id)
        let next = locked.map { PanelDockCorner.make(side: $0, isTop: wanted.isTop) } ?? wanted
        guard next != runtime[keyPath: corner] else { return }
        runtime[keyPath: corner] = next
    }

    /// The usage panel's corner is one for every chat (see `AppSettings.usagePanelDock`).
    private func dockUsage(nearest position: CGPoint, scene: PanelScene) {
        let wanted = scene.layout.dockCorner(nearest: position, keeping: model.settings.usagePanelDock, docks: scene.docks)
        let locked = scene.lockedSide(excluding: .usage)
        let next = locked.map { PanelDockCorner.make(side: $0, isTop: wanted.isTop) } ?? wanted
        guard next != model.settings.usagePanelDock else { return }
        model.settings.usagePanelDock = next
    }

    private func dockAuto(_ id: UUID, nearest position: CGPoint, scene: PanelScene) {
        let current = runtime.hydraAutoPanelDocks[id] ?? scene.slots[.auto(id)]?.corner ?? runtime.hydraPanelDock.acrossTheColumn
        let wanted = scene.layout.dockCorner(nearest: position, keeping: current, docks: scene.docks)
        let locked = scene.lockedSide(excluding: .auto(id))
        let next = locked.map { PanelDockCorner.make(side: $0, isTop: wanted.isTop) } ?? wanted
        if runtime.hydraAutoPanelDocks[id] != next { runtime.hydraAutoPanelDocks[id] = next }
    }

    /// The held panel takes the slot it is over on its side, live: a free slot
    /// is taken, a taken one on a full side is swapped for the panel's old
    /// slot, otherwise the occupant and the rest move one slot along; the
    /// corners and the order are rewritten from the slots.
    private func reorder(_ id: FloatingPanelID, at position: CGPoint, corner: PanelDockCorner, scene: PanelScene) {
        let side = corner.side
        let others = scene.slots.filter { $0.value.corner.side == side && $0.key != id }
        let capacity = scene.slotsOnSide[side] ?? 1
        let target = scene.layout.slotIndex(at: position, slots: max(capacity, others.count + 1), docks: scene.docks)
        let result = ReorderLayout.reorder(
            moving: id,
            to: target,
            capacity: capacity,
            others: others.mapValues { ReorderLayout.PanelPlace(isTop: $0.corner.isTop, below: $0.below) },
            previous: scene.slots[id].flatMap { $0.corner.side == side ? ReorderLayout.PanelPlace(isTop: $0.corner.isTop, below: $0.below) : nil }
        )
        for (panelID, place) in result.placements {
            setCorner(panelID, PanelDockCorner.make(side: side, isTop: place.isTop))
        }
        let onSide = Set(result.placements.keys)
        let kept = runtime.panelStackOrder.filter { !onSide.contains($0) && $0 != id }
        let next = kept + result.order
        if next != runtime.panelStackOrder { runtime.panelStackOrder = next }
    }

    private func setCorner(_ id: FloatingPanelID, _ corner: PanelDockCorner) {
        switch id {
        case .subagent:
            if runtime.subagentPanelDock != corner { runtime.subagentPanelDock = corner }
        case .hydra:
            if runtime.hydraPanelDock != corner { runtime.hydraPanelDock = corner }
        case .popped:
            if runtime.hydraPoppedPanelDock != corner { runtime.hydraPoppedPanelDock = corner }
        case .usage:
            if model.settings.usagePanelDock != corner { model.settings.usagePanelDock = corner }
        case .artifact:
            if runtime.artifactPanelDock != corner { runtime.artifactPanelDock = corner }
        case .auto(let head):
            if runtime.hydraAutoPanelDocks[head] != corner { runtime.hydraAutoPanelDocks[head] = corner }
        }
    }

    private static func rest(for slot: PanelScene.PanelSlot, scene: PanelScene) -> CGPoint {
        let stacked = scene.docks.stacked(slot.corner, below: slot.below, slots: scene.slotsOnSide[slot.corner.side] ?? 1, layout: scene.layout)
        return CGPoint(x: stacked.x, y: slot.corner.isTop ? stacked.y + slot.lift : stacked.y - slot.lift)
    }
}

/// While a panel is under the pointer the conversation stops answering hit tests (see
/// `PanelDragState`'s `position`): every pointer move during a drag is a hover event, and
/// SwiftUI answers one by walking the responder tree and rendering the view graph again —
/// through the timeline, which is the largest tree in the window. This gate keeps that
/// observation to itself: a drag write re-runs only this modifier, never the column
/// around the panels.
@MainActor
private struct MovingPanelGate: ViewModifier {
    let subagentDrag: PanelDragState
    let hydraDrag: PanelDragState
    let poppedDrag: PanelDragState
    let usageDrag: PanelDragState
    let artifactDrag: PanelDragState
    let autoDrags: [UUID: PanelDragState]

    func body(content: Content) -> some View {
        let moving = subagentDrag.position != nil || hydraDrag.position != nil
            || poppedDrag.position != nil || usageDrag.position != nil
            || artifactDrag.position != nil
            || autoDrags.values.contains { $0.position != nil }
        return content.allowsHitTesting(!moving)
    }
}

/// Makes room for the docked panels on either side and slides the content to its new
/// place, without laying it out at every width in between. Animating the padding itself
/// re-wrapped every visible message and the chat box on each frame of the spring, which
/// stuttered on a long conversation; here the padding snaps (one layout, at the final
/// width) and the content starts where it was and glides over on a transform, which
/// costs nothing per frame. The slide is keyed to a change in the room, never to a
/// measurement: a pane measured for the first time lays out in place, and a window resize
/// or a panel's width grip moves things at once, as they should (`slides` is off then).
/// What the Hydra linger watches: the team panel's presence, and which thread it is on.
private struct HydraPresence: Equatable {
    let threadID: UUID
    let present: Bool
}

extension EnvironmentValues {
    /// How far `ReserveSlide` has pushed its content off the column's leading edge right
    /// now: the leading room a docked panel takes plus the glide that carries the rows
    /// there. The minimap rail cancels it, so it stays on the edge while the rows move.
    @Entry var reserveSlideLeading: CGFloat = 0
    /// The glide alone, so a view can follow the snap and the glide with the rows but
    /// ignore the padding.
    @Entry var reserveSlideOffset: CGFloat = 0
}

/// How the chat box travels between a new thread's centre and its docked spot at the
/// bottom. A critically damped spring: no overshoot, and a reversal mid-flight keeps its
/// speed. Twelve time constants fit 0.42s docking and 0.47s returning, so its response is
/// 2π/12 of each. The fades run on the same clocks as fractions of those durations.
@MainActor
enum ComposerDock {
    static let dockingDuration = 0.42
    static let returningDuration = 0.47
    /// How far the conversation sinks as it fades.
    static let transcriptDrop: CGFloat = 8
    /// Between the new thread's prompt and the top of its box.
    static let promptGap: CGFloat = 28

    static func glide(docking: Bool) -> Animation {
        .spring(response: duration(docking: docking) * 2 * .pi / 12, dampingFraction: 1)
    }

    /// An eased fade over `start...end` of the travel's clock.
    static func phase(_ start: Double, _ end: Double, docking: Bool) -> Animation {
        let duration = duration(docking: docking)
        return .easeInOut(duration: (end - start) * duration).delay(start * duration)
    }

    /// How far up the box is drawn from its docked slot to sit centred: its top 8 points
    /// below the middle of the pane's height less its own.
    static func lift(paneHeight: CGFloat) -> CGFloat {
        guard paneHeight > 0 else { return 0 }
        let height = ComposerArea.heroHeight
        let centred = (paneHeight - height) / 2 + 8
        let docked = paneHeight - ComposerArea.bottomInset - height
        return min(0, centred - docked)
    }

    private static func duration(docking: Bool) -> Double {
        docking ? dockingDuration : returningDuration
    }
}

private struct ReserveSlide: ViewModifier {
    let reserve: PanelReserve
    let slides: Bool
    /// Whether the padding itself glides. The box is one pill and cheap to lay out, so
    /// its width follows the room; the conversation's rows are not, so its padding
    /// snaps and the offset below carries it.
    var animatesWidth = false

    @State private var offset: CGFloat = 0

    func body(content: Content) -> some View {
        content
            .environment(\.reserveSlideLeading, reserve.leading)
            .environment(\.reserveSlideOffset, offset)
            .padding(.leading, reserve.leading)
            .padding(.trailing, reserve.trailing)
            // Only a dock or undock glides; while a panel is dragged or resized the room
            // changes every frame, and the box follows the pointer without a spring.
            .animation(animatesWidth && slides ? Chrome.panelSlide : nil, value: reserve)
            .offset(x: offset)
            .onChange(of: reserve) { old, new in
                // The column centres in the room left, so its centre moves by half the
                // change in the room on either side: start from where it was and glide.
                let shift = ((new.leading - new.trailing) - (old.leading - old.trailing)) / 2
                guard slides, !animatesWidth, shift != 0 else {
                    offset = 0
                    return
                }
                var snap = Transaction()
                snap.disablesAnimations = true
                withTransaction(snap) { offset -= shift }
                withAnimation(Chrome.panelSlide) { offset = 0 }
            }
    }
}

/// Which threads sit in the chat's floating panels. Read from the model once per
/// body, apart from the pane measurements: a live resize then re-lays out geometry
/// without walking any thread list again.
@MainActor
private struct PanelMembers {
    let subagent: ChatThread?
    let isDocked: Bool
    let heads: [ChatThread]
    let popped: ChatThread?
    let isHydraHidden: Bool
    /// The usage panel's providers, when this chat shows one: the chat's own, and the
    /// pair's heads provider when that is another, so both plans' limits stack.
    let usage: PanelUsage?

    init(runtime: ThreadRuntime, model: AppModel) {
        // Both lists come from this chat's own children (see `panelHeads(of:)`), so a head
        // of another chat writing its status leaves this whole body alone.
        subagent = model.panelSubagent(of: runtime.threadID)
        isDocked = subagent != nil
        isHydraHidden = runtime.isHydraPanelHidden
        let team = isHydraHidden ? [] : model.panelHeads(of: runtime.threadID)
        let poppedHead = team.count > 1 ? team.first { $0.id == runtime.hydraPoppedHeadID } : nil
        popped = poppedHead
        heads = team.filter { $0.id != poppedHead?.id }
        if let thread = model.thread(runtime.threadID), model.settings.showsUsagePanel {
            var headsProvider: ProviderKind?
            if model.hydraIsOn(thread), let pair = model.hydraPair(for: thread) {
                let provider = model.hydraHeadsProvider(of: pair)
                headsProvider = provider == thread.provider ? nil : provider
            }
            usage = PanelUsage(provider: thread.provider, headsProvider: headsProvider)
        } else {
            usage = nil
        }
    }
}

/// Whose limits the usage panel shows: the chat's provider, and the heads' when a pair
/// sends them out on another.
struct PanelUsage: Equatable {
    let provider: ProviderKind
    let headsProvider: ProviderKind?
}

/// Everything the chat's floating panels need in one place, worked out once per body:
/// which panels there are, which are docked where, the room they take, and their spots.
@MainActor
private struct PanelScene {
    let layout: SubagentPanelLayout
    /// The helper this thread spawned, if it still has its panel open. It sits in a corner
    /// and takes room from that side of the chat column, so the conversation and the box
    /// centre in the rest and sit beside it.
    let subagent: ChatThread?
    let isDocked: Bool
    /// The team, in its own panel: next to the helper panel when both dock in one corner.
    /// One head can be popped out into a second panel, which leaves the team panel's
    /// list; it only stays out while another head is left behind to keep that panel.
    let heads: [ChatThread]
    let popped: ChatThread?
    /// A panel's place: its corner, how many panels sit under it in that corner's
    /// stack, and how much further from the edge it sits when a usage panel taller
    /// than one slot is under it.
    struct PanelSlot {
        let corner: PanelDockCorner
        let below: Int
        let lift: CGFloat
    }
    /// The heads with a panel of their own.
    let autoPopped: [ChatThread]
    /// The auto-popped head ids, cached so body passes read them instead of
    /// re-mapping the list every frame of a live resize.
    var autoPoppedIDs: [UUID] = []
    let slots: [FloatingPanelID: PanelSlot]
    let slotsOnSide: [PanelDockSide: Int]

    /// The one side every panel must take when the pane cannot hold both (see
    /// `SubagentPanelLayout.fitsBothSides`): the side the other docked panels are on,
    /// the team panel's own when it is among them. Nil when both sides fit or no other
    /// panel is docked, so the panel being placed is free.
    func lockedSide(excluding id: FloatingPanelID) -> PanelDockSide? {
        guard !layout.fitsBothSides else { return nil }
        let others = slots.filter { $0.key != id }
        guard !others.isEmpty else { return nil }
        if let hydra = others[.hydra] { return hydra.corner.side }
        let leading = others.values.count { $0.corner.side == .leading }
        let trailing = others.count - leading
        return leading >= trailing ? .leading : .trailing
    }
    /// The usage panel's own height: what it was dragged to, else its rows, capped at the
    /// room left in its corner under the panels stacked below it (never the heads' compact
    /// height); nil without a usage panel.
    let usageHeight: CGFloat?
    /// The usage panel's providers, when the chat shows one (see `PanelMembers`).
    let usage: PanelUsage?
    let isMeasured: Bool
    let showsHydra: Bool
    let showsPopped: Bool
    let showsUsage: Bool
    let showsArtifact: Bool
    let isHydraDocked: Bool
    /// The sides with a panel docked on them, in a fixed order, as the key for the slides
    /// that make room: it changes with a dock, never with a measurement.
    let dockedSides: [PanelDockSide]
    let reserve: PanelReserve
    let docks: PanelDocks

    var hasHeads: Bool { !heads.isEmpty }

    /// `preferredSize` and `usageHeightOverride` stand in for the stored sizes while a
    /// grip is held (see `PanelResizeState.liveSize`); nil reads Settings.
    init(members: PanelMembers, runtime: ThreadRuntime, model: AppModel, paneSize: CGSize, composerAreaHeight: CGFloat, usageContentHeight: CGFloat?, holdsHydra: Bool = false, preferredSize: CGSize? = nil, usageHeightOverride: CGFloat? = nil) {
        let geometry = Self.geometry(members: members, runtime: runtime, model: model, paneSize: paneSize, composerAreaHeight: composerAreaHeight, usageContentHeight: usageContentHeight, holdsHydra: holdsHydra, preferredSize: preferredSize, usageHeightOverride: usageHeightOverride)
        subagent = members.subagent
        isDocked = members.isDocked
        autoPopped = geometry.autoPopped
        autoPoppedIDs = autoPopped.map(\.id)
        slots = geometry.slots
        slotsOnSide = geometry.slotsOnSide
        usageHeight = geometry.usageHeight
        heads = members.heads.filter { head in !geometry.autoPopped.contains { $0.id == head.id } }
        popped = members.popped
        usage = members.usage
        isMeasured = geometry.isMeasured
        showsHydra = geometry.showsHydra
        showsPopped = geometry.showsPopped
        showsUsage = geometry.showsUsage
        showsArtifact = geometry.showsArtifact
        isHydraDocked = geometry.isHydraDocked
        dockedSides = geometry.dockedSides
        layout = geometry.layout
        reserve = geometry.reserve
        docks = geometry.docks
    }

    /// The geometry alone, from the members and the measured pane: what a resize frame
    /// recomputes, with no model reads of its own.
    struct Geometry {
        let layout: SubagentPanelLayout
        let autoPopped: [ChatThread]
        let slots: [FloatingPanelID: PanelSlot]
        let slotsOnSide: [PanelDockSide: Int]
        let usageHeight: CGFloat?
        let isMeasured: Bool
        let showsHydra: Bool
        let showsPopped: Bool
        let showsUsage: Bool
        let showsArtifact: Bool
        let isHydraDocked: Bool
        let dockedSides: [PanelDockSide]
        let reserve: PanelReserve
        let docks: PanelDocks
    }

    /// The smallest usage panel: its strip and one row.
    static let usageMinimumHeight = HydraPanel.stripHeight + 44

    /// `holdsHydra` keeps the team's panel in the scene after its heads have gone (see
    /// `ChatView.hydraLingers`), so the conversation keeps its room and the panel fades
    /// out over it rather than the column sliding out from under a panel still showing.
    static func geometry(members: PanelMembers, runtime: ThreadRuntime, model: AppModel, paneSize: CGSize, composerAreaHeight: CGFloat, usageContentHeight: CGFloat?, holdsHydra: Bool = false, preferredSize: CGSize? = nil, usageHeightOverride: CGFloat? = nil) -> Geometry {
        let isMeasured = paneSize != .zero
        let preferred = preferredSize ?? model.settings.panelSize
        let showsHydra = (!members.heads.isEmpty || holdsHydra) && isMeasured && !model.isThreadMode(for: runtime.threadID)
        let showsPopped = members.popped != nil && showsHydra
        let showsUsage = members.usage != nil && isMeasured
        let showsArtifact = runtime.isArtifactPanelVisible && isMeasured
        let isHydraDocked = showsHydra
        let helperShowsProgress = members.subagent?.isHydraHead ?? true
        let compact = !model.settings.hydraShowsHeadDetails && helperShowsProgress && (showsHydra || members.subagent != nil)
        // One panel at its natural height is a slot; the usage panel is measured against
        // it, since it has a height of its own and may take more than one.
        let single = SubagentPanelLayout(pane: paneSize, composerAreaHeight: composerAreaHeight, stackDepth: 1, preferred: preferred, compact: compact)
        let slotHeight = single.panelHeight
        let gap = SubagentPanelLayout.gap
        var placed: [(id: FloatingPanelID, corner: PanelDockCorner)] = []
        if members.isDocked { placed.append((.subagent, runtime.subagentPanelDock)) }
        if isHydraDocked { placed.append((.hydra, runtime.hydraPanelDock)) }
        if showsPopped { placed.append((.popped, runtime.hydraPoppedPanelDock)) }
        if showsUsage { placed.append((.usage, model.settings.usagePanelDock)) }
        if showsArtifact { placed.append((.artifact, runtime.artifactPanelDock)) }
        let usageCorner = model.settings.usagePanelDock
        var usageHeight: CGFloat?
        if showsUsage {
            let under = Self.order(placed, by: runtime.panelStackOrder)[.usage]?.below ?? 0
            let room = single.verticalRoom - CGFloat(under) * (slotHeight + gap)
            let wanted = usageHeightOverride ?? model.settings.usagePanelHeight ?? usageContentHeight ?? slotHeight
            usageHeight = min(max(Self.usageMinimumHeight, room), max(Self.usageMinimumHeight, wanted))
        }
        // The room the usage panel takes past its slot, which a panel stacked beyond it
        // steps over.
        let usageLift = max(0, (usageHeight ?? 0) - slotHeight)
        var autoPopped: [ChatThread] = []
        let layoutFitsBothSides = single.fitsBothSides
        // How many panels a side can hold at the smallest they shrink to, three at most:
        // the slots a panel can be dropped in. Counted at the ideal height a tall pane
        // gave one slot a side, and a second panel could only ever take the other corner.
        let smallest = compact ? SubagentPanelLayout.compactHeight : SubagentPanelLayout.minHeight
        let natural = min(3, max(1, Int((single.verticalRoom + gap) / (smallest + gap))))
        if model.settings.hydraAutoPopsHeads, showsHydra, members.heads.count > 1 {
            var candidates = Array(members.heads.dropFirst()).filter { !runtime.hydraAutoPopHeld.contains($0.id) }
            for candidate in candidates where runtime.hydraAutoPanelDocks[candidate.id] != nil {
                let corner = runtime.hydraAutoPanelDocks[candidate.id]!
                placed.append((.auto(candidate.id), corner))
                autoPopped.append(candidate)
            }
            candidates.removeAll { runtime.hydraAutoPanelDocks[$0.id] != nil }
            // Slots the usage panel takes beyond its own: a tall one is worth more than one.
            let usageExtra = usageLift > 0 ? Int(ceil(usageLift / (slotHeight + gap))) : 0
            // A pane too narrow for panels on both sides keeps the heads on the team's side.
            for corner in (layoutFitsBothSides ? [runtime.hydraPanelDock.acrossTheColumn, runtime.hydraPanelDock] : [runtime.hydraPanelDock]) {
                let other = Self.flippedVertically(corner)
                let usageOnSide = showsUsage && (usageCorner == corner || usageCorner == other)
                let used = placed.count { $0.corner == corner } + placed.count { $0.corner == other } + (usageOnSide ? usageExtra : 0)
                let free = max(0, natural - used)
                for _ in 0..<min(free, candidates.count) {
                    let head = candidates.removeFirst()
                    placed.append((.auto(head.id), corner))
                    autoPopped.append(head)
                }
            }
        }
        // Too narrow for both sides: every panel goes to the side the team panel is on,
        // else the fuller side, each keeping its top or bottom.
        if !layoutFitsBothSides {
            let sides = Set(placed.map(\.corner.side))
            if sides.count > 1 {
                let home: PanelDockSide = placed.first { $0.id == .hydra }?.corner.side
                    ?? (placed.count { $0.corner.side == .leading } >= placed.count { $0.corner.side == .trailing } ? .leading : .trailing)
                placed = placed.map { ($0.id, PanelDockCorner.make(side: home, isTop: $0.corner.isTop)) }
            }
        }
        var slotsByID: [FloatingPanelID: PanelSlot] = [:]
        let ordered = Self.order(placed, by: runtime.panelStackOrder)
        let usageBelow = ordered[.usage]?.below
        for (id, entry) in ordered {
            let lift: CGFloat
            if let usageBelow, entry.corner == usageCorner, showsUsage, id != .usage, entry.below > usageBelow {
                lift = usageLift
            } else {
                lift = 0
            }
            slotsByID[id] = PanelSlot(corner: entry.corner, below: entry.below, lift: lift)
        }
        let corners = placed.map(\.corner)
        let sides = Set(corners.map(\.side))
        let dockedSides = [PanelDockSide.leading, .trailing].filter(sides.contains)
        var slotsOnSide: [PanelDockSide: Int] = [:]
        for side in [PanelDockSide.leading, PanelDockSide.trailing] {
            slotsOnSide[side] = max(natural, placed.count { $0.corner.side == side })
        }
        // The height the panels share comes from how tightly a side's slots are taken:
        // slots are spread evenly between the top and bottom spots, so the closest two
        // occupied slots set the tallest panel that leaves them clear. Neighbours share
        // the room by the slot count; panels a slot apart keep half each; one alone keeps
        // its full height. The larger of the two sides' depths, since one layout serves both.
        var stackDepth = 1
        for side in [PanelDockSide.leading, PanelDockSide.trailing] {
            let n = slotsOnSide[side] ?? 1
            let indices = slotsByID.values
                .filter { $0.corner.side == side }
                .map { $0.corner.isTop ? $0.below : n - 1 - $0.below }
                .sorted()
            guard indices.count > 1 else { continue }
            let closest = zip(indices, indices.dropFirst()).map { $1 - $0 }.min() ?? 1
            let depth = Int((Double(n - 1) / Double(max(1, closest))).rounded(.up)) + 1
            stackDepth = max(stackDepth, depth)
        }
        let layout = SubagentPanelLayout(pane: paneSize, composerAreaHeight: composerAreaHeight, stackDepth: stackDepth, preferred: preferred, compact: compact)
        let reserve = PanelReserve(
            leading: sides.contains(.leading) ? layout.composerReserve : 0,
            trailing: sides.contains(.trailing) ? layout.composerReserve : 0
        )
        return Geometry(
            layout: layout,
            autoPopped: autoPopped,
            slots: slotsByID,
            slotsOnSide: slotsOnSide,
            usageHeight: usageHeight,
            isMeasured: isMeasured,
            showsHydra: showsHydra,
            showsPopped: showsPopped,
            showsUsage: showsUsage,
            showsArtifact: showsArtifact,
            isHydraDocked: isHydraDocked,
            dockedSides: dockedSides,
            reserve: reserve,
            docks: PanelDocks(layout: layout, reserve: reserve)
        )
    }

    static func order(_ placed: [(id: FloatingPanelID, corner: PanelDockCorner)], by stackOrder: [FloatingPanelID]) -> [FloatingPanelID: (corner: PanelDockCorner, below: Int)] {
        var rank: [FloatingPanelID: Int] = [:]
        for id in stackOrder where rank[id] == nil {
            rank[id] = rank.count
        }
        var out: [FloatingPanelID: (corner: PanelDockCorner, below: Int)] = [:]
        let corners = Set(placed.map(\.corner))
        for corner in corners {
            let inCorner = placed.enumerated().filter { $0.element.corner == corner }
                .sorted {
                    let left = (rank[$0.element.id] ?? Int.max, $0.offset)
                    let right = (rank[$1.element.id] ?? Int.max, $1.offset)
                    return left < right
                }
                .map(\.element)
            for (below, entry) in inCorner.enumerated() {
                out[entry.id] = (entry.corner, below)
            }
        }
        return out
    }

    private static func flippedVertically(_ corner: PanelDockCorner) -> PanelDockCorner {
        switch corner {
        case .topLeading: .bottomLeading
        case .bottomLeading: .topLeading
        case .topTrailing: .bottomTrailing
        case .bottomTrailing: .topTrailing
        }
    }
}

/// The "jump to latest" button floating above the chat box while the reader is scrolled up.
struct JumpToLatestButton: View {
    let scrollState: TimelineScrollState

    var body: some View {
        if scrollState.showsJumpButton {
            ChromeCircleButton(symbol: "arrow.down", help: "Jump to latest") {
                scrollState.jumpToLatest()
            }
            .padding(.bottom, 10)
            .frame(height: 0, alignment: .bottom)
            .transition(
                .asymmetric(
                    insertion: .scale(scale: 0.6).combined(with: .opacity).combined(with: .offset(y: 10)),
                    removal: .scale(scale: 0.85).combined(with: .opacity).combined(with: .offset(y: 6))
                )
            )
        }
    }
}

/// The sticky glass controls across the top of the conversation.
private struct ChatChromeRow: View {
    @Environment(AppModel.self) private var model
    let runtime: ThreadRuntime
    let scrollChrome: ChromeScrollModel
    let title: String
    let project: Project?
    let directory: String
    let git: GitStatusModel

    var body: some View {
        // Follows the buttons, not the sidebar's state: they leave for the sidebar only once it
        // is wide enough to hold them, and the row closes up as they go.
        let sidebarVisible = model.sidebar.holdsTrafficLights
        // One glass pass for the whole row. The row floats over the conversation, so its
        // capsules sample fresh content on every scrolled frame; drawn separately, each was
        // a pass of its own. The spacing is well under the gaps, so nothing morphs together.
        GlassEffectContainer(spacing: 2) {
            HStack(alignment: .center, spacing: 10) {
                // With the sidebar away, its list is one press away; with the sidebar present,
                // it folds it back up. Not when the list floats as the only sidebar
                // (see `AppSettings.sidebarOnlyFloats`): there is nothing to open.
                if !(model.settings.sidebarFloats && model.settings.sidebarOnlyFloats) {
                    ThreadsButton()
                        .transition(.softAppear)
                }
                ChromeCircleButton(symbol: "square.and.pencil", help: "New thread" + ShortcutStore.hint(for: .newThread)) {
                    model.newThread(in: project)
                }
                if let thread = model.thread(runtime.threadID) {
                    // The team mark, once Hydra is on in Settings: always active in every
                    // chat until switched off there. A head leads no team of its own. In
                    // thread-contained mode the eye goes with the panel it hides: the mark
                    // stays, opening the heads' own threads instead.
                    if model.settings.hydraEnabled, !thread.isHelper {
                        HydraButton(thread: thread, runtime: runtime)
                            .transition(.softAppear)
                        if !model.isThreadMode(for: runtime.threadID) {
                            ChromeCircleButton(
                                symbol: runtime.isHydraPanelHidden ? "eye.slash" : "eye",
                                help: runtime.isHydraPanelHidden ? "Show Hydra panel" + ShortcutStore.hint(for: .toggleHydraPanel) : "Hide Hydra panel" + ShortcutStore.hint(for: .toggleHydraPanel)
                            ) {
                                withAnimation(Chrome.panelSlide) { runtime.isHydraPanelHidden.toggle() }
                            }
                        }
                    }
                    PermissionMenu(thread: thread)
                }
                if git.isRepository(directory) {
                    BranchMenu(runtime: runtime, directory: directory, git: git)
                }
                ChatChromeTitle(runtime: runtime, title: title)
                    // The thread's title cuts on a switch; it must never crossfade.
                    // Animated, the old and new titles ghost over each other
                    // mid-flight. Scroll progress still drives it per frame.
                    .animation(nil, value: title)
                // The row spans the pane: the title above absorbs overflow by truncating
                // (its own `lineLimit(1)`), and the trailing capsules stay pinned fully
                // on screen. Without this slack the row hugged its ideal width, a long
                // branch or title pushed the right-side controls off the edge, and the
                // window's rounded corner clipped them.
                Spacer(minLength: 0)
                HStack(spacing: 8) {
                    ChromeCapsule {
                        OpenInMenu(directory: directory)
                        if let project {
                            ChromeDivider()
                            ScriptsMenu(project: project, runtime: runtime)
                        }
                        if git.isRepository(directory) {
                            ChromeDivider()
                            GitActionsMenu(runtime: runtime, directory: directory, git: git)
                        }
                    }
                    // The icon-only capsule: browser, terminal and changes stay one height.
                    // The title-bearing Artifacts button sits in its own capsule so its taller
                    // label row can't bump this icon row's height (a title control in a
                    // capsule drags the whole capsule's height up with it).
                    ChromeCapsule {
                        ChromeIconButton(symbol: "globe", isActive: runtime.isBrowserSectionVisible, help: "Browser" + ShortcutStore.hint(for: .browserToggle)) {
                            withAnimation(Chrome.panelSlide) { runtime.isBrowserSectionVisible.toggle() }
                        }
                        ChromeDivider()
                        ChromeIconButton(symbol: "terminal", isActive: runtime.isTerminalVisible, help: "Terminal" + ShortcutStore.hint(for: .toggleTerminal)) {
                            runtime.isTerminalVisible.toggle()
                        }
                        ChromeDivider()
                        ChromeIconButton(symbol: "plusminus", isActive: runtime.isDiffVisible, help: "Changes" + ShortcutStore.hint(for: .toggleChanges)) {
                            runtime.toggleDiff()
                        }
                        ChromeDivider()
                        ChromeIconButton(symbol: "chevron.left.forwardslash.chevron.right", isActive: runtime.isIDESectionVisible, help: "IDE") {
                            withAnimation(Chrome.panelSlide) { runtime.isIDESectionVisible.toggle() }
                        }
                    }
                    ChromeCapsule {
                        ChromeTextButton(symbol: "checklist", title: "Artifacts", help: "Artifacts panel") {
                            withAnimation(Chrome.panelSlide) { runtime.isArtifactPanelVisible.toggle() }
                        }
                    }
                }
            }
        }
        // With the sidebar hidden the native window buttons sit over this row, so it steps clear of them.
        .padding(.leading, sidebarVisible ? 0 : Chrome.trafficLightsWidth + Chrome.trafficLightClearance)
        .padding(.horizontal, Chrome.chromeHorizontalPadding)
        .padding(.top, Chrome.chromeTopPadding)
        .animation(Chrome.panelSlide, value: sidebarVisible)
    }
}

/// The thread title in the chrome row, next to the branch picker. A real Button so the
/// extended title bar (which drags the window from this row's gaps) never swallows the
/// click: buttons take their presses while the gaps around them still move the window.
/// Always visible; the scroll-faded compact title it replaces stayed invisible and
/// untappable at rest.
private struct ChatChromeTitle: View {
    @Environment(AppModel.self) private var model
    let runtime: ThreadRuntime
    let title: String

    @State private var isPresented = false
    @State private var isRenaming = false
    @State private var renameText = ""

    var body: some View {
        Button {
            renameText = title
            isPresented.toggle()
        } label: {
            Text(verbatim: title.isEmpty ? "New thread" : title)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(title.isEmpty ? Chrome.secondaryText : Chrome.primaryText)
                .lineLimit(1)
                .truncationMode(.tail)
                .padding(.vertical, 6)
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .help("Thread title — click to copy or rename")
        .accessibilityLabel(Text("Thread title"))
        .accessibilityAddTraits(.isButton)
        // The popover hangs off the title's own width, so it opens under the words;
        // the row's leftover width (below) is not the button's, or a short title
        // opened its menu far off to the right, over the middle of the chat.
        .popover(isPresented: $isPresented, arrowEdge: .bottom) {
            PopoverMenu {
                PopoverSectionHeader("Thread title")
                PopoverItem("Copy title", symbol: "doc.on.doc") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(title, forType: .string)
                }
                PopoverItem("Rename…", symbol: "pencil") {
                    renameText = title
                    isRenaming = true
                }
            }
        }
        .alert("Rename thread", isPresented: $isRenaming) {
            TextField("Title", text: $renameText)
            Button("Rename") {
                model.rename(runtime.threadID, to: renameText)
            }
            Button("Cancel", role: .cancel) {}
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// The sidebar's toggle button in the toolbar, showing and hiding the sidebar.
private struct ThreadsButton: View {
    @Environment(AppModel.self) private var model
    @State private var isPresented = false

    var body: some View {
        let isVisible = model.sidebar.isVisible
        let helpText = (isVisible ? "Hide sidebar" : "Show sidebar") + ShortcutStore.hint(for: .toggleSidebar)
        ChromeCircleButton(symbol: "sidebar.left", help: helpText) {
            withAnimation(Chrome.panelSlide) {
                model.sidebar.toggle()
            }
        }
        .contextMenu {
            Button("Threads in popover…") {
                isPresented = true
            }
        }
        .popover(isPresented: $isPresented, arrowEdge: .bottom) {
            SidebarView(inPopover: true, dismiss: { isPresented = false })
                .frame(width: model.sidebar.width, height: 560)
                .presentedChrome()
        }
        // The capture run hangs the list's still from the button, where the app shows it.
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { frame in
            if WebsiteCaptures.isEnabled { WebsiteCaptures.threadsButtonFrame = frame }
        }
    }
}

@MainActor
@Observable
final class GitStatusModel {
    /// The git state per directory: a thread switch shows the directory's last
    /// read immediately, never the previous thread's.
    private struct Status {
        var isRepository = false
        var status: GitStatus?
        var branches: [GitBranch] = []
        var remoteURL: URL?
    }
    private var statuses: [String: Status] = [:]
    /// The read in flight per directory: concurrent refreshes for one directory
    /// coalesce into one git process run.
    private var inFlight: [String: Task<Void, Never>] = [:]
    /// The operation in flight per directory, shown only on that directory's
    /// chrome row: one thread committing never labels another's row.
    private var activities: [String: String] = [:]

    func isRepository(_ directory: String) -> Bool {
        statuses[directory]?.isRepository ?? false
    }
    func status(_ directory: String) -> GitStatus? {
        statuses[directory]?.status
    }
    func branches(_ directory: String) -> [GitBranch] {
        statuses[directory]?.branches ?? []
    }
    func remoteURL(_ directory: String) -> URL? {
        statuses[directory]?.remoteURL
    }
    func activity(_ directory: String) -> String? {
        activities[directory]
    }

    private struct Snapshot {
        var isRepository = false
        var status: GitStatus?
        var branches: [GitBranch] = []
        var remoteURL: URL?
        var fetchedAt = Date.now
    }

    /// The last read per directory, shared by every chat. Switching threads shows the branch at
    /// once and only runs git again when the read is stale, a turn changed files, or forced.
    /// Bounded: the oldest-touched is dropped when it passes 32.
    private static var snapshots: [String: Snapshot] = [:]
    private static var snapshotOrder: [String] = []
    private static let snapshotLimit = 32
    private static let freshness: TimeInterval = 30

    func refresh(_ directory: String, force: Bool = true) async {
        // A read already in flight for this directory: coalesce into it instead
        // of running git in parallel.
        if let inFlight = inFlight[directory] {
            await inFlight.value
            return
        }
        if let cached = Self.snapshots[directory] {
            // Show the last read at once; the switch never shows another thread's.
            statuses[directory] = Status(isRepository: cached.isRepository, status: cached.status, branches: cached.branches, remoteURL: cached.remoteURL)
            if !force, Date.now.timeIntervalSince(cached.fetchedAt) < Self.freshness { return }
        }
        let task = Task { @MainActor in
            let git = Git(directory)
            var snapshot = Snapshot(isRepository: await git.isRepository())
            if snapshot.isRepository {
                async let status = git.status()
                async let branches = git.branches()
                async let remoteURL = git.remoteWebURL()
                snapshot.status = await status
                snapshot.branches = await branches
                snapshot.remoteURL = await remoteURL
            }
            snapshot.fetchedAt = .now
            Self.touch(directory, snapshot)
            // Last-write-wins: the newest finished read owns the directory's state.
            statuses[directory] = Status(isRepository: snapshot.isRepository, status: snapshot.status, branches: snapshot.branches, remoteURL: snapshot.remoteURL)
        }
        inFlight[directory] = task
        defer { inFlight[directory] = nil }
        await task.value
    }

    private static func touch(_ directory: String, _ snapshot: Snapshot) {
        snapshots[directory] = snapshot
        snapshotOrder.removeAll { $0 == directory }
        snapshotOrder.append(directory)
        while snapshotOrder.count > snapshotLimit {
            snapshots[snapshotOrder.removeFirst()] = nil
        }
    }

    func perform(_ directory: String, _ activity: String, _ work: () async throws -> Void) async -> Error? {
        activities[directory] = activity
        defer { if activities[directory] == activity { activities[directory] = nil } }
        do {
            try await work()
            return nil
        } catch {
            return error
        }
    }
}

/// The thread's permission level: how much the agent may do without asking.
private struct PermissionMenu: View {
    @Environment(AppModel.self) private var model
    let thread: ChatThread

    var body: some View {
        ChromeCircleMenu(symbol: thread.runtimeMode.symbol, help: "\(thread.runtimeMode.title) · \(thread.runtimeMode.summary)") {
            PopoverSectionHeader("Permissions")
            ForEach(RuntimeMode.allCases) { mode in
                PopoverItem(mode.title, symbol: mode.symbol, isChecked: thread.runtimeMode == mode, isEnabled: thread.provider.supports(mode)) {
                    let wasLeading = model.hydraIsOn(thread)
                    model.updateThread(thread.id) { $0.runtimeMode = mode }
                    if wasLeading, let updated = model.thread(thread.id), model.hydraIsHeldByMode(updated) {
                        model.showToast(AppModel.hydraModeNote(updated.provider))
                    }
                }
            }
        }
    }
}

private struct BranchMenu: View {
    @Environment(AppModel.self) private var model
    let runtime: ThreadRuntime
    let directory: String
    let git: GitStatusModel

    @State private var isNamingBranch = false
    @State private var branchName = ""

    var body: some View {
        ChromeTextMenu(
            symbol: "arrow.triangle.branch",
            title: git.activity(directory) ?? git.status(directory)?.branch ?? "Detached",
            help: "Branch"
        ) {
            PopoverSectionHeader("Switch branch")
            ForEach(git.branches(directory).prefix(25)) { branch in
                PopoverItem(
                    branch.name,
                    isChecked: branch.isCurrent,
                    isEnabled: !branch.isCurrent && !runtime.isRunning
                ) {
                    switchBranch(branch.name)
                }
            }
            PopoverDivider()
            PopoverItem("New branch…", symbol: "plus") {
                branchName = ""
                isNamingBranch = true
            }
            if runtime.thread?.worktreePath == nil, runtime.turns.isEmpty {
                PopoverItem("Use a new worktree for this thread", symbol: "square.stack.3d.up") {
                    Task { await model.createWorktree(for: runtime.threadID) }
                }
            }
        }
        .alert("New branch", isPresented: $isNamingBranch) {
            TextField("Branch name", text: $branchName)
            Button("Create") { createBranch() }
            Button("Cancel", role: .cancel) {}
        }
    }

    private func switchBranch(_ name: String) {
        Task {
            let repository = Git(directory)
            if let error = await git.perform(directory, "Switching", { try await repository.switchBranch(name) }) {
                model.alert = AppAlert(title: "Could not switch branch", message: error.localizedDescription)
            }
            await git.refresh(directory)
        }
    }

    private func createBranch() {
        let name = branchName.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: " ", with: "-")
        guard !name.isEmpty else { return }
        Task {
            let repository = Git(directory)
            if let error = await git.perform(directory, "Creating", { try await repository.createBranch(name) }) {
                model.alert = AppAlert(title: "Could not create branch", message: error.localizedDescription)
            }
            await git.refresh(directory)
        }
    }
}

private struct OpenInMenu: View {
    let directory: String

    var body: some View {
        ChromeMenuButton(symbol: "arrow.up.forward.app", help: "Open in another app") {
            PopoverSectionHeader("Open in")
            PopoverItem("Finder", image: Workspace.finderIcon) {
                NSWorkspace.shared.open(URL(fileURLWithPath: directory))
            }
            ForEach(Workspace.installedEditors) { editor in
                PopoverItem(editor.name, symbol: "chevron.left.forwardslash.chevron.right", image: Workspace.icon(for: editor)) {
                    Workspace.open(directory, with: editor)
                }
            }
            PopoverDivider()
            PopoverItem("Copy path", symbol: "doc.on.doc") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(directory, forType: .string)
            }
        }
    }
}

private struct ScriptsMenu: View {
    @Environment(AppModel.self) private var model
    let project: Project
    let runtime: ThreadRuntime

    @State private var isEditing = false

    var body: some View {
        ChromeMenuButton(symbol: "play", help: "Run a project script") {
            if !project.scripts.isEmpty {
                PopoverSectionHeader("Scripts")
                ForEach(project.scripts) { script in
                    PopoverItem(script.name, symbol: script.symbol) {
                        model.runScript(script, threadID: runtime.threadID)
                    }
                }
                PopoverDivider()
            }
            PopoverItem(project.scripts.isEmpty ? "Add a script…" : "Edit scripts…", symbol: project.scripts.isEmpty ? "plus" : "pencil") {
                isEditing = true
            }
        }
        .sheet(isPresented: $isEditing) {
            ScriptsEditor(projectID: project.id)
                .presentedChrome()
                // The panel is a sheet, so the Settings window's own backdrop is not under it:
                // it paints the same glass at the same setting, clipped to the same curve, so
                // the two panels read as one window's worth of chrome.
                .presentationCornerRadius(Chrome.windowCornerRadius)
                .presentationBackground { WindowBackdrop(opacity: model.settings.backdropOpacity) }
        }
    }
}

private struct GitActionsMenu: View {
    @Environment(AppModel.self) private var model
    let runtime: ThreadRuntime
    let directory: String
    let git: GitStatusModel

    @State private var isCommitting = false

    var body: some View {
        let changed = git.status(directory)?.changedFiles ?? 0
        ChromeMenuButton(symbol: "arrow.triangle.pull", help: changed == 0 ? "Commit, push and open pull requests" : "\(changed) changed files") {
            PopoverNote(changed == 1 ? "1 changed file" : "\(changed) changed files")
            PopoverDivider()
            PopoverItem("Commit…", symbol: "checkmark.circle", isEnabled: changed > 0) { isCommitting = true }
            PopoverItem("Push", symbol: "arrow.up.circle") { push() }
            PopoverItem("Create pull request", symbol: "arrow.triangle.pull") { openPullRequest() }
            if let url = git.remoteURL(directory) {
                PopoverDivider()
                PopoverItem("Open repository", symbol: "safari") { NSWorkspace.shared.open(url) }
            }
        }
        .sheet(isPresented: $isCommitting) {
            CommitSheet(runtime: runtime, directory: directory, git: git)
                .presentedChrome()
        }
    }

    private func push() {
        Task {
            let repository = Git(directory)
            if let error = await git.perform(directory, "Pushing", { try await repository.push() }) {
                model.alert = AppAlert(title: "Push failed", message: error.localizedDescription)
            }
            await git.refresh(directory)
        }
    }

    private func openPullRequest() {
        Task {
            let repository = Git(directory)
            var url: URL?
            let error = await git.perform(directory, "Opening pull request") {
                try await repository.push()
                let subject = (try? await repository.output(["log", "-1", "--pretty=%s"]))?
                    .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let body = (try? await repository.output(["log", "-1", "--pretty=%b"]))?
                    .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                url = try await repository.createPullRequest(
                    title: subject.isEmpty ? "Update" : subject,
                    body: body.isEmpty ? "Opened from Ensembyte." : body
                )
            }
            if let error {
                model.alert = AppAlert(title: "Could not open a pull request", message: error.localizedDescription)
            } else if let url {
                NSWorkspace.shared.open(url)
            }
            await git.refresh(directory)
        }
    }
}

private struct CommitSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let runtime: ThreadRuntime
    let directory: String
    let git: GitStatusModel

    @State private var message = ""
    @State private var summary = ""
    @State private var isGenerating = false
    @State private var isCommitting = false
    @State private var pushesAfterCommit = false
    @State private var isLoadingChanges = false
    @State private var loadError: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Commit changes")
                .font(.system(size: 17, weight: .semibold))
            if !summary.isEmpty {
                ScrollView {
                    Text(summary)
                        .font(.system(size: 11, design: .monospaced))
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 110)
                .padding(10)
                .background(Chrome.overlay(0.05), in: .rect(cornerRadius: 12, style: .continuous))
            } else if let error = loadError {
                Text(verbatim: error)
                    .font(.system(size: 12))
                    .foregroundStyle(Chrome.danger)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(10)
                    .background(Chrome.overlay(0.05), in: .rect(cornerRadius: 12, style: .continuous))
            } else if isLoadingChanges {
                ProgressView()
                    .controlSize(.small)
                    .padding(10)
                    .background(Chrome.overlay(0.05), in: .rect(cornerRadius: 12, style: .continuous))
            }
            ZStack(alignment: .topLeading) {
                TextEditor(text: $message)
                    .font(.system(size: 13))
                    .scrollContentBackground(.hidden)
                    .padding(8)
                if message.isEmpty {
                    Text(isGenerating ? "Writing a message…" : "Commit message")
                        .foregroundStyle(Chrome.secondaryText)
                        .padding(.horizontal, 13)
                        .padding(.vertical, 8)
                        .allowsHitTesting(false)
                }
            }
            .frame(minHeight: 130)
            .background(Chrome.overlay(0.05), in: .rect(cornerRadius: 12, style: .continuous))
            HStack(spacing: 12) {
                // Nothing writes the message with text generation off or its provider signed
                // out, so the button says where to turn it on instead of doing nothing.
                let canGenerate = model.textEngine(preferring: runtime.thread?.provider) != nil
                // Nothing generates from: while the working changes are still reading, or
                // they failed, there is no diff to write a message from.
                let changesReady = loadError == nil && !isLoadingChanges
                Button {
                    Task { await generate() }
                } label: {
                    Label {
                        Text("Write for me")
                    } icon: {
                        if isGenerating {
                            ProgressView()
                                .controlSize(.small)
                        } else {
                            Image(systemName: "sparkles")
                        }
                    }
                }
                .buttonStyle(.glass)
                .disabled(isGenerating || !canGenerate || !changesReady)
                .help(canGenerate ? "Write a commit message from these changes" : "Turn on text generation in Settings > Source control")
                Toggle("Push after committing", isOn: $pushesAfterCommit)
                    .toggleStyle(.checkbox)
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                    .buttonStyle(.glass)
                Button("Commit") { Task { await commit() } }
                    .buttonStyle(.glassProminent)
                    .disabled(
                        message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                            || isCommitting
                            || loadError != nil
                            || isLoadingChanges
                    )
            }
        }
        .padding(20)
        .frame(width: 560)
        .task {
            isLoadingChanges = true
            defer { isLoadingChanges = false }
            do {
                let changes = try await Git(directory).fetchWorkingChanges()
                summary = changes.summary
                if message.isEmpty { await generate(changes: changes) }
            } catch {
                loadError = error.localizedDescription
            }
        }
    }

    private func generate(changes: (summary: String, patch: String)? = nil) async {
        guard let engine = model.textEngine(preferring: runtime.thread?.provider) else { return }
        isGenerating = true
        defer { isGenerating = false }
        let resolved: (summary: String, patch: String)
        if let changes {
            resolved = changes
        } else {
            resolved = await Git(directory).workingChanges()
        }
        if let text = await TextGeneration.commitMessage(
            summary: resolved.summary,
            patch: resolved.patch,
            instructions: model.settings.commitInstructions,
            engine: engine,
            directory: URL(fileURLWithPath: directory)
        ) {
            message = text
        }
    }

    private func commit() async {
        isCommitting = true
        defer { isCommitting = false }
        let repository = Git(directory)
        let text = message.trimmingCharacters(in: .whitespacesAndNewlines)
        let pushes = pushesAfterCommit
        let error = await git.perform(directory, "Committing") {
            try await repository.commitAll(message: text)
            if pushes { try await repository.push() }
        }
        await git.refresh(directory)
        if let error {
            model.alert = AppAlert(title: "Commit failed", message: error.localizedDescription)
        } else {
            dismiss()
        }
    }
}

private struct ScriptsEditor: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let projectID: UUID

    @State private var scripts: [ProjectScript] = []

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Project scripts")
                .font(.system(size: 17, weight: .semibold))
            Text("Scripts run in a terminal at the project root. Ensembyte also picks up scripts from ensembyte.json or swarm-code.json.")
                .font(.system(size: 12))
                .foregroundStyle(Chrome.secondaryText)
            ScrollView {
                VStack(spacing: 10) {
                    ForEach($scripts) { $script in
                        ChromeCard {
                            VStack(alignment: .leading, spacing: 8) {
                                HStack {
                                    TextField("Name", text: $script.name)
                                        .textFieldStyle(.roundedBorder)
                                    Button(role: .destructive) {
                                        scripts.removeAll { $0.id == script.id }
                                    } label: {
                                        Image(systemName: "trash")
                                    }
                                    .buttonStyle(.borderless)
                                }
                                TextField("Command", text: $script.command)
                                    .textFieldStyle(.roundedBorder)
                                    .font(.system(size: 12, design: .monospaced))
                                    // A script with no command used to be dropped on save
                                    // without a word; the row says what it is missing.
                                    .overlay {
                                        if Self.isIncomplete(script) {
                                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                                .strokeBorder(Chrome.danger.opacity(0.65), lineWidth: 1)
                                        }
                                    }
                                Toggle("Run when a worktree is created", isOn: $script.runOnWorktreeCreate)
                                    .toggleStyle(.checkbox)
                            }
                            .padding(14)
                        }
                    }
                }
            }
            .frame(minHeight: 220)
            HStack {
                Button {
                    scripts.append(ProjectScript(name: "New script", command: ""))
                } label: {
                    Label("Add script", systemImage: "plus")
                }
                .buttonStyle(.glass)
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                    .buttonStyle(.glass)
                let incomplete = scripts.contains(where: Self.isIncomplete)
                Button("Save") {
                    model.updateProject(projectID) { $0.scripts = scripts }
                    dismiss()
                }
                .buttonStyle(.glassProminent)
                .disabled(incomplete)
                .help(incomplete ? "Every script needs a command." : "Save these scripts")
            }
        }
        .padding(20)
        .frame(width: 580, height: 460)
        .onAppear { scripts = model.project(projectID)?.scripts ?? [] }
    }

    /// A script with nothing to run. Saving is held until every row has a command.
    private static func isIncomplete(_ script: ProjectScript) -> Bool {
        script.command.trimmingCharacters(in: .whitespaces).isEmpty
    }
}
