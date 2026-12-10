import AppKit
import SwiftUI

struct SidebarView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// Shown from the chat's Threads button while the sidebar is hidden: the same list in a
    /// popover, without the window buttons' clearance or the window-dragging background, and
    /// picking a thread closes it.
    var inPopover = false
    var dismiss: (() -> Void)? = nil

    @State private var search = ""
    @State private var isAddingProject = false
    @State private var isCreatingGroup = false
    @State private var newGroupForThreadID: UUID?
    @State private var renamingGroup: SidebarGroup?
    @State private var groupNameText = ""
    @State private var renaming: RenamingThreadPopover?
    @State private var renameText = ""
    /// The thread row whose delete popover is open, keyed by both thread id and item id so
    /// mirrored running rows never present duplicate popovers.
    @State private var pendingDeletion: PendingThreadPopover?
    /// The thread row whose archive question is open, keyed by item id the same way.
    @State private var pendingArchive: PendingThreadPopover?
    /// A delete the popover confirmed, carried out once the popover has closed (see
    /// `confirmDeletion` and `deletePopover`).
    @State private var confirmedDeletion: ConfirmedDeletion?
    /// Whether a delete popover's content is on screen, from its appearance to its
    /// disappearance: a confirmed delete waits for it to go. One flag serves every row,
    /// since only one delete popover is ever open.
    @State private var isDeletePopoverShown = false
    /// Carries context-menu intents (rename, delete) outside any row's @State, so an AppKit
    /// menu's callbacks never retain a row's state storage. The menu posts a value-type
    /// request here (holding this box weakly); the list takes it up below.
    @State private var menuRequests = SidebarMenuRequests()
    /// The live reorder, exactly the queue's: the grabbed row follows the pointer, its
    /// helpers with it, and neighbours slide across as its centre passes theirs.
    @State private var drag = RowDrag<UUID>()
    /// Every row's height by its item id. A thread's slot is its own row plus the helper
    /// rows under it, so a dragged row crosses a neighbour with helpers in one go. Kept out
    /// of observation like the frames below: every row reports its height as the list lays
    /// out, and only a drag ever reads them, so a report must not re-run the list.
    @State private var rowHeights = RowHeights()
    /// The list's frame in the window, for a settling row's glide: it is clipped to the
    /// list and heads for its edge when its new place is out of view. Kept out of
    /// observation the way a row's frame is: resizing updates it, only a settle reads it.
    @State private var listFrame = FrameHolder()
    /// Every open thread row's frame in the list, by thread id, for the one drag gesture
    /// below to find the row under the pointer at the grab. Kept out of observation like
    /// the heights: the rows report as they lay out, only a grab reads them.
    @State private var rowFrames = RowFrames()
    @State private var groupFrames = GroupSectionFrames()
    @State private var dragStartY: CGFloat?
    @State private var dropTargetGroupID: UUID?
    @State private var pendingGroupDrop: SidebarGroupDropTarget.Action = .unchanged
    /// The grabbed row's peers and their slot heights, taken once at the grab and again
    /// after each swap, so a pointer move never rebuilds the list to find them.
    @State private var dragPeers: DragPeers?
    /// The built list, kept while its inputs stand (see `SidebarItemCache`): a render
    /// that changed no thread, project or setting hands back the same items.
    @State private var itemCache = SidebarItemCache()
    /// While the list scrolls its rows take no hover and no clicks, the way the timeline's
    /// do: a click cannot land on a moving row anyway, and skipping the hover states keeps
    /// a scroll at one layout pass per frame.
    @State private var isListScrolling = false
    /// Settles `isListScrolling` back to false 150 ms after the last scroll movement, so
    /// wheel ticks (which report no scroll phase) re-arm the freeze instead of flickering it.
    @State private var scrollSettle: Task<Void, Never>?
    @FocusState private var isListFocused: Bool
    @State private var focusedItemID: String?

    private var query: String {
        search.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// The list's own coordinate space: the rows report their frames in it and the drag
    /// gesture reads its locations in it, whatever the scroll position.
    private nonisolated static let listSpace = "sidebar-list"

    var body: some View {
        // Where every thread sits, worked out once per pass: the grouping and the list below
        // are rebuilt only when this changes, not on every field change of every thread.
        let placements = threadPlacements
        let helpers = helpersByParent(placements: placements)
        VStack(alignment: .leading, spacing: 0) {
            // Clears the native window buttons that float over the sidebar's top corner.
            if !inPopover {
                Color.clear
                    .frame(height: Chrome.trafficLightDiameter)
                    .padding(.top, Chrome.trafficLightTop)
            }

            HStack(spacing: 6) {
                SidebarSearchField(
                    text: $search,
                    prompt: "Search threads",
                    onSubmit: {
                        if let first = searchResults(helpers: helpers).first?.threads.first {
                            model.selectedThreadID = first.id
                            if inPopover { dismiss?() }
                        }
                    },
                    onMove: { moveSearchSelection(by: $0, helpers: helpers) }
                )
                ActivityViewToggle(isOn: Binding(
                    get: { model.settings.sidebarActivityView },
                    set: { model.settings.sidebarActivityView = $0 }
                ))
            }
            .padding(.horizontal, Chrome.listInset)
            .padding(.top, inPopover ? 12 : 14)

            let runningEntries = query.isEmpty ? SidebarRunningProminence.entries(threads: model.threads, isRuntimeRunning: isThreadRunning) : []
            let runningTriggerIDs = SidebarRunningProminence.runningSet(from: runningEntries)
            let autoPinnedTriggerIDs = query.isEmpty ? currentAutoPinnedIDs() : []
            let builtItems = query.isEmpty ? listItems(
                placements: placements,
                helpers: helpers,
                runningEntries: runningEntries,
                runningSet: runningTriggerIDs,
                autoPinnedIDs: autoPinnedTriggerIDs
            ) : []
            let focusRows = query.isEmpty ? focusableRows(from: builtItems, autoPinnedIDs: autoPinnedTriggerIDs) : searchFocusableRows(helpers: helpers, autoPinnedIDs: autoPinnedTriggerIDs)

            ScrollViewReader { proxy in
                ScrollView(.vertical) {
                    LazyVStack(alignment: .leading, spacing: 1) {
                        if query.isEmpty {
                            // One list for both layouts: a thread keeps its row when the layout changes, so the
                            // row grows or shrinks and slides to its new place instead of being replaced.
                            ForEach(builtItems) { item in
                                itemView(item)
                                    .overlay { focusRingOverlay(itemID: item.id) }
                                    .transition(rowTransition(item))
                            }
                        } else {
                            searchList(helpers: helpers)
                        }
                    }
                    .allowsHitTesting(!isListScrolling)
                    .animation(
                        SidebarMotion.slide(reduceMotion: reduceMotion, isDragging: drag.id != nil),
                        value: SidebarAnimationTrigger(
                            threads: model.threads,
                            projectExpanded: model.projects.map(\.isExpanded),
                            groups: model.sidebarGroups,
                            settledCollapsed: model.settings.settledCollapsed,
                            collapsedHeadGroups: model.settings.collapsedSidebarGroups,
                            sidebarActivityView: model.settings.sidebarActivityView,
                            hydraAutoHidesIdleHeads: model.settings.hydraAutoHidesIdleHeads,
                            runningIDs: runningTriggerIDs,
                            runningCollapsed: model.settings.runningSectionCollapsed,
                            autoPinnedIDs: autoPinnedTriggerIDs
                        )
                    )
                    .padding(.horizontal, Chrome.listInset)
                    .padding(.top, 12)
                    .padding(.bottom, 8)
                    .coordinateSpace(name: Self.listSpace)
                    // One drag gesture for the whole list, ahead of every row's own click: the
                    // row under the pointer at the grab is the one that moves (a settled or
                    // helper row reports no frame, so a drag from one goes nowhere), and a
                    // plain click still reaches the row. Off while searching: nothing to reorder.
                    .highPriorityGesture(
                        DragGesture(minimumDistance: 4, coordinateSpace: .named(Self.listSpace))
                            .onChanged { value in
                                guard let id = drag.id ?? rowFrames.thread(at: value.startLocation) else { return }
                                dragChanged(id, translation: value.translation.height)
                            }
                            .onEnded { _ in dragEnded() },
                        isEnabled: query.isEmpty
                    )
                }
                .focusable()
                .focusEffectDisabled()
                .focused($isListFocused)
                .onKeyPress(.upArrow) { handleArrowMove(delta: -1, rows: focusRows, proxy: proxy) }
                .onKeyPress(.downArrow) { handleArrowMove(delta: 1, rows: focusRows, proxy: proxy) }
                .onKeyPress(.leftArrow) { handleHorizontalKey(.left, rows: focusRows, proxy: proxy) }
                .onKeyPress(.rightArrow) { handleHorizontalKey(.right, rows: focusRows, proxy: proxy) }
                .onKeyPress(.return) { handleReturnKey(rows: focusRows) }
                .onChange(of: isListFocused) { _, focused in
                    if focused, focusedItemID == nil || !focusRows.contains(where: { $0.itemID == focusedItemID }) {
                        focusedItemID = focusRows.first(where: { $0.threadID == model.selectedThreadID })?.itemID ?? focusRows.first?.itemID
                    }
                }
                .onChange(of: model.selectedThreadID) { _, selected in
                    if let selected, let row = focusRows.first(where: { $0.threadID == selected }) {
                        focusedItemID = row.itemID
                    }
                }
                .scrollIndicators(.never)
                .onGeometryChange(for: CGRect.self, of: Self.windowFrame) { listFrame.note($0) }
                .onScrollPhaseChange { _, phase in
                    if phase == .idle {
                        scrollSettle?.cancel()
                        isListScrolling = false
                    } else {
                        noteListScroll()
                    }
                }
                .onScrollGeometryChange(for: CGFloat.self, of: { $0.contentOffset.y }) { old, new in
                    if old != new { noteListScroll() }
                }
                // A thread that has just moved to another project is brought into view, so the
                // list shows where it landed instead of only closing up where it was.
                .onChange(of: model.sidebarRevealThreadID) { _, reveal in
                    guard let reveal else { return }
                    model.sidebarRevealThreadID = nil
                    guard let thread = model.thread(reveal) else { return }
                    withAnimation(SidebarMotion.slide(reduceMotion: reduceMotion)) {
                        proxy.scrollTo(SidebarItem.id(for: thread), anchor: .center)
                    }
                }
            }

            VStack(alignment: .leading, spacing: 1) {
                SidebarRow(title: "Add project", action: { isAddingProject.toggle() }) {
                    SidebarIconBadge { SidebarSymbol("plus") }
                }
                .popover(isPresented: $isAddingProject, arrowEdge: .bottom) {
                    PopoverMenu {
                        PopoverItem("Choose a folder…", symbol: "folder") {
                            isAddingProject = false
                            addProject()
                        }
                        PopoverDivider()
                        PopoverItem("Clone from GitHub…", leading: AnyView(Image("mcp-github").resizable().scaledToFit().frame(width: 12, height: 12))) {
                            isAddingProject = false
                            GitHubClonePanel.shared.present(model: model)
                        }
                    }
                }
                SidebarRow(title: "New group", action: {
                    newGroupForThreadID = nil
                    groupNameText = ""
                    isCreatingGroup.toggle()
                }) {
                    SidebarIconBadge { SidebarSymbol("folder.badge.plus") }
                }
                .help("New group" + ShortcutStore.hint(for: .newSidebarGroup))
                .popover(isPresented: $isCreatingGroup, arrowEdge: .bottom) {
                    NameEntryPopover(
                        header: "New group",
                        placeholder: "Group name",
                        actionTitle: "Create",
                        initialText: groupNameText,
                        onSubmit: { name in
                            withAnimation(SidebarMotion.slide(reduceMotion: reduceMotion)) {
                                _ = model.createSidebarGroup(named: name, assigningThread: newGroupForThreadID)
                            }
                            newGroupForThreadID = nil
                            isCreatingGroup = false
                        },
                        onCancel: {
                            newGroupForThreadID = nil
                            isCreatingGroup = false
                        }
                    )
                    .presentedChrome()
                }
                if !inPopover { VoiceSidebarTrigger() }
                SidebarRow(title: "Settings", action: { WindowManager.shared.showSettings() }) {
                    SidebarIconBadge { SidebarSymbol("gear", scale: 1.15) }
                        .overlay(alignment: .topTrailing) {
                            if UpdateChecker.shared.updateAvailable {
                                UpdateAvailableDot()
                            }
                        }
                }
            }
            .padding(.horizontal, Chrome.listInset)
            .padding(.bottom, 12)
        }
        .frame(maxHeight: .infinity, alignment: .top)
        .background { if !inPopover { WindowDragArea() } }
        // Read only in the popover: the list itself has no reason to re-render on selection.
        .onChange(of: inPopover ? model.selectedThreadID : nil) { if inPopover { dismiss?() } }
        .onChange(of: menuRequests.rename) { _, request in
            guard let request else { return }
            menuRequests.rename = nil
            let itemID = SidebarRunningProminence.resolvePopoverItemID(
                threadID: request.thread.id,
                explicitItemID: request.itemID,
                focusedItemID: focusedItemID,
                visibleItemIDs: currentVisibleItemIDs()
            )
            renameText = request.thread.title
            renaming = RenamingThreadPopover(thread: request.thread, itemID: itemID)
        }
        .onChange(of: menuRequests.delete) { _, request in
            guard let request else { return }
            menuRequests.delete = nil
            if model.settings.confirmBeforeDeleting {
                let itemID = SidebarRunningProminence.resolvePopoverItemID(
                    threadID: request.thread.id,
                    explicitItemID: request.itemID,
                    focusedItemID: focusedItemID,
                    visibleItemIDs: currentVisibleItemIDs()
                )
                pendingDeletion = PendingThreadPopover(threadID: request.thread.id, itemID: itemID)
            } else {
                withAnimation(SidebarMotion.slide(reduceMotion: reduceMotion)) {
                    model.delete(request.thread.id)
                }
            }
        }
        .onChange(of: menuRequests.newGroupForThreadID) { _, threadID in
            guard let threadID else { return }
            menuRequests.newGroupForThreadID = nil
            newGroupForThreadID = threadID
            groupNameText = ""
            isCreatingGroup = true
        }
        .onChange(of: menuRequests.renameGroup) { _, group in
            guard let group else { return }
            menuRequests.renameGroup = nil
            groupNameText = group.name
            renamingGroup = group
        }
        // The shortcut's question lands on the thread's resolved visible row.
        .onChange(of: model.archiveRequest) { _, request in
            guard let request, model.thread(request.threadID) != nil else { return }
            model.archiveRequest = nil
            let itemID = SidebarRunningProminence.resolvePopoverItemID(
                threadID: request.threadID,
                explicitItemID: nil,
                focusedItemID: focusedItemID,
                visibleItemIDs: currentVisibleItemIDs()
            )
            pendingArchive = PendingThreadPopover(threadID: request.threadID, itemID: itemID)
        }
        .onAppear {
            if inPopover {
                isListFocused = true
                if let selected = model.selectedThreadID, let thread = model.thread(selected) {
                    focusedItemID = SidebarItem.id(for: thread)
                }
            }
            consumeCreateGroupRequestIfVisible()
        }
        .onChange(of: model.createSidebarGroupRequest) { _, requested in
            guard requested else { return }
            consumeCreateGroupRequestIfVisible()
        }
    }

    private var handlesGroupCreationRequest: Bool {
        guard !SettingsNavigation.shared.isPresented else { return false }
        let floating = model.settings.sidebarFloats && (model.settings.sidebarOnlyFloats || !model.sidebar.isVisible)
        return inPopover == floating
    }

    private func consumeCreateGroupRequestIfVisible() {
        guard model.createSidebarGroupRequest, handlesGroupCreationRequest else { return }
        model.createSidebarGroupRequest = false
        newGroupForThreadID = nil
        groupNameText = ""
        isCreatingGroup = true
    }

    /// The delete question, asked in a popover on the row itself rather than a sheet over
    /// the window. Clicking away or pressing Escape keeps the thread.
    ///
    /// The binding is built on the thread's id alone, and the confirmed delete does not run
    /// while the popover is up: the item closes the popover and the delete waits for its
    /// content to have gone (see `confirmDeletion`). Before, the delete ran a turn after
    /// the close, which could be while the popover was still going: it removed the row the
    /// popover hangs on, and in the Threads popover the whole list with it (the delete
    /// selects a neighbour, which dismisses the list); the popover's dismissal then read
    /// this binding on a view already torn down and crashed in the getter.
    private func currentVisibleItemIDs() -> [String] {
        let placements = threadPlacements
        let helpers = helpersByParent(placements: placements)
        if query.isEmpty {
            return listItems(placements: placements, helpers: helpers).map(\.id)
        }
        return searchResults(helpers: helpers).flatMap(\.threads).map(\.sidebarItemID)
    }

    private func deletePopover<Row: View>(for thread: ChatThread, itemID: String, on row: Row) -> some View {
        let target = PendingThreadPopover(threadID: thread.id, itemID: itemID)
        return row.popover(
            isPresented: Binding(
                get: { pendingDeletion == target },
                set: { if !$0, pendingDeletion == target { pendingDeletion = nil } }
            ),
            arrowEdge: .trailing
        ) {
            DeleteThreadPopover(thread: model.thread(target.threadID) ?? thread) { removeWorktree in
                confirmDeletion(of: target.threadID, removeWorktree: removeWorktree)
            }
            .onAppear { isDeletePopoverShown = true }
            .onDisappear {
                isDeletePopoverShown = false
                carryOutConfirmedDeletion()
            }
        }
    }

    /// The rename field, asked in a popover on the row itself like the delete question.
    /// Clicking away keeps the thread's title.
    private func renamePopover<Row: View>(for thread: ChatThread, itemID: String, on row: Row) -> some View {
        let threadID = thread.id
        return row.popover(
            isPresented: Binding(
                get: { renaming?.thread.id == threadID && renaming?.itemID == itemID },
                set: { if !$0, renaming?.itemID == itemID { renaming = nil } }
            ),
            arrowEdge: .bottom
        ) {
            RenameThreadPopover(title: renameText, onRename: { model.rename(threadID, to: $0); renaming = nil }, onCancel: { renaming = nil })
                .presentedChrome()
        }
    }

    /// The popover's answer. Its item has closed the popover (through the binding above)
    /// and calls here a turn later, so the popover may be on its way out or already gone:
    /// the delete runs now if it is gone, and when it goes otherwise. Clicking away
    /// instead confirms nothing.
    private func confirmDeletion(of id: UUID, removeWorktree: Bool) {
        confirmedDeletion = ConfirmedDeletion(threadID: id, removeWorktree: removeWorktree)
        pendingDeletion = nil
        pendingArchive = nil
        if !isDeletePopoverShown { carryOutConfirmedDeletion() }
    }

    /// The shortcut's question on a row: archive, which Return answers, or delete. The
    /// delete goes the delete popover's way (see `confirmDeletion`), so the row the
    /// question hangs on is gone only once the popover is.
    private func archivePopover<Row: View>(for thread: ChatThread, itemID: String, on row: Row) -> some View {
        let target = PendingThreadPopover(threadID: thread.id, itemID: itemID)
        return row.popover(
            isPresented: Binding(
                get: { pendingArchive == target },
                set: { if !$0, pendingArchive == target { pendingArchive = nil } }
            ),
            arrowEdge: .trailing
        ) {
            ArchiveThreadPopover(
                thread: model.thread(target.threadID) ?? thread,
                onArchive: {
                    pendingArchive = nil
                    withAnimation(SidebarMotion.slide(reduceMotion: reduceMotion)) { model.archive(target.threadID) }
                },
                onDelete: { confirmDeletion(of: target.threadID, removeWorktree: false) },
                onDismiss: { pendingArchive = nil }
            )
            .onAppear { isDeletePopoverShown = true }
            .onDisappear {
                isDeletePopoverShown = false
                carryOutConfirmedDeletion()
            }
        }
    }



    /// Runs the delete the popover confirmed, once the popover has closed and a turn
    /// later: the model changes outside the view update that removed the presentation,
    /// and the rows it takes away are no longer anchoring anything. A popover closed by a
    /// click away has nothing confirmed and does nothing here.
    private func carryOutConfirmedDeletion() {
        guard let confirmed = confirmedDeletion else { return }
        confirmedDeletion = nil
        let model = model
        let slide = SidebarMotion.slide(reduceMotion: reduceMotion)
        Task { @MainActor in
            withAnimation(slide) {
                model.delete(confirmed.threadID, removeWorktree: confirmed.removeWorktree)
            }
        }
    }

    private struct ConfirmedDeletion {
        let threadID: UUID
        let removeWorktree: Bool
    }

    private struct PendingThreadPopover: Equatable {
        let threadID: UUID
        let itemID: String
    }

    private struct RenamingThreadPopover: Equatable {
        let thread: ChatThread
        let itemID: String
    }

    /// How a row enters and leaves the list. A settled thread's row, headers and
    /// gaps ride the list's own motion: under Reduce Motion every row uses opacity-only.
    private func rowTransition(_ item: SidebarItem) -> AnyTransition {
        let settledOrStructural: Bool = switch item.kind {
        case .thread(let thread, _, _, _, _, _, _):
            thread.isSettled
        case .settledHeader(_, _), .userGroup(_, _, _), .runningHeader(_, _, _), .gap(_):
            true
        default:
            false
        }
        return SidebarMotion.transition(settledOrStructural: settledOrStructural, reduceMotion: reduceMotion)
    }

    @ViewBuilder
    private func itemView(_ item: SidebarItem) -> some View {
        switch item.kind {
        case .gap(let height):
            Color.clear.frame(height: height)
        case .runningHeader(let count, let isCollapsed, let isFirst):
            RunningHeader(count: count, isCollapsed: isCollapsed, isFirst: isFirst)
        case .runningThread(let thread, let projectName, let projectIcon, let isNested, let runningChildCount):
            archivePopover(for: thread, itemID: item.id, on: renamePopover(for: thread, itemID: item.id, on: deletePopover(for: thread, itemID: item.id, on: RunningThreadRow(
                snapshot: thread,
                projectName: projectName,
                projectIcon: projectIcon,
                isNested: isNested,
                runningChildCount: runningChildCount,
                isAutoPinned: item.isAutoPinned,
                menuRequests: menuRequests,
                onRename: {
                    let live = model.thread(thread.id) ?? thread
                    renameText = live.title
                    renaming = RenamingThreadPopover(thread: live, itemID: item.id)
                },
                onDelete: {
                    if model.settings.confirmBeforeDeleting {
                        pendingDeletion = PendingThreadPopover(threadID: thread.id, itemID: item.id)
                    } else {
                        withAnimation(SidebarMotion.slide(reduceMotion: reduceMotion)) {
                            model.delete(thread.id)
                        }
                    }
                }
            ))))
        case .project(let project, let count):
            ProjectRow(snapshot: project, count: count)
        case .header(let title, let isFirst):
            ActivityHeader(title: title, isFirst: isFirst)
        case .settledHeader(let count, let isFirst):
            SettledHeader(count: count, isFirst: isFirst)
        case .userGroup(let group, let count, let isFirst):
            UserGroupHeader(
                snapshot: group,
                count: count,
                isFirst: isFirst,
                isDropTargeted: dropTargetGroupID == group.id,
                menuRequests: menuRequests
            )
            .popover(
                isPresented: Binding(
                    get: { renamingGroup?.id == group.id },
                    set: { if !$0 { renamingGroup = nil } }
                ),
                arrowEdge: .bottom
            ) {
                NameEntryPopover(
                    header: "Rename group",
                    placeholder: "Group name",
                    actionTitle: "Rename",
                    initialText: groupNameText,
                    onSubmit: { name in
                        withAnimation(SidebarMotion.slide(reduceMotion: reduceMotion)) {
                            model.renameSidebarGroup(group.id, to: name)
                        }
                        renamingGroup = nil
                    },
                    onCancel: { renamingGroup = nil }
                )
                .presentedChrome()
            }
            .onGeometryChange(for: CGRect.self, of: { $0.frame(in: .named(Self.listSpace)) }) { frame in
                rowHeights.note(item.id, frame.height)
                groupFrames.noteHeader(group.id, frame: frame)
            }
            .onDisappear { groupFrames.forgetHeader(group.id) }
        case .headGroup(let parent, let provider, let count, let endsConnector):
            let groupID = trackedUserGroupID(forID: parent)
            HeadGroupHeader(parentID: parent, provider: provider, count: count, endsConnector: endsConnector)
                .onGeometryChange(for: CGRect.self, of: { $0.frame(in: .named(Self.listSpace)) }) { frame in
                    rowHeights.note(item.id, frame.height)
                    groupFrames.noteMember(groupID: groupID, itemID: item.id, frame: frame)
                }
                .onDisappear { groupFrames.forgetMember(itemID: item.id) }
                .modifier(RidesWithDraggedParent(parentID: parent, drag: drag))
        case .thread(let thread, let projectName, let projectIcon, let peers, let movesInActivity, let hasHelpers, let hasForks):
            let groupID = thread.isSettled ? nil : trackedUserGroupID(for: thread)
            reorderableRow(thread, projectName: projectName, projectIcon: projectIcon, peers: peers, movesInActivity: movesInActivity, hasHelpers: hasHelpers, hasForks: hasForks, isAutoPinned: item.isAutoPinned)
                .onGeometryChange(for: CGRect.self, of: { $0.frame(in: .named(Self.listSpace)) }) { frame in
                    rowHeights.note(item.id, frame.height)
                    // A settled row keeps its place among the settled; there is nothing to reorder.
                    if !thread.isSettled { rowFrames.note(thread.id, frame) }
                    groupFrames.noteMember(groupID: groupID, itemID: item.id, frame: frame)
                }
                // A row that has left the list (scrolled out, settled, deleted) is not there to grab.
                .onDisappear {
                    rowFrames.forget(thread.id)
                    groupFrames.forgetMember(itemID: item.id)
                }
        case .helper(let thread, let isLast):
            let groupID = thread.parentThreadID.flatMap { trackedUserGroupID(forID: $0) }
            archivePopover(for: thread, itemID: item.id, on: renamePopover(for: thread, itemID: item.id, on: deletePopover(for: thread, itemID: item.id, on: SidebarHelperRow(
                snapshot: thread,
                isLast: isLast,
                menuRequests: menuRequests,
                onFold: { fold(thread.parentThreadID) },
                onRename: {
                    // The live record: the item's snapshot does not follow a title change.
                    let live = model.thread(thread.id) ?? thread
                    renameText = live.title
                    renaming = RenamingThreadPopover(thread: live, itemID: item.id)
                },
                onDelete: {
                    if model.settings.confirmBeforeDeleting {
                        pendingDeletion = PendingThreadPopover(threadID: thread.id, itemID: item.id)
                    } else {
                        withAnimation(SidebarMotion.slide(reduceMotion: reduceMotion)) {
                            model.delete(thread.id)
                        }
                    }
                }
            ).equatable())))
            .onGeometryChange(for: CGRect.self, of: { $0.frame(in: .named(Self.listSpace)) }) { frame in
                rowHeights.note(item.id, frame.height)
                groupFrames.noteMember(groupID: groupID, itemID: item.id, frame: frame)
            }
            .onDisappear { groupFrames.forgetMember(itemID: item.id) }
            .modifier(RidesWithDraggedParent(parentID: thread.parentThreadID, drag: drag))
        case .headCards(let parent, let heads, let endsConnector):
            let groupID = trackedUserGroupID(forID: parent.id)
            HeadCardsRow(parentSnapshot: parent, headSnapshots: heads, endsConnector: endsConnector, menuRequests: menuRequests, onFold: { fold(parent.id) })
                .onGeometryChange(for: CGRect.self, of: { $0.frame(in: .named(Self.listSpace)) }) { frame in
                    rowHeights.note(item.id, frame.height)
                    groupFrames.noteMember(groupID: groupID, itemID: item.id, frame: frame)
                }
                .onDisappear { groupFrames.forgetMember(itemID: item.id) }
                .modifier(RidesWithDraggedParent(parentID: parent.id, drag: drag))
        case .helperStub(let parent, let helpers, let endsConnector):
            let groupID = trackedUserGroupID(forID: parent.id)
            HelperStubRow(parentSnapshot: parent, helperSnapshots: helpers, endsConnector: endsConnector) { fold(parent.id) }
                .onGeometryChange(for: CGRect.self, of: { $0.frame(in: .named(Self.listSpace)) }) { frame in
                    rowHeights.note(item.id, frame.height)
                    groupFrames.noteMember(groupID: groupID, itemID: item.id, frame: frame)
                }
                .onDisappear { groupFrames.forgetMember(itemID: item.id) }
                .modifier(RidesWithDraggedParent(parentID: parent.id, drag: drag))
        case .fork(let thread, let rootParentID, let depth, let isLast, let hasSubforks):
            let groupID = trackedUserGroupID(for: thread)
            archivePopover(for: thread, itemID: item.id, on: renamePopover(for: thread, itemID: item.id, on: deletePopover(for: thread, itemID: item.id, on: SidebarForkRow(
                snapshot: thread,
                depth: depth,
                isLast: isLast,
                hasSubforks: hasSubforks,
                rootParentID: rootParentID,
                menuRequests: menuRequests,
                onFoldSource: { foldForks(thread.forkedFromThreadID) },
                onToggleSubforks: hasSubforks ? { foldForks(thread.id) } : nil,
                onRename: {
                    let live = model.thread(thread.id) ?? thread
                    renameText = live.title
                    renaming = RenamingThreadPopover(thread: live, itemID: item.id)
                },
                onDelete: {
                    if model.settings.confirmBeforeDeleting {
                        pendingDeletion = PendingThreadPopover(threadID: thread.id, itemID: item.id)
                    } else {
                        withAnimation(SidebarMotion.slide(reduceMotion: reduceMotion)) {
                            model.delete(thread.id)
                        }
                    }
                }
            ).equatable())))
            .onGeometryChange(for: CGRect.self, of: { $0.frame(in: .named(Self.listSpace)) }) { frame in
                rowHeights.note(item.id, frame.height)
                groupFrames.noteMember(groupID: groupID, itemID: item.id, frame: frame)
            }
            .onDisappear { groupFrames.forgetMember(itemID: item.id) }
            .modifier(RidesWithDraggedParent(parentID: rootParentID, drag: drag))
        case .forkStub(let source, let forks, let rootParentID, let depth, let isLast):
            let groupID = trackedUserGroupID(forID: rootParentID)
            HelperStubRow(
                parentSnapshot: source,
                helperSnapshots: forks,
                depth: depth,
                endsConnector: isLast,
                nounOverride: "fork",
                hideWithID: rootParentID
            ) {
                foldForks(source.id)
            }
            .onGeometryChange(for: CGRect.self, of: { $0.frame(in: .named(Self.listSpace)) }) { frame in
                rowHeights.note(item.id, frame.height)
                groupFrames.noteMember(groupID: groupID, itemID: item.id, frame: frame)
            }
            .onDisappear { groupFrames.forgetMember(itemID: item.id) }
            .modifier(RidesWithDraggedParent(parentID: rootParentID, drag: drag))
        }
    }

    /// Where every thread sits in the list (see `ThreadPlacement`): the key the grouping and
    /// the list below are kept under. Kept while a cheap fingerprint of the threads stands,
    /// so an unrelated re-render (selection, hover) does not rebuild placements for
    /// hundreds of threads.
    @State private var placementCache = PlacementCache()
    private var threadPlacements: [ThreadPlacement] {
        placementCache.placements(for: model.threads)
    }

    /// A scroll movement (re)arms the list's scroll freeze: rows take no hover or clicks
    /// for 150 ms after the last movement, covering wheel ticks, which report no phase.
    private func noteListScroll() {
        // The list's whole body -- placements, grouping, the row diff -- is what a write to
        // this flag re-evaluates, and scroll geometry reports every wheel tick: set it once
        // per scroll, not once per frame of one. The settle task still re-arms on every
        // movement, so the freeze lifts 150 ms after the last one, as before.
        if !isListScrolling { isListScrolling = true }
        scrollSettle?.cancel()
        scrollSettle = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(150))
            guard !Task.isCancelled, isListScrolling else { return }
            isListScrolling = false
        }
    }

    /// Every helper by the thread it hangs under, worked out once for the whole list. Asking
    /// the model per row walked the library once per row, so a long list did that work for
    /// every row in it; the rows are handed their own helpers instead. Kept while the
    /// placements stand: a render that moved no thread reuses the last grouping.
    private func helpersByParent(placements: [ThreadPlacement]) -> [UUID: [ChatThread]] {
        itemCache.helpers(for: placements) {
            var grouped: [UUID: [ChatThread]] = [:]
            // Heads count while they are still in the lead's panel too (see
            // `AppModel.helpers(of:)`).
            for thread in model.threads where !thread.isArchived && (!thread.isInPanel || thread.isHydraHead) {
                guard let parentID = thread.parentThreadID else { continue }
                grouped[parentID, default: []].append(thread)
            }
            // Newest first, like the threads around them (see `AppModel.helpers(of:)`).
            return grouped.mapValues { $0.sorted { $0.createdAt > $1.createdAt } }
        }
    }

    private func isThreadRunning(_ id: UUID) -> Bool {
        guard let runtime = model.existingRuntime(for: id) else { return false }
        return runtime.isRunning || runtime.isHydraMerging || runtime.hasWorkingHelpers || !runtime.backgroundTasks.isEmpty
    }

    /// The list in the current layout, built only when something that places a row has
    /// changed: where the threads sit (`ThreadPlacement`), the projects, which threads need
    /// attention (they head the activity layout), active running threads/heads, the layout
    /// flag, the settled fold or a provider group's fold. A title or a head's progress note
    /// reaches its row through the model's per-thread cell (see `SidebarThreadRow.thread`)
    /// without the list being built again.
    private func currentAutoPinnedIDs() -> Set<UUID> {
        let mode = model.settings.sidebarAutoPinMode
        guard mode != .off else { return [] }
        let now = mode == .runningOrRecent ? MinuteClock.shared.now : .distantPast
        return SidebarAutoPin.autoPinnedIDs(
            threads: model.threads,
            isRuntimeRunning: isThreadRunning,
            mode: mode,
            windowMinutes: model.settings.sidebarAutoPinWindowMinutes,
            now: now
        )
    }

    private func listItems(
        placements: [ThreadPlacement],
        helpers: [UUID: [ChatThread]],
        runningEntries: [SidebarRunningProminence.Entry]? = nil,
        runningSet: Set<UUID>? = nil,
        autoPinnedIDs: Set<UUID>? = nil
    ) -> [SidebarItem] {
        let activity = model.settings.sidebarActivityView
        let autoHidesIdleHeads = model.settings.hydraAutoHidesIdleHeads
        let parentsShowingHeads = autoHidesIdleHeads
            ? Set(helpers.compactMap { parent, heads in hasRunningHead(heads) ? parent : nil })
            : []
        let resolvedRunningEntries = runningEntries ?? SidebarRunningProminence.entries(threads: model.threads, isRuntimeRunning: isThreadRunning)
        let resolvedRunningSet = runningSet ?? SidebarRunningProminence.runningSet(from: resolvedRunningEntries)
        let runningCollapsed = model.settings.runningSectionCollapsed
        let resolvedAutoPinnedIDs = autoPinnedIDs ?? currentAutoPinnedIDs()
        let key = SidebarItemCache.Key(
            placements: placements,
            projects: model.projects,
            sidebarGroups: model.sidebarGroups,
            attention: activity ? Set(model.threads.filter { needsAttention($0) }.map(\.id)) : [],
            running: resolvedRunningSet,
            runningCollapsed: runningCollapsed,
            activityView: activity,
            activityThreadStyle: model.settings.activityThreadStyle,
            settledCollapsed: model.settings.settledCollapsed,
            collapsedHeadGroups: model.settings.collapsedSidebarGroups,
            autoHidesIdleHeads: autoHidesIdleHeads,
            parentsShowingHeads: parentsShowingHeads,
            autoPinMode: model.settings.sidebarAutoPinMode,
            autoPinWindowMinutes: model.settings.sidebarAutoPinWindowMinutes,
            autoPinned: resolvedAutoPinnedIDs
        )
        return itemCache.items(for: key) {
            activity
                ? activityItems(helpers: helpers, runningEntries: resolvedRunningEntries, autoPinnedIDs: resolvedAutoPinnedIDs)
                : projectItems(helpers: helpers, runningEntries: resolvedRunningEntries, autoPinnedIDs: resolvedAutoPinnedIDs)
        }
    }

    private func runningSectionItems(entries: [SidebarRunningProminence.Entry], autoPinnedIDs: Set<UUID> = []) -> [SidebarItem] {
        guard !entries.isEmpty else { return [] }
        let collapsed = model.settings.runningSectionCollapsed
        var items: [SidebarItem] = [
            SidebarItem(
                id: SidebarRunningProminence.headerItemID,
                kind: .runningHeader(count: entries.count, isCollapsed: collapsed, isFirst: true)
            )
        ]
        guard !collapsed else { return items }
        let compact = model.settings.activityThreadStyle == .icon
        for entry in entries {
            let project = model.project(entry.thread.projectID)
            let isAutoPinned = SidebarAutoPin.isRowAutoPinned(entry.thread, autoPinnedIDs: autoPinnedIDs)
            items.append(SidebarItem(
                id: SidebarRunningProminence.itemID(for: entry.thread.id),
                kind: .runningThread(
                    entry.thread,
                    projectName: compact ? nil : project?.name,
                    projectIcon: project?.icon,
                    isNested: entry.isNestedUnderParent,
                    runningChildCount: entry.runningChildCount
                ),
                isAutoPinned: isAutoPinned
            ))
        }
        return items
    }

    /// Whether any of these heads is still running. Read through the model rather than the
    /// snapshot, so a head that has just finished is not counted by a stale copy.
    private func hasRunningHead(_ heads: [ChatThread]) -> Bool {
        heads.contains { (model.thread($0.id) ?? $0).hydra?.status == .running }
    }

    /// The helpers under a thread: one small row each, or a single line naming them while
    /// they are folded away. In thread mode, Hydra heads are full rows under a header per
    /// provider (see `SidebarHeadGrouping`); folding a provider keeps its header and hides
    /// its heads. Otherwise heads stay packed into one card.
    private func helperItems(
        under thread: ChatThread,
        helpers: [ChatThread],
        forksBySource: [UUID: [ChatThread]] = [:],
        hasFollowingForks: Bool = false
    ) -> [SidebarItem] {
        // A settled thread is one small line; what it spawned comes back when it reopens.
        guard !thread.isSettled, !helpers.isEmpty else { return [] }
        if thread.foldsHelpers {
            return [SidebarItem(id: "helpers-\(thread.id)", kind: .helperStub(parent: thread, helpers: helpers, endsConnector: !hasFollowingForks))]
        }
        let plain = helpers.filter { !$0.isHydraHead }
        let heads = Self.orderedHeads(helpers.filter(\.isHydraHead))

        // Thread mode: one header per provider, then that provider's heads when the group
        // is open. The connector ends on the last row still shown, so a fold moves the
        // tick off a head that has gone. Heads are not drag peers (see `peers(of:)`).
        if model.isThreadMode(for: thread.id), !heads.isEmpty {
            let parentID = thread.id
            let collapsedGroups = model.settings.collapsedSidebarGroups
            let rows = SidebarHeadGrouping.threadModeRows(plain: plain, heads: heads, endsOnLastRow: !hasFollowingForks) { provider in
                collapsedGroups.contains(AppSettings.sidebarGroupKey(parent: parentID, provider: provider))
            }
            let byID = Dictionary(uniqueKeysWithValues: helpers.map { ($0.id, $0) })
            return rows.flatMap { row -> [SidebarItem] in
                switch row {
                case .plain(let id, let isLast):
                    guard let helper = byID[id] else { return [] }
                    return [SidebarItem(id: id.uuidString, kind: .helper(helper, isLast: isLast))]
                case .group(let provider, let count, let endsConnector):
                    return [SidebarItem(
                        id: SidebarHeadGrouping.itemID(parent: parentID, provider: provider),
                        kind: .headGroup(parent: parentID, provider: provider, count: count, endsConnector: endsConnector)
                    )]
                case .head(let id, let isLast):
                    guard let head = byID[id] else { return [] }
                    var built = [SidebarItem(id: id.uuidString, kind: .helper(head, isLast: isLast))]
                    built.append(contentsOf: forkItems(
                        under: head,
                        forksBySource: forksBySource,
                        rootParentID: parentID,
                        depth: 1,
                        endsParentConnector: true,
                        visited: [parentID, head.id]
                    ))
                    return built
                }
            }
        }

        let showsHeads = !heads.isEmpty && !(model.settings.hydraAutoHidesIdleHeads && !hasRunningHead(heads))
        var items = plain.map { helper in
            SidebarItem(
                id: helper.id.uuidString,
                kind: .helper(helper, isLast: helper.id == plain.last?.id && !showsHeads && !hasFollowingForks)
            )
        }
        if showsHeads {
            items.append(SidebarItem(id: "heads-\(thread.id)", kind: .headCards(parent: thread, heads: heads, endsConnector: !hasFollowingForks)))
        }
        return items
    }

    private func forkItems(
        under source: ChatThread,
        forksBySource: [UUID: [ChatThread]],
        rootParentID: UUID,
        depth: Int = 0,
        endsParentConnector: Bool = true,
        visited: Set<UUID> = []
    ) -> [SidebarItem] {
        guard !source.isSettled else { return [] }
        let direct = (forksBySource[source.id] ?? []).filter { !visited.contains($0.id) }
        guard !direct.isEmpty else { return [] }
        if source.foldsForks {
            return [SidebarItem(
                id: "forks-\(source.id)",
                kind: .forkStub(source: source, forks: direct, rootParentID: rootParentID, depth: depth, isLast: endsParentConnector)
            )]
        }
        var items: [SidebarItem] = []
        for (index, fork) in direct.enumerated() {
            let nextVisited = visited.union([fork.id])
            let subforks = (forksBySource[fork.id] ?? []).filter { !nextVisited.contains($0.id) }
            let isLast = index == direct.count - 1 && endsParentConnector
            items.append(SidebarItem(
                id: SidebarItem.id(for: fork),
                kind: .fork(fork, rootParentID: rootParentID, depth: depth, isLast: isLast, hasSubforks: !subforks.isEmpty)
            ))
            items.append(contentsOf: forkItems(
                under: fork,
                forksBySource: forksBySource,
                rootParentID: rootParentID,
                depth: depth + 1,
                endsParentConnector: true,
                visited: nextVisited
            ))
        }
        return items
    }

    /// Hydra heads in card order: running heads first, newest `createdAt` first among
    /// them, then finished heads, newest first.
    nonisolated fileprivate static func orderedHeads(_ heads: [ChatThread]) -> [ChatThread] {
        heads.sorted { lhs, rhs in
            let lhsRunning = lhs.hydra?.status == .running
            let rhsRunning = rhs.hydra?.status == .running
            if lhsRunning != rhsRunning { return lhsRunning }
            return lhs.createdAt > rhs.createdAt
        }
    }

    private func fold(_ parentID: UUID?) {
        guard let parentID else { return }
        withAnimation(SidebarMotion.slide(reduceMotion: reduceMotion)) { model.toggleHelpersFold(parentID) }
    }

    private func foldForks(_ sourceID: UUID?) {
        guard let sourceID else { return }
        withAnimation(SidebarMotion.slide(reduceMotion: reduceMotion)) { model.toggleForksFold(sourceID) }
    }

    private func foldChildren(of threadID: UUID, hasHelpers: Bool, hasForks: Bool) {
        withAnimation(SidebarMotion.slide(reduceMotion: reduceMotion)) {
            if hasHelpers && hasForks {
                let live = model.thread(threadID)
                let shouldFold = !(live?.foldsHelpers ?? false) || !(live?.foldsForks ?? false)
                model.updateThread(threadID) {
                    $0.foldsHelpers = shouldFold
                    $0.foldsForks = shouldFold
                }
            } else if hasHelpers {
                model.toggleHelpersFold(threadID)
            } else if hasForks {
                model.toggleForksFold(threadID)
            }
        }
    }

    private nonisolated static func windowFrame(_ proxy: GeometryProxy) -> CGRect {
        proxy.frame(in: .named(GenieAnimator.coordinateSpace))
    }

    // MARK: Adding projects

    /// New projects join from here: a folder picker, one project per folder, then a
    /// thread in the last one added. Adding persists through the model.
    private func addProject() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = true
        panel.prompt = "Add project"
        panel.message = "Choose a folder for your agents to work in."
        guard panel.runModal() == .OK else { return }
        var added: Project?
        for url in panel.urls { added = model.addProject(at: url) }
        if let added { model.newThread(in: added) }
    }

    // MARK: Project layout

    private func projectItems(
        helpers: [UUID: [ChatThread]],
        runningEntries: [SidebarRunningProminence.Entry] = [],
        autoPinnedIDs: Set<UUID> = []
    ) -> [SidebarItem] {
        var items: [SidebarItem] = runningSectionItems(entries: runningEntries, autoPinnedIDs: autoPinnedIDs)
        if !items.isEmpty && (!model.orderedSidebarGroups.isEmpty || !model.projects.isEmpty) {
            items.append(SidebarItem(id: "gap-after-running", kind: .gap(Chrome.groupGap)))
        }
        let validGroupIDs = Set(model.sidebarGroups.map(\.id))
        let allStandalone = model.threads.filter(\.isStandaloneListCandidate)
        let allGroupByID = Dictionary(uniqueKeysWithValues: allStandalone.map { ($0.id, SidebarForkLayout.effectiveGroupID(of: $0, validGroupIDs: validGroupIDs)) })
        let allVisibleSources = Set(allStandalone.filter { !$0.isSettled }.map(\.id))
            .union(model.visibleThreadModeHeadIDs(in: allStandalone))
        let allForksBySource = SidebarForkLayout.forksBySource(in: allStandalone, visibleSources: allVisibleSources, groupByID: allGroupByID, extraUnnestedIDs: autoPinnedIDs)
        let hadRunning = !items.isEmpty
        let userGroupItems = userGroupSectionItems(helpers: helpers, forksBySource: allForksBySource, validGroupIDs: validGroupIDs, autoPinnedIDs: autoPinnedIDs, startsAfterItems: hadRunning)
        items.append(contentsOf: userGroupItems)
        if !userGroupItems.isEmpty && !model.projects.isEmpty {
            items.append(SidebarItem(id: "gap-after-user-groups", kind: .gap(Chrome.groupGap)))
        }
        for (index, project) in model.projects.enumerated() {
            if index > 0 {
                items.append(SidebarItem(id: "gap-\(project.id)", kind: .gap(Chrome.groupGap)))
            }
            let shown = allStandalone.filter { $0.projectID == project.id && ($0.isSettled || $0.groupID.map { !validGroupIDs.contains($0) } ?? true) }
            let visibleSources = Set(shown.filter { !$0.isSettled }.map(\.id))
                .union(model.visibleThreadModeHeadIDs(in: shown))
            let groupByID = Dictionary(uniqueKeysWithValues: shown.map { ($0.id, UUID?.none) })
            let forksBySource = SidebarForkLayout.forksBySource(in: shown, visibleSources: visibleSources, groupByID: groupByID, extraUnnestedIDs: autoPinnedIDs)
            let projectThreads = model.threads(in: project, excludingGrouped: true, extraAutoPinnedIDs: autoPinnedIDs)
            // The count a folded project shows: its threads and everything under them.
            let count = projectThreads.reduce(0) { total, thread in
                total + 1 + (helpers[thread.id]?.count ?? 0)
            } + forksBySource.values.reduce(0) { $0 + $1.count }
            items.append(SidebarItem(id: "project-\(project.id)", kind: .project(project, count: count)))
            guard project.isExpanded else { continue }
            // The settled threads close the project's list (see `threads(in:)`), a small
            // step below the ones still open, under a header that folds them away.
            // Manual pins lead each project's open list, followed by transient auto-pins; settled ones never do.
            let collapsed = model.settings.settledCollapsed
            var hasOpen = false
            var reachedSettled = false
            let openThreads = SidebarAutoPin.orderedOpenThreads(projectThreads.filter { !$0.isSettled }, autoPinnedIDs: autoPinnedIDs)
            let orderedThreads = openThreads + projectThreads.filter(\.isSettled)
            for thread in orderedThreads {
                if thread.isSettled, !reachedSettled {
                    reachedSettled = true
                    if hasOpen {
                        items.append(SidebarItem(id: "settled-gap-\(project.id)", kind: .gap(ThreadRowMetrics.settledGap)))
                    }
                    let settledCount = orderedThreads.count(where: \.isSettled)
                    if settledCount > 0 {
                        items.append(SidebarItem(id: "settled-header-\(project.id)", kind: .settledHeader(count: settledCount, isFirst: false)))
                    }
                    if collapsed { break }
                }
                hasOpen = hasOpen || !thread.isSettled
                let own = helpers[thread.id] ?? []
                let ownForks = forksBySource[thread.id] ?? []
                let hasHelpers = !thread.isSettled && !own.isEmpty
                let hasForks = !thread.isSettled && !ownForks.isEmpty
                let isAutoPinned = SidebarAutoPin.isRowAutoPinned(thread, autoPinnedIDs: autoPinnedIDs)
                let rowPeers: [UUID]? = thread.isSettled ? nil : SidebarAutoPin.reorderPeers(for: thread, in: openThreads, autoPinnedIDs: autoPinnedIDs)
                items.append(SidebarItem(
                    id: SidebarItem.id(for: thread),
                    kind: .thread(thread, projectName: nil, projectIcon: nil, peers: rowPeers, movesInActivity: false, hasHelpers: hasHelpers, hasForks: hasForks),
                    isAutoPinned: isAutoPinned
                ))
                items.append(contentsOf: helperItems(under: thread, helpers: own, forksBySource: forksBySource, hasFollowingForks: hasForks))
                items.append(contentsOf: forkItems(under: thread, forksBySource: forksBySource, rootParentID: thread.id, visited: [thread.id]))
            }
        }
        return items
    }

    private func userGroupSectionItems(
        helpers: [UUID: [ChatThread]],
        forksBySource: [UUID: [ChatThread]],
        validGroupIDs: Set<UUID>,
        excludedIDs: Set<UUID> = [],
        autoPinnedIDs: Set<UUID> = [],
        startsAfterItems: Bool = false
    ) -> [SidebarItem] {
        var items: [SidebarItem] = []
        let compact = model.settings.activityThreadStyle == .icon
        for group in model.orderedSidebarGroups {
            let members = SidebarAutoPin.orderedOpenThreads(
                model.threads(inSidebarGroup: group.id, extraAutoPinnedIDs: autoPinnedIDs).filter { !excludedIDs.contains($0.id) },
                autoPinnedIDs: autoPinnedIDs
            )
            let totalCount = members.count + members.reduce(0) { $0 + (helpers[$1.id]?.count ?? 0) + (forksBySource[$1.id]?.count ?? 0) }
            items.append(SidebarItem(
                id: "user-group-\(group.id)",
                kind: .userGroup(group, count: totalCount, isFirst: !startsAfterItems && items.isEmpty)
            ))
            guard !group.collapsed else { continue }
            for member in members {
                let own = helpers[member.id] ?? []
                let ownForks = forksBySource[member.id] ?? []
                let hasHelpers = !own.isEmpty
                let hasForks = !ownForks.isEmpty
                let project = model.project(member.projectID)
                let isAutoPinned = SidebarAutoPin.isRowAutoPinned(member, autoPinnedIDs: autoPinnedIDs)
                let peers = SidebarAutoPin.reorderPeers(for: member, in: members, autoPinnedIDs: autoPinnedIDs)
                items.append(SidebarItem(
                    id: SidebarItem.id(for: member),
                    kind: .thread(
                        member,
                        projectName: compact ? nil : project?.name,
                        projectIcon: project?.icon,
                        peers: peers,
                        movesInActivity: false,
                        hasHelpers: hasHelpers,
                        hasForks: hasForks
                    ),
                    isAutoPinned: isAutoPinned
                ))
                items.append(contentsOf: helperItems(under: member, helpers: own, forksBySource: forksBySource, hasFollowingForks: hasForks))
                items.append(contentsOf: forkItems(under: member, forksBySource: forksBySource, rootParentID: member.id, visited: [member.id]))
            }
        }
        return items
    }

    private func trackedUserGroupID(forID id: UUID) -> UUID? {
        guard let thread = model.thread(id) else { return nil }
        return trackedUserGroupID(for: thread)
    }

    private func trackedUserGroupID(for thread: ChatThread) -> UUID? {
        guard let gid = thread.groupID, model.sidebarGroup(gid) != nil else { return nil }
        return gid
    }

    // MARK: Activity layout

    private func activityItems(
        helpers: [UUID: [ChatThread]],
        runningEntries: [SidebarRunningProminence.Entry] = [],
        autoPinnedIDs: Set<UUID> = []
    ) -> [SidebarItem] {
        let shown = model.threads.filter { !$0.isArchived && !$0.isInPanel }
        let validGroupIDs = Set(model.sidebarGroups.map(\.id))
        // A helper whose parent is here sits under it (see helperItems); one whose parent is
        // gone or archived stands on its own.
        let shownIDs = Set(shown.map(\.id))
        let standaloneCandidates = shown.filter { $0.parentThreadID.map { !shownIDs.contains($0) } ?? true }
        let visibleSources = Set(standaloneCandidates.filter { !$0.isSettled }.map(\.id))
            .union(model.visibleThreadModeHeadIDs(in: standaloneCandidates))
        let groupByID = Dictionary(uniqueKeysWithValues: standaloneCandidates.map { ($0.id, SidebarForkLayout.effectiveGroupID(of: $0, validGroupIDs: validGroupIDs)) })
        let forksBySource = SidebarForkLayout.forksBySource(
            in: standaloneCandidates.filter { !needsAttention($0) },
            visibleSources: visibleSources,
            groupByID: groupByID,
            extraUnnestedIDs: autoPinnedIDs
        )
        let active = standaloneCandidates.filter {
            needsAttention($0) || !SidebarForkLayout.isNested($0, visibleSources: visibleSources, groupByID: groupByID, extraUnnestedIDs: autoPinnedIDs)
        }
        // A settled thread stays among the settled whatever it is up to.
        let attention = Self.placed(active.filter { needsAttention($0) && !$0.isSettled })
        let attentionIDs = Set(attention.map(\.id))
        let rest = active.filter { !needsAttention($0) || $0.isSettled }
        var items: [SidebarItem] = runningSectionItems(entries: runningEntries, autoPinnedIDs: autoPinnedIDs)
        if !attention.isEmpty {
            items.append(SidebarItem(id: "attention", kind: .header("Needs attention", isFirst: items.isEmpty)))
            items.append(contentsOf: activityThreadItems(attention, helpers: helpers, forksBySource: forksBySource, autoPinnedIDs: autoPinnedIDs))
        }
        items.append(contentsOf: userGroupSectionItems(
            helpers: helpers,
            forksBySource: forksBySource,
            validGroupIDs: validGroupIDs,
            excludedIDs: attentionIDs,
            autoPinnedIDs: autoPinnedIDs,
            startsAfterItems: !items.isEmpty
        ))
        // Open ungrouped manual-pinned and transiently auto-pinned threads sit above day groups.
        let openUngrouped = rest.filter { !$0.isSettled && ($0.groupID.map { !validGroupIDs.contains($0) } ?? true) }
        let manualPinned = Self.placed(openUngrouped.filter(\.isPinned))
        let autoPinned = Self.placed(openUngrouped.filter { SidebarAutoPin.isRowAutoPinned($0, autoPinnedIDs: autoPinnedIDs) })
        if !manualPinned.isEmpty || !autoPinned.isEmpty {
            items.append(SidebarItem(id: "day-Pinned", kind: .header("Pinned", isFirst: items.isEmpty)))
            if !manualPinned.isEmpty {
                items.append(contentsOf: activityThreadItems(manualPinned, helpers: helpers, forksBySource: forksBySource, autoPinnedIDs: autoPinnedIDs))
            }
            if !autoPinned.isEmpty {
                items.append(contentsOf: activityThreadItems(autoPinned, helpers: helpers, forksBySource: forksBySource, autoPinnedIDs: autoPinnedIDs))
            }
        }
        for group in Self.activityGroups(openUngrouped.filter { !$0.isPinned && !autoPinnedIDs.contains($0.id) }) {
            // Without an attention or user-group section the day header is the first row, so it takes the tighter top padding.
            items.append(SidebarItem(id: "day-\(group.title)", kind: .header(group.title, isFirst: items.isEmpty)))
            items.append(contentsOf: activityThreadItems(group.threads, helpers: helpers, forksBySource: forksBySource, autoPinnedIDs: autoPinnedIDs))
        }
        // The settled threads sit under everything, whatever day they were last active,
        // latest settled first, under a header that folds them away. They keep their
        // place: no dragging among them.
        let settled = rest.filter(\.isSettled).sorted(by: AppModel.settledFirst)
        if !settled.isEmpty {
            items.append(SidebarItem(id: "settled", kind: .settledHeader(count: settled.count, isFirst: items.isEmpty)))
            if !model.settings.settledCollapsed {
                for thread in settled {
                    let project = model.project(thread.projectID)
                    let compact = model.settings.activityThreadStyle == .icon
                    items.append(SidebarItem(
                        id: SidebarItem.id(for: thread),
                        kind: .thread(thread, projectName: compact ? nil : (project?.name ?? ""), projectIcon: activityMark(project, compact: compact), peers: nil, movesInActivity: false, hasHelpers: false, hasForks: false)
                    ))
                }
            }
        }
        return items
    }

    /// Threads of one activity group, each with the helpers and forks under it. A thread can be dragged
    /// to another place within its own group; its helpers and forks follow it.
    private func activityThreadItems(
        _ threads: [ChatThread],
        helpers: [UUID: [ChatThread]],
        forksBySource: [UUID: [ChatThread]] = [:],
        autoPinnedIDs: Set<UUID> = []
    ) -> [SidebarItem] {
        let peers = threads.map(\.id)
        return threads.flatMap { thread in
            let own = helpers[thread.id] ?? []
            let ownForks = forksBySource[thread.id] ?? []
            let hasHelpers = !thread.isSettled && !own.isEmpty
            let hasForks = !thread.isSettled && !ownForks.isEmpty
            let project = model.project(thread.projectID)
            let compact = model.settings.activityThreadStyle == .icon
            let isAutoPinned = SidebarAutoPin.isRowAutoPinned(thread, autoPinnedIDs: autoPinnedIDs)
            return [SidebarItem(
                id: thread.id.uuidString,
                kind: .thread(thread, projectName: compact ? nil : (project?.name ?? ""), projectIcon: activityMark(project, compact: compact), peers: peers, movesInActivity: true, hasHelpers: hasHelpers, hasForks: hasForks),
                isAutoPinned: isAutoPinned
            )] + helperItems(under: thread, helpers: own, forksBySource: forksBySource, hasFollowingForks: hasForks)
                + forkItems(under: thread, forksBySource: forksBySource, rootParentID: thread.id, visited: [thread.id])
        }
    }

    /// A thread's project mark in the activity layout. In the icon style the slot in front
    /// of the title belongs to the project — the mark picked for it, or the folder mark
    /// until one is — so no thread wears a provider badge there and the thread's own state
    /// reads at the back instead. In the project-name style a picked mark leads the title
    /// and the project line below it drops (see `ThreadRowFace`); with none picked, the row
    /// keeps the folder line exactly as it was.
    private func activityMark(_ project: Project?, compact: Bool) -> ProjectIcon? {
        guard compact else { return project?.icon }
        return project?.icon ?? .symbol("folder.fill")
    }

    private func needsAttention(_ thread: ChatThread) -> Bool {
        guard let runtime = model.existingRuntime(for: thread.id) else { return false }
        return !runtime.approvals.isEmpty || !runtime.questions.isEmpty
    }

    private struct ActivityGroup {
        let title: String
        var threads: [ChatThread]
    }

    /// Threads grouped under Today, Yesterday, a weekday within the week, then a date.
    private static func activityGroups(_ threads: [ChatThread]) -> [ActivityGroup] {
        let calendar = Calendar.current
        var groups: [ActivityGroup] = []
        for thread in threads.sorted(by: { $0.updatedAt > $1.updatedAt }) {
            let title = dayTitle(for: thread.updatedAt, calendar: calendar)
            if groups.last?.title == title {
                groups[groups.count - 1].threads.append(thread)
            } else {
                groups.append(ActivityGroup(title: title, threads: [thread]))
            }
        }
        return groups.map { ActivityGroup(title: $0.title, threads: placed($0.threads)) }
    }

    /// Newest first, except threads dragged into place, which keep that place for the rest of their day.
    private static func placed(_ threads: [ChatThread]) -> [ChatThread] {
        let calendar = Calendar.current
        func order(_ thread: ChatThread) -> Double? {
            guard let order = thread.activityOrder, let day = thread.activityOrderDay,
                  calendar.isDate(day, inSameDayAs: thread.updatedAt) else { return nil }
            return order
        }
        return threads.sorted { lhs, rhs in
            switch (order(lhs), order(rhs)) {
            case let (left?, right?) where left != right: return left < right
            // Threads that became active after a reorder have no place yet and stay on top.
            case (nil, .some): return true
            case (.some, nil): return false
            default: return lhs.updatedAt > rhs.updatedAt
            }
        }
    }

    private static func dayTitle(for date: Date, calendar: Calendar) -> String {
        if calendar.isDateInToday(date) { return "Today" }
        if calendar.isDateInYesterday(date) { return "Yesterday" }
        let days = calendar.dateComponents([.day], from: calendar.startOfDay(for: date), to: calendar.startOfDay(for: .now)).day ?? 0
        if days < 7 { return date.formatted(.dateTime.weekday(.wide)) }
        if calendar.isDate(date, equalTo: .now, toGranularity: .year) {
            return date.formatted(.dateTime.month(.wide).day())
        }
        return date.formatted(.dateTime.month(.wide).day().year())
    }

    // MARK: Search

    @ViewBuilder
    private func focusRingOverlay(itemID: String) -> some View {
        if isListFocused && focusedItemID == itemID {
            RoundedRectangle(cornerRadius: Chrome.rowCornerRadius, style: .continuous)
                .stroke(Chrome.accent.opacity(0.85), lineWidth: 1.5)
                .allowsHitTesting(false)
        }
    }

    @ViewBuilder
    private func searchList(helpers: [UUID: [ChatThread]]) -> some View {
        let results = searchResults(helpers: helpers)
        let autoPinnedIDs = currentAutoPinnedIDs()
        if results.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                Text("No results")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Chrome.primaryText.opacity(0.92))
                Text("Try a thread title or a project name.")
                    .font(.system(size: 11))
                    .foregroundStyle(Chrome.secondaryText)
            }
            .padding(.horizontal, 8)
            .padding(.top, 14)
        } else {
            ForEach(Array(results.enumerated()), id: \.element.project.id) { index, result in
                if index > 0 {
                    Color.clear.frame(height: Chrome.groupGap)
                }
                let projectItemID = "search-project-\(result.project.id)"
                ProjectRow(snapshot: result.project, count: result.count, togglesExpansion: false)
                    .id(projectItemID)
                    .overlay { focusRingOverlay(itemID: projectItemID) }
                // Keyed like the main list, so a thread settled from here changes rows too.
                ForEach(result.threads, id: \.sidebarItemID) { thread in
                    let hasForks = !thread.isSettled && !model.forks(of: thread.id, extraUnnestedIDs: autoPinnedIDs).isEmpty
                    threadRow(
                        thread,
                        projectName: nil,
                        projectIcon: nil,
                        hasHelpers: !thread.isSettled && !(helpers[thread.id] ?? []).isEmpty,
                        hasForks: hasForks,
                        isAutoPinned: SidebarAutoPin.isRowAutoPinned(thread, autoPinnedIDs: autoPinnedIDs)
                    )
                    .id(thread.sidebarItemID)
                    .overlay { focusRingOverlay(itemID: thread.sidebarItemID) }
                }
            }
        }
    }

    /// Up and down in the search field walk the results without leaving the keyboard; the
    /// row highlights exactly as a clicked one does.
    private func moveSearchSelection(by offset: Int, helpers: [UUID: [ChatThread]]) {
        guard !query.isEmpty else { return }
        let results = searchResults(helpers: helpers).flatMap(\.threads)
        guard !results.isEmpty else { return }
        guard let current = model.selectedThreadID,
              let index = results.firstIndex(where: { $0.id == current }) else {
            model.selectedThreadID = (offset < 0 ? results.last : results.first)?.id
            return
        }
        let next = min(max(index + offset, 0), results.count - 1)
        model.selectedThreadID = results[next].id
    }

    /// The projects and threads matching the query, kept for the query and library they
    /// were found in: the field's submit, arrows and list all ask, and only a keystroke or
    /// a thread change looks again. Titles are matched lowercased, from a table the cache
    /// keeps per thread, so a keystroke lowercases the query once and nothing else.
    private func searchResults(helpers: [UUID: [ChatThread]]) -> [SidebarSearchResult] {
        let key = SidebarItemCache.SearchKey(threads: model.threads, projects: model.projects, query: query)
        return itemCache.search(for: key) { titles in
            let needle = query.lowercased()
            return model.projects.compactMap { project in
                let shown = model.threads.filter { $0.projectID == project.id && $0.isStandaloneListCandidate }
                let all = shown.flatMap { [$0] + (helpers[$0.id] ?? []) }
                let threads = project.name.lowercased().contains(needle)
                    ? all
                    : all.filter { titles[$0.id]?.contains(needle) ?? $0.title.lowercased().contains(needle) }
                return threads.isEmpty ? nil : SidebarSearchResult(project: project, threads: threads, count: all.count)
            }
        }
    }

    // MARK: Rows

    /// Drag a row up or down the list and it moves live: within its project in the project
    /// layout, within its group in the activity layout. The list's one gesture drives it
    /// (see `body`), ahead of the row's own click, so a drag never selects the thread on
    /// release; a plain click still does. The row only lifts and follows here.
    private func reorderableRow(_ thread: ChatThread, projectName: String?, projectIcon: ProjectIcon?, peers: [UUID]?, movesInActivity: Bool, hasHelpers: Bool, hasForks: Bool, isAutoPinned: Bool = false) -> some View {
        let isDragged = drag.id == thread.id
        return threadRow(thread, projectName: projectName, projectIcon: projectIcon, peers: peers, movesInActivity: movesInActivity, hasHelpers: hasHelpers, hasForks: hasForks, isAutoPinned: isAutoPinned, isDragged: isDragged)
            .offset(y: isDragged ? drag.visualOffset : 0)
            .zIndex(isDragged ? 1 : 0)
    }

    // MARK: Reorder

    /// The pointer has moved `translation` since the grab. The grabbed row follows it
    /// exactly and `RowDrag` swaps it past every neighbour whose centre it has crossed.
    private func dragChanged(_ id: UUID, translation: CGFloat) {
        if drag.id != id {
            drag = RowDrag(id: id)
            dragStartY = rowFrames.frame(for: id)?.midY
            // Taken once at the grab: the peers and their slots stand until a swap.
            dragPeers = DragPeers(peers(of: id), heights: slotHeights)
            NSCursor.closedHand.push()
        }
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) { drag.translation = translation }

        if let startY = dragStartY {
            let currentGroup = model.thread(id).flatMap { trackedUserGroupID(for: $0) }
            let action = SidebarGroupDropTarget.resolve(
                pointY: startY + translation,
                headerFrames: groupFrames.headerFrames,
                sectionBands: groupFrames.sectionBands,
                currentGroupID: currentGroup
            )
            pendingGroupDrop = action
            let highlighted: UUID? = if case .moveInto(let targetID) = action { targetID } else { nil }
            if dropTargetGroupID != highlighted { dropTargetGroupID = highlighted }
        }

        guard let snapshot = dragPeers else { return }
        let (order, group) = (snapshot.order, snapshot.group)
        let autoPinnedIDs = currentAutoPinnedIDs()
        let moved = drag.settle(order: order, heights: snapshot.heights, fallbackHeight: Chrome.rowHeight + 1) { neighbour, placeAfter in
            // The neighbour slides and the grabbed row's slot moves in the same animation
            // as its compensation, so it stays put under the pointer while the list flows
            // around it.
            withAnimation(SidebarMotion.dragSlide(reduceMotion: reduceMotion)) {
                if let group {
                    model.moveInActivity(id, to: neighbour, placeAfter: placeAfter, among: group)
                } else {
                    model.moveThread(id, to: neighbour, placeAfter: placeAfter, extraAutoPinnedIDs: autoPinnedIDs)
                }
            }
        }
        if moved {
            // The row's peers as the list stands now, not as it stood at the grab: every
            // swap reorders them. The slots are by id and stand.
            dragPeers = DragPeers(peers(of: id), heights: slotHeights)
            NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
        }
    }

    private func dragEnded() {
        guard let draggedID = drag.id else { return }
        NSCursor.pop()
        dragPeers = nil
        let dropAction = pendingGroupDrop
        pendingGroupDrop = .unchanged
        dragStartY = nil
        dropTargetGroupID = nil
        let slide = SidebarMotion.slide(reduceMotion: reduceMotion)
        switch dropAction {
        case .moveInto(let targetGroupID):
            withAnimation(slide) {
                _ = model.moveThread(draggedID, toSidebarGroup: targetGroupID)
                drag = RowDrag()
            }
        case .removeFromGroup:
            withAnimation(slide) {
                _ = model.moveThread(draggedID, toSidebarGroup: nil)
                drag = RowDrag()
            }
        case .unchanged:
            // The offset animates from wherever the pointer let go to the row's slot, so the
            // row settles instead of snapping.
            withAnimation(SidebarMotion.dragRelease(reduceMotion: reduceMotion)) { drag = RowDrag() }
        }
    }

    /// The threads a row can be reordered among, in their current order: its user group,
    /// its activity group (returned as `group` too, for the move), or its project's
    /// top-level ungrouped threads.
    private func peers(of id: UUID) -> (order: [UUID], group: [UUID]?) {
        let autoPinnedIDs = currentAutoPinnedIDs()
        if let thread = model.thread(id), let groupID = trackedUserGroupID(for: thread) {
            let members = SidebarAutoPin.orderedOpenThreads(
                model.threads(inSidebarGroup: groupID, extraAutoPinnedIDs: autoPinnedIDs),
                autoPinnedIDs: autoPinnedIDs
            )
            return (SidebarAutoPin.reorderPeers(for: thread, in: members, autoPinnedIDs: autoPinnedIDs), nil)
        }
        if model.settings.sidebarActivityView {
            let placements = threadPlacements
            for item in listItems(placements: placements, helpers: helpersByParent(placements: placements), autoPinnedIDs: autoPinnedIDs) {
                if case .thread(let thread, _, _, let peers, _, _, _) = item.kind, thread.id == id, let peers {
                    return (peers, peers)
                }
            }
            return ([], nil)
        }
        guard let thread = model.thread(id), let project = model.project(thread.projectID) else { return ([], nil) }
        let openThreads = SidebarAutoPin.orderedOpenThreads(
            model.threads(in: project, excludingGrouped: true, extraAutoPinnedIDs: autoPinnedIDs).filter { !$0.isSettled },
            autoPinnedIDs: autoPinnedIDs
        )
        return (SidebarAutoPin.reorderPeers(for: thread, in: openThreads, autoPinnedIDs: autoPinnedIDs), nil)
    }

    /// Each peer's slot: its row, the helper/fork rows or folded line under it, and the list's
    /// spacing after each. In thread mode each provider group adds its header, and each
    /// open group's Hydra heads take their own rows. A folded group keeps the header only.
    private func slotHeights(for order: [UUID]) -> [UUID: CGFloat] {
        let grouped = helpersByParent(placements: threadPlacements)
        let validGroupIDs = Set(model.sidebarGroups.map(\.id))
        let shown = model.threads.filter { !$0.isArchived && !$0.isInPanel }
        let visibleSources = Set(shown.filter { !$0.isSettled }.map(\.id))
            .union(model.visibleThreadModeHeadIDs(in: shown))
        let groupByID = Dictionary(uniqueKeysWithValues: shown.map { ($0.id, SidebarForkLayout.effectiveGroupID(of: $0, validGroupIDs: validGroupIDs)) })
        let forksBySource = SidebarForkLayout.forksBySource(in: shown, visibleSources: visibleSources, groupByID: groupByID, extraUnnestedIDs: currentAutoPinnedIDs())

        func forkSubtreeHeight(under source: ChatThread, visited: Set<UUID>) -> CGFloat {
            guard !source.isSettled else { return 0 }
            let direct = (forksBySource[source.id] ?? []).filter { !visited.contains($0.id) }
            guard !direct.isEmpty else { return 0 }
            if source.foldsForks {
                return (rowHeights.values["forks-\(source.id)"] ?? ThreadRowMetrics.helperHeight) + 1
            }
            var total: CGFloat = 0
            for fork in direct {
                total += (rowHeights.values[SidebarItem.id(for: fork)] ?? ThreadRowMetrics.helperHeight) + 1
                total += forkSubtreeHeight(under: fork, visited: visited.union([fork.id]))
            }
            return total
        }

        var heights: [UUID: CGFloat] = [:]
        for id in order {
            var height = (rowHeights.values[id.uuidString] ?? Chrome.rowHeight) + 1
            let helpers = grouped[id] ?? []
            let thread = model.thread(id)
            if !helpers.isEmpty {
                if thread?.foldsHelpers == true {
                    height += (rowHeights.values["helpers-\(id)"] ?? ThreadRowMetrics.helperHeight) + 1
                } else {
                    for helper in helpers where !helper.isHydraHead {
                        height += (rowHeights.values[helper.id.uuidString] ?? ThreadRowMetrics.helperHeight) + 1
                    }
                    let heads = helpers.filter(\.isHydraHead)
                    // Thread mode: one header per provider, then each open group's heads.
                    if thread?.hydraThreadMode == true, !heads.isEmpty {
                        for group in SidebarHeadGrouping.groups(in: heads) {
                            let headerID = SidebarHeadGrouping.itemID(parent: id, provider: group.provider)
                            height += (rowHeights.values[headerID] ?? ThreadRowMetrics.headGroupHeight) + 1
                            guard !model.settings.isSidebarGroupCollapsed(parent: id, provider: group.provider) else { continue }
                            for head in group.heads {
                                height += (rowHeights.values[head.id.uuidString] ?? ThreadRowMetrics.headRowHeight) + 1
                                height += forkSubtreeHeight(under: head, visited: [id, head.id])
                            }
                        }
                    } else {
                        let headCount = model.settings.hydraAutoHidesIdleHeads && !hasRunningHead(heads)
                            ? 0
                            : heads.count
                        if headCount > 0 {
                            let rows = (headCount + 5) / 6
                            height += (rowHeights.values["heads-\(id)"] ?? ThreadRowMetrics.headCardHeight(rows: rows)) + 1
                        }
                    }
                }
            }
            if let thread {
                height += forkSubtreeHeight(under: thread, visited: [id])
            }
            heights[id] = height
        }
        return heights
    }

    /// What a drag reuses between pointer moves: the grabbed row's peers in their order,
    /// the group they form in the activity layout, and each peer's slot height.
    private struct DragPeers {
        let order: [UUID]
        let group: [UUID]?
        let heights: [UUID: CGFloat]

        init(_ peers: (order: [UUID], group: [UUID]?), heights: ([UUID]) -> [UUID: CGFloat]) {
            order = peers.order
            group = peers.group
            self.heights = heights(peers.order)
        }
    }

    private func threadRow(_ thread: ChatThread, itemID: String? = nil, projectName: String?, projectIcon: ProjectIcon?, peers: [UUID]? = nil, movesInActivity: Bool = false, hasHelpers: Bool, hasForks: Bool = false, isAutoPinned: Bool = false, isDragged: Bool = false) -> some View {
        let resolvedItemID = itemID ?? thread.sidebarItemID
        // A thread with helpers or forks under it gets the fold button; a settled one shows none.
        // `.equatable()` skips the parent's re-evaluation for rows whose value inputs did
        // not change; the row still observes the model's per-thread cells inside its body.
        return archivePopover(for: thread, itemID: resolvedItemID, on: renamePopover(for: thread, itemID: resolvedItemID, on: deletePopover(for: thread, itemID: resolvedItemID, on: SidebarThreadRow(
            snapshot: thread,
            projectName: projectName,
            projectIcon: projectIcon,
            peers: peers,
            movesInActivity: movesInActivity,
            menuRequests: menuRequests,
            isAutoPinned: isAutoPinned,
            isDragged: isDragged,
            // The popover is another window: no glide can cross into the main one from it.
            listFrame: inPopover ? nil : listFrame,
            hasHelpers: hasHelpers,
            hasForks: hasForks,
            onToggleFold: (hasHelpers || hasForks) ? { foldChildren(of: thread.id, hasHelpers: hasHelpers, hasForks: hasForks) } : nil,
            onRename: {
                // The live record: the item's snapshot does not follow a title change.
                let live = model.thread(thread.id) ?? thread
                renameText = live.title
                renaming = RenamingThreadPopover(thread: live, itemID: resolvedItemID)
            },
            onDelete: {
                if model.settings.confirmBeforeDeleting {
                    pendingDeletion = PendingThreadPopover(threadID: thread.id, itemID: resolvedItemID)
                } else {
                    withAnimation(SidebarMotion.slide(reduceMotion: reduceMotion)) {
                        model.delete(thread.id)
                    }
                }
            }
        ).equatable())))
    }

    // MARK: Keyboard navigation

    private var hasActiveModalPopover: Bool {
        isCreatingGroup || isAddingProject || renaming != nil || renamingGroup != nil || pendingDeletion != nil || pendingArchive != nil
    }

    private func searchFocusableRows(helpers: [UUID: [ChatThread]], autoPinnedIDs: Set<UUID> = []) -> [SidebarFocusableRow] {
        searchResults(helpers: helpers).flatMap { result in
            [SidebarFocusableRow.project(id: result.project.id, itemID: "search-project-\(result.project.id)", isExpanded: true, togglesExpansion: false)]
                + result.threads.map { thread in
                    SidebarFocusableRow.thread(
                        id: thread.id,
                        itemID: thread.sidebarItemID,
                        parentItemID: "search-project-\(result.project.id)",
                        isCollapsible: false,
                        isCollapsed: false
                    )
                }
        }
    }

    private func handleArrowMove(delta: Int, rows: [SidebarFocusableRow], proxy: ScrollViewProxy) -> KeyPress.Result {
        guard isListFocused, !hasActiveModalPopover,
              let next = SidebarKeyboardNavigation.moveFocus(
                  in: rows,
                  currentItemID: focusedItemID,
                  selectedThreadID: model.selectedThreadID,
                  delta: delta
              ) else {
            return .ignored
        }
        focusedItemID = next
        withAnimation(SidebarMotion.slide(reduceMotion: reduceMotion)) {
            proxy.scrollTo(next, anchor: .center)
        }
        return .handled
    }

    private func handleHorizontalKey(
        _ direction: SidebarKeyboardNavigation.HorizontalDirection,
        rows: [SidebarFocusableRow],
        proxy: ScrollViewProxy
    ) -> KeyPress.Result {
        guard isListFocused, !hasActiveModalPopover, query.isEmpty else { return .ignored }
        let targetID = focusedItemID ?? rows.first(where: { $0.threadID == model.selectedThreadID })?.itemID
        guard let index = rows.firstIndex(where: { $0.itemID == targetID }) else { return .ignored }
        let row = rows[index]
        let action = SidebarKeyboardNavigation.horizontalAction(for: row, direction: direction)
        switch action {
        case .none:
            return .ignored
        case .focusParent(let parentItemID):
            focusedItemID = parentItemID
            withAnimation(SidebarMotion.slide(reduceMotion: reduceMotion)) { proxy.scrollTo(parentItemID, anchor: .center) }
            return .handled
        case .focusFirstChild:
            guard let nextID = SidebarKeyboardNavigation.firstChildItemID(in: rows, fromIndex: index) else { return .ignored }
            focusedItemID = nextID
            withAnimation(SidebarMotion.slide(reduceMotion: reduceMotion)) { proxy.scrollTo(nextID, anchor: .center) }
            return .handled
        default:
            executeHorizontalAction(action)
            return .handled
        }
    }

    private func handleReturnKey(rows: [SidebarFocusableRow]) -> KeyPress.Result {
        guard isListFocused, !hasActiveModalPopover else { return .ignored }
        let targetID = focusedItemID ?? rows.first(where: { $0.threadID == model.selectedThreadID })?.itemID
        guard let row = rows.first(where: { $0.itemID == targetID }) else { return .ignored }
        switch SidebarKeyboardNavigation.activateAction(for: row) {
        case .openThread(let threadID):
            model.selectedThreadID = threadID
            if inPopover { dismiss?() }
            return .handled
        case .toggleProject(let id):
            withAnimation(SidebarMotion.slide(reduceMotion: reduceMotion)) { model.updateProject(id) { $0.isExpanded.toggle() } }
            return .handled
        case .toggleUserGroup(let id):
            withAnimation(SidebarMotion.slide(reduceMotion: reduceMotion)) { model.toggleSidebarGroupCollapsed(id) }
            return .handled
        case .toggleSettled:
            withAnimation(SidebarMotion.slide(reduceMotion: reduceMotion)) { model.settings.settledCollapsed.toggle() }
            return .handled
        case .toggleRunning:
            withAnimation(SidebarMotion.slide(reduceMotion: reduceMotion)) { model.settings.runningSectionCollapsed.toggle() }
            return .handled
        case .toggleHeadGroup(let parentID, let provider):
            withAnimation(SidebarMotion.slide(reduceMotion: reduceMotion)) { model.settings.toggleSidebarGroupCollapsed(parent: parentID, provider: provider) }
            return .handled
        case .expandHelpers(let parentID):
            fold(parentID)
            return .handled
        case .expandForks(let sourceID):
            foldForks(sourceID)
            return .handled
        case .none:
            return .ignored
        }
    }

    private func executeHorizontalAction(_ action: SidebarKeyboardNavigation.HorizontalAction) {
        switch action {
        case .toggleProject(let id):
            withAnimation(SidebarMotion.slide(reduceMotion: reduceMotion)) { model.updateProject(id) { $0.isExpanded.toggle() } }
        case .toggleUserGroup(let id):
            withAnimation(SidebarMotion.slide(reduceMotion: reduceMotion)) { model.toggleSidebarGroupCollapsed(id) }
        case .toggleSettled:
            withAnimation(SidebarMotion.slide(reduceMotion: reduceMotion)) { model.settings.settledCollapsed.toggle() }
        case .toggleRunning:
            withAnimation(SidebarMotion.slide(reduceMotion: reduceMotion)) { model.settings.runningSectionCollapsed.toggle() }
        case .toggleHeadGroup(let parentID, let provider):
            withAnimation(SidebarMotion.slide(reduceMotion: reduceMotion)) { model.settings.toggleSidebarGroupCollapsed(parent: parentID, provider: provider) }
        case .expandHelpersAndForks(let id):
            withAnimation(SidebarMotion.slide(reduceMotion: reduceMotion)) {
                model.updateThread(id) {
                    $0.foldsHelpers = false
                    $0.foldsForks = false
                }
            }
        case .collapseHelpersAndForks(let id):
            withAnimation(SidebarMotion.slide(reduceMotion: reduceMotion)) {
                model.updateThread(id) {
                    $0.foldsHelpers = true
                    $0.foldsForks = true
                }
            }
        case .expandForks(let id):
            withAnimation(SidebarMotion.slide(reduceMotion: reduceMotion)) { model.updateThread(id) { $0.foldsForks = false } }
        case .collapseForks(let id):
            withAnimation(SidebarMotion.slide(reduceMotion: reduceMotion)) { model.updateThread(id) { $0.foldsForks = true } }
        case .expandHelpers(let id):
            withAnimation(SidebarMotion.slide(reduceMotion: reduceMotion)) { model.updateThread(id) { $0.foldsHelpers = false } }
        case .focusParent, .focusFirstChild, .none:
            break
        }
    }

    private func focusableRows(from items: [SidebarItem], autoPinnedIDs: Set<UUID> = []) -> [SidebarFocusableRow] {
        SidebarKeyboardNavigation.focusableRows(
            from: items,
            isSettledCollapsed: model.settings.settledCollapsed,
            isGroupCollapsed: { parentID, provider in
                model.settings.isSidebarGroupCollapsed(parent: parentID, provider: provider)
            },
            threadLookup: { model.thread($0) },
            forksLookup: { model.forks(of: $0, extraUnnestedIDs: autoPinnedIDs) }
        )
    }
}

/// Shared motion policy for the sidebar using project primitives while respecting Reduce Motion
/// and suppressing structural list animations during active row drags.
enum SidebarMotion {
    static func slide(reduceMotion: Bool, isDragging: Bool = false) -> Animation? {
        guard !reduceMotion, !isDragging else { return nil }
        return Chrome.panelSlide
    }

    static func hover(reduceMotion: Bool) -> Animation? {
        reduceMotion ? nil : Chrome.hover
    }

    static func dragSlide(reduceMotion: Bool) -> Animation? {
        reduceMotion ? nil : .spring(response: 0.28, dampingFraction: 0.82)
    }

    static func dragRelease(reduceMotion: Bool) -> Animation? {
        reduceMotion ? nil : .spring(response: 0.32, dampingFraction: 0.8)
    }

    static func transition(settledOrStructural: Bool, reduceMotion: Bool) -> AnyTransition {
        if reduceMotion || settledOrStructural { return .opacity }
        return .sidebarRow
    }

    static func chevronAngle(collapsed: Bool) -> Angle {
        .degrees(collapsed ? 0 : 90)
    }
}

/// Structural token driving the sidebar list's single coordinated layout animation.
struct SidebarAnimationTrigger: Equatable {
    private struct ThreadEntry: Equatable {
        let id: UUID
        let projectID: UUID
        let parentThreadID: UUID?
        let forkedFromThreadID: UUID?
        let groupID: UUID?
        let isArchived: Bool
        let isInPanel: Bool
        let isSettled: Bool
        let isPinned: Bool
        let sortOrder: Double?
        let activityOrder: Double?
        let foldsHelpers: Bool
        let foldsForks: Bool
        let hydraThreadMode: Bool
    }

    private let entries: [ThreadEntry]
    private let projectExpanded: [Bool]
    private let groups: [SidebarGroup]
    private let settledCollapsed: Bool
    private let collapsedHeadGroups: Set<String>
    private let sidebarActivityView: Bool
    private let hydraAutoHidesIdleHeads: Bool
    private let runningIDs: Set<UUID>
    private let runningCollapsed: Bool
    private let autoPinnedIDs: Set<UUID>

    init(
        threads: [ChatThread],
        projectExpanded: [Bool],
        groups: [SidebarGroup],
        settledCollapsed: Bool,
        collapsedHeadGroups: Set<String>,
        sidebarActivityView: Bool = false,
        hydraAutoHidesIdleHeads: Bool = false,
        runningIDs: Set<UUID> = [],
        runningCollapsed: Bool = false,
        autoPinnedIDs: Set<UUID> = []
    ) {
        entries = threads.map {
            ThreadEntry(
                id: $0.id,
                projectID: $0.projectID,
                parentThreadID: $0.parentThreadID,
                forkedFromThreadID: $0.forkedFromThreadID,
                groupID: $0.groupID,
                isArchived: $0.isArchived,
                isInPanel: $0.isInPanel,
                isSettled: $0.isSettled,
                isPinned: $0.isPinned,
                sortOrder: $0.sortOrder,
                activityOrder: $0.activityOrder,
                foldsHelpers: $0.foldsHelpers,
                foldsForks: $0.foldsForks,
                hydraThreadMode: $0.hydraThreadMode
            )
        }
        self.projectExpanded = projectExpanded
        self.groups = groups
        self.settledCollapsed = settledCollapsed
        self.collapsedHeadGroups = collapsedHeadGroups
        self.sidebarActivityView = sidebarActivityView
        self.hydraAutoHidesIdleHeads = hydraAutoHidesIdleHeads
        self.runningIDs = runningIDs
        self.runningCollapsed = runningCollapsed
        self.autoPinnedIDs = autoPinnedIDs
    }
}

/// The shortcut's question: the thread by name, with Delete beside Archive under it.
/// Return archives and Escape asks nothing. Archive takes focus as the popover opens,
/// which makes the popover key; when that is late or lost and the keys land on the chat
/// window behind it instead, the monitor answers them, so Return never goes on to the
/// composer.
private struct ArchiveThreadPopover: View {
    let thread: ChatThread
    let onArchive: () -> Void
    let onDelete: () -> Void
    let onDismiss: () -> Void

    @FocusState private var isFocused: Bool
    @State private var keyMonitor: Any?

    var body: some View {
        PopoverMenu {
            VStack(alignment: .leading, spacing: 9) {
                Text("Archive \(Text(verbatim: "\u{201C}\(thread.title)\u{201D}").fontWeight(.semibold))?")
                    .font(.system(size: 12))
                    .lineLimit(2)
                    .truncationMode(.tail)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                HStack(spacing: 6) {
                    Spacer(minLength: 0)
                    Button(action: onDelete) {
                        Text("Delete").foregroundStyle(.red)
                    }
                    .buttonStyle(.glass)
                    .help("Remove the thread and its history")
                    Button("Archive", action: onArchive)
                        .buttonStyle(.glassProminent)
                        .keyboardShortcut(.defaultAction)
                        .focusable()
                        .focused($isFocused)
                        .focusEffectDisabled()
                        .help("Move it to Archived (Return)")
                }
                .controlSize(.small)
            }
            .padding(.horizontal, 8)
            .padding(.top, 6)
            .padding(.bottom, 4)
        }
        .frame(width: 272)
        .onAppear {
            isFocused = true
            keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
                guard event.window is ThreadWindow,
                      event.modifierFlags.intersection(KeyChord.allowedModifiers).isEmpty else { return event }
                switch event.keyCode {
                case 36, 76: onArchive() // Return, keypad Enter
                case 53: onDismiss() // Escape
                default: return event
                }
                return nil
            }
        }
        .onDisappear {
            if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
            keyMonitor = nil
        }
    }
}

/// What the delete popover asks: the thread by name, what stays, and the destructive choice
/// as a red row like the ellipsis menu's, with a second one for a thread's worktree.
private struct DeleteThreadPopover: View {
    let thread: ChatThread
    let onDelete: (_ removeWorktree: Bool) -> Void

    var body: some View {
        PopoverMenu {
            PopoverSectionHeader("Delete this thread?")
            PopoverNote("“\(thread.title)” and its history will be removed. Files in your project stay as they are.")
            PopoverDivider()
            PopoverItem("Delete thread", symbol: "trash", isDestructive: true) { onDelete(false) }
            if thread.worktreePath != nil {
                PopoverItem("Delete thread and worktree", symbol: "trash", isDestructive: true) { onDelete(true) }
            }
        }
        .frame(width: 280)
    }
}

/// What the rename popover asks: the title field and the choice, on the row itself
/// like the delete question. Clicking away keeps the thread's title.
private struct NameEntryPopover: View {
    let header: String
    let placeholder: String
    let actionTitle: String
    let initialText: String
    let onSubmit: (String) -> Void
    let onCancel: () -> Void

    @State private var text: String
    @FocusState private var isFocused: Bool

    init(
        header: String,
        placeholder: String,
        actionTitle: String,
        initialText: String,
        onSubmit: @escaping (String) -> Void,
        onCancel: @escaping () -> Void
    ) {
        self.header = header
        self.placeholder = placeholder
        self.actionTitle = actionTitle
        self.initialText = initialText
        self.onSubmit = onSubmit
        self.onCancel = onCancel
        _text = State(initialValue: initialText)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(header)
                .font(.system(size: 13, weight: .semibold))
            TextField(placeholder, text: $text)
                .textFieldStyle(.roundedBorder)
                .focused($isFocused)
                .onSubmit {
                    guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
                    onSubmit(text)
                }
            HStack {
                Spacer()
                Button("Cancel", action: onCancel)
                    .buttonStyle(.bordered)
                Button(actionTitle) { onSubmit(text) }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            .controlSize(.regular)
        }
        .padding(14)
        .frame(width: 300)
        .onAppear { isFocused = true }
    }
}

private struct RenameThreadPopover: View {
    let title: String
    let onRename: (String) -> Void
    let onCancel: () -> Void

    var body: some View {
        NameEntryPopover(
            header: "Rename thread",
            placeholder: "Title",
            actionTitle: "Rename",
            initialText: title,
            onSubmit: onRename,
            onCancel: onCancel
        )
    }
}

/// One provider's Hydra heads under a parent, in `SidebarView.orderedHeads` order.
struct SidebarHeadGroup: Equatable {
    var provider: ProviderKind
    var heads: [ChatThread]
}

/// A row under a parent in thread mode: a plain helper, a provider header, or a head.
enum SidebarHeadRow: Equatable {
    case plain(UUID, isLast: Bool)
    case group(provider: ProviderKind, count: Int, endsConnector: Bool)
    case head(UUID, isLast: Bool)

    /// The connector stops on this row. Every other row in the run leaves it open.
    fileprivate func endingConnector() -> SidebarHeadRow {
        switch self {
        case .plain(let id, _):
            return .plain(id, isLast: true)
        case .group(let provider, let count, _):
            return .group(provider: provider, count: count, endsConnector: true)
        case .head(let id, _):
            return .head(id, isLast: true)
        }
    }
}

/// Pure fork-nesting and ordering rules shared between AppModel and SidebarView.
enum SidebarForkLayout {
    static func effectiveGroupID(of thread: ChatThread, validGroupIDs: Set<UUID>) -> UUID? {
        guard let gid = thread.groupID, validGroupIDs.contains(gid) else { return nil }
        return gid
    }

    static func isNested(
        _ thread: ChatThread,
        visibleSources: Set<UUID>,
        groupByID: [UUID: UUID?]? = nil,
        extraUnnestedIDs: Set<UUID> = []
    ) -> Bool {
        guard thread.isStandaloneListCandidate, !thread.isSettled, !thread.isPinned,
              !extraUnnestedIDs.contains(thread.id),
              let sourceID = thread.forkedFromThreadID, visibleSources.contains(sourceID) else { return false }
        if let groupByID {
            let sourceGroup = groupByID[sourceID] ?? nil
            let forkGroup = groupByID[thread.id] ?? nil
            return forkGroup == sourceGroup
        }
        return true
    }

    static func forksBySource(
        in threads: [ChatThread],
        visibleSources: Set<UUID>,
        groupByID: [UUID: UUID?]? = nil,
        extraUnnestedIDs: Set<UUID> = []
    ) -> [UUID: [ChatThread]] {
        var grouped: [UUID: [ChatThread]] = [:]
        for thread in threads where isNested(thread, visibleSources: visibleSources, groupByID: groupByID, extraUnnestedIDs: extraUnnestedIDs) {
            guard let sourceID = thread.forkedFromThreadID else { continue }
            grouped[sourceID, default: []].append(thread)
        }
        return grouped.mapValues { list in
            list.sorted { lhs, rhs in
                switch (lhs.sortOrder, rhs.sortOrder) {
                case let (left?, right?) where left != right: return left < right
                case (nil, .some): return true
                case (.some, nil): return false
                default: return lhs.createdAt > rhs.createdAt
                }
            }
        }
    }
}

/// Groups a parent's Hydra heads by provider for the thread-mode sidebar. Providers
/// lead in the order their first head has in `orderedHeads` (running first, then
/// newest). Heads of one provider stay in that order. The connector is one line down
/// the rows still shown: it ends on the last of them, recomputed after a group folds,
/// so the tick does not stay on a head that the fold has taken out of the list.
enum SidebarHeadGrouping {
    static func groups(in heads: [ChatThread]) -> [SidebarHeadGroup] {
        var grouped: [SidebarHeadGroup] = []
        var indexByProvider: [ProviderKind: Int] = [:]
        for head in SidebarView.orderedHeads(heads) {
            if let index = indexByProvider[head.provider] {
                grouped[index].heads.append(head)
            } else {
                indexByProvider[head.provider] = grouped.count
                grouped.append(SidebarHeadGroup(provider: head.provider, heads: [head]))
            }
        }
        return grouped
    }

    /// Stable list id for a parent thread's provider header.
    static func itemID(parent: UUID, provider: ProviderKind) -> String {
        "head-group-\(parent.uuidString)-\(provider.rawValue)"
    }

    /// Plain helpers, then one header per provider and that provider's heads when
    /// `isCollapsed` is false. `isLast` / `endsConnector` is set on the last row only.
    static func threadModeRows(
        plain: [ChatThread],
        heads: [ChatThread],
        endsOnLastRow: Bool = true,
        isCollapsed: (ProviderKind) -> Bool
    ) -> [SidebarHeadRow] {
        var rows: [SidebarHeadRow] = plain.map { .plain($0.id, isLast: false) }
        for group in groups(in: heads) {
            rows.append(.group(provider: group.provider, count: group.heads.count, endsConnector: false))
            if isCollapsed(group.provider) { continue }
            for head in group.heads {
                rows.append(.head(head.id, isLast: false))
            }
        }
        if endsOnLastRow, let last = rows.indices.last {
            rows[last] = rows[last].endingConnector()
        }
        return rows
    }
}

/// One entry of the sidebar list. Thread entries use the thread's id in both layouts, and a
/// settled thread's row is an entry of its own: the open row leaves and the settled one
/// arrives as the list makes room for it; a reopen's ghost glides between the two.
struct SidebarItem: Identifiable {
    enum Kind {
        case gap(CGFloat)
        case runningHeader(count: Int, isCollapsed: Bool, isFirst: Bool)
        case runningThread(ChatThread, projectName: String?, projectIcon: ProjectIcon?, isNested: Bool, runningChildCount: Int)
        /// A project, with what a folded one shows: its threads and their helpers.
        case project(Project, count: Int)
        case header(String, isFirst: Bool)
        /// The Settled section's header: the title, how many settled threads it holds,
        /// and whether they are folded away. The collapsed flag lives in settings.
        case settledHeader(count: Int, isFirst: Bool)
        /// A user-defined collapsible group header displaying chevron, name, and member count.
        case userGroup(SidebarGroup, count: Int, isFirst: Bool)
        /// A provider's Hydra heads under one parent, in thread mode. The count is how
        /// many heads the group holds. `endsConnector` is the tick on this header when
        /// it is the last row still shown. The fold itself lives in settings.
        case headGroup(parent: UUID, provider: ProviderKind, count: Int, endsConnector: Bool)
        /// A thread, with its project's name in the activity layout, the threads it can be
        /// reordered among, and whether it has helpers or forks to fold away.
        case thread(ChatThread, projectName: String?, projectIcon: ProjectIcon?, peers: [UUID]?, movesInActivity: Bool, hasHelpers: Bool, hasForks: Bool)
        /// A helper under its parent thread; the last one ends the connector.
        case helper(ChatThread, isLast: Bool)
        /// The parent's Hydra heads as glyph cards.
        case headCards(parent: ChatThread, heads: [ChatThread], endsConnector: Bool)
        /// A parent's folded helpers, as one line that unfolds them.
        case helperStub(parent: ChatThread, helpers: [ChatThread], endsConnector: Bool)
        /// A thread forked from a visible source, nested beneath it with a connector.
        case fork(ChatThread, rootParentID: UUID, depth: Int, isLast: Bool, hasSubforks: Bool)
        /// A source's folded forks, as one line that unfolds them.
        case forkStub(source: ChatThread, forks: [ChatThread], rootParentID: UUID, depth: Int, isLast: Bool)
    }

    let id: String
    let kind: Kind
    let isAutoPinned: Bool

    init(id: String, kind: Kind, isAutoPinned: Bool = false) {
        self.id = id
        self.kind = kind
        self.isAutoPinned = isAutoPinned
    }

    static func id(for thread: ChatThread) -> String {
        thread.sidebarItemID
    }
}

private extension ChatThread {
    var sidebarItemID: String {
        isSettled ? "settled-\(id.uuidString)" : id.uuidString
    }
}

private extension AnyTransition {
    /// A row leaves at once and arrives once its neighbours have mostly made room, so rows moving past
    /// each other never draw over one another. These two fades are deliberately quick and
    /// not the settle flight: on a settle or reopen the ghost is the motion, and the
    /// departing row has to be gone under it at once rather than linger as a fading
    /// remnant while the list closes up.
    static var sidebarRow: AnyTransition {
        .asymmetric(
            insertion: .opacity.animation(.easeIn(duration: 0.18).delay(0.12)),
            removal: .opacity.animation(.easeOut(duration: 0.06))
        )
    }
}

private struct ProjectRow: View {
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// The project as the list last built it; `project` below is the live record.
    let snapshot: Project
    /// The row reads its own project through the model's per-project cell, so a change to
    /// it re-renders this row alone and a change to any other project does not reach it.
    /// The snapshot is the fallback for a project that has just been removed.
    private var project: Project { model.project(snapshot.id) ?? snapshot }
    /// What a folded project shows: its threads and the helpers under them, counted by the
    /// list once for every row rather than here, per row, over the whole library.
    let count: Int
    var togglesExpansion = true

    @State private var isMenuPresented = false

    var body: some View {
        // The global switch in Settings activates every project at once; only a project
        // explicitly switched here keeps its own choice, and shows dimmed while off.
        let isActive = model.settings.isProjectActive(project.id)
        SidebarRow(
            title: project.name,
            accessoryWidth: 40,
            action: {
                guard togglesExpansion else { return }
                withAnimation(SidebarMotion.slide(reduceMotion: reduceMotion)) {
                    model.updateProject(project.id) { $0.isExpanded.toggle() }
                }
            },
            icon: {
                SidebarIconBadge {
                    if let icon = project.icon {
                        ProjectIconMark(icon: icon, size: 12)
                    } else {
                        SidebarSymbol("folder.fill")
                    }
                }
            },
            accessory: { hovering in
                if hovering || isMenuPresented {
                    HStack(spacing: 0) {
                        RowActionsButton(actions: actions(isActive: isActive), isPresented: $isMenuPresented)
                        Button {
                            model.newThread(in: project)
                        } label: {
                            RowAccessoryIcon("plus")
                        }
                        .buttonStyle(.plain)
                        .help("New thread in \(project.name)")
                    }
                } else if !project.isExpanded, count > 0 {
                    Text(verbatim: "\(count)")
                        .font(.system(size: 11).monospacedDigit())
                        .foregroundStyle(Chrome.secondaryText)
                        .padding(.trailing, 4)
                }
            }
        )
        .opacity(isActive ? 1 : 0.55)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(SidebarAccessibility.projectLabel(name: project.name, count: count, isActive: isActive)))
        .accessibilityValue(Text(SidebarAccessibility.projectValue(togglesExpansion: togglesExpansion, isExpanded: project.isExpanded)))
        .accessibilityAddTraits(SidebarAccessibility.headerTraits(interactive: togglesExpansion))
        .accessibilityAction {
            guard togglesExpansion else { return }
            withAnimation(SidebarMotion.slide(reduceMotion: reduceMotion)) {
                model.updateProject(project.id) { $0.isExpanded.toggle() }
            }
        }
        .accessibilityActions {
            if togglesExpansion {
                Button(SidebarAccessibility.foldActionTitle(collapsed: !project.isExpanded)) {
                    withAnimation(SidebarMotion.slide(reduceMotion: reduceMotion)) {
                        model.updateProject(project.id) { $0.isExpanded.toggle() }
                    }
                }
            }
            Button("New thread") { model.newThread(in: project) }
            Button("New thread in worktree") { model.newThread(in: project, workspace: .worktree) }
        }
        // Snapshots only: the menu builder must not capture the row, so the AppKit menu it
        // builds cannot pin the row's state storage (and its responder with it) after dismiss.
        .contextMenu { [project, model] in
            let projectSnapshot = project
            let modelSnapshot = model
            let activeSnapshot = modelSnapshot.settings.isProjectActive(projectSnapshot.id)
            let overrideSnapshot = modelSnapshot.settings.hasProjectActivationOverride(for: projectSnapshot.id)
            RowActionMenuButtons(actions: Self.contextMenuActions(
                project: projectSnapshot,
                isActive: activeSnapshot,
                hasOverride: overrideSnapshot,
                model: modelSnapshot
            ))
            // The pair that new chats in this project start on. The menu shows only when
            // there is a pair to choose. Value snapshots only, as above.
            let pairsSnapshot = modelSnapshot.hydraPickerPairs.map { pair in
                ProjectPairChoice(id: pair.id, title: HydraPairSummary.title(pair, registry: modelSnapshot.providers))
            }
            if !pairsSnapshot.isEmpty {
                Divider()
                Menu {
                    ProjectPairMenuItems(projectID: projectSnapshot.id, selectedID: projectSnapshot.hydraPairID, pairs: pairsSnapshot, model: modelSnapshot)
                } label: {
                    Label("Start new chats on", systemImage: "point.3.connected.trianglepath.dotted")
                }
            }
        }
    }

    /// The context menu's items, built from value snapshots with weak model captures: the
    /// AppKit menu outlives the right-click, so its callbacks must not retain the row.
    /// (The ellipsis popover keeps `actions(isActive:)`; it is not an AppKit menu.)
    private static func contextMenuActions(project: Project, isActive: Bool, hasOverride: Bool, model: AppModel) -> [RowAction] {
        let projectID = project.id
        var items = [
            RowAction(title: "New thread", symbol: "square.and.pencil") { [weak model, project] in
                guard let model else { return }
                model.newThread(in: project)
            },
            RowAction(title: "New thread in worktree", symbol: "square.stack.3d.up") { [weak model, project] in
                guard let model else { return }
                model.newThread(in: project, workspace: .worktree)
            },
            RowAction(title: "Reveal in Finder", symbol: "folder", startsGroup: true) { [weak model, path = project.path] in
                guard model != nil else { return }
                Workspace.revealInFinder(path)
            },
            RowAction(title: "Remove project", symbol: "trash", isDestructive: true, startsGroup: true) { [weak model, project] in
                guard let model else { return }
                model.removeProject(project)
            },
        ]
        items.append(RowAction(
            title: isActive ? "Deactivate project" : "Activate project",
            symbol: "power",
            startsGroup: true
        ) { [weak model, projectID, isActive] in
            guard let model else { return }
            model.settings.setProjectActive(!isActive, for: projectID)
        })
        if hasOverride {
            items.append(RowAction(title: "Follow global setting", symbol: "arrow.uturn.backward") { [weak model, projectID] in
                guard let model else { return }
                model.settings.clearProjectActivationOverride(for: projectID)
            })
        }
        return items
    }

    private func actions(isActive: Bool) -> [RowAction] {
        var items = [
            RowAction(title: "New thread", symbol: "square.and.pencil") { model.newThread(in: project) },
            RowAction(title: "New thread in worktree", symbol: "square.stack.3d.up") {
                model.newThread(in: project, workspace: .worktree)
            },
            RowAction(title: "Reveal in Finder", symbol: "folder", startsGroup: true) { Workspace.revealInFinder(project.path) },
            RowAction(title: "Remove project", symbol: "trash", isDestructive: true, startsGroup: true) {
                model.removeProject(project)
            },
        ]
        items.append(RowAction(
            title: isActive ? "Deactivate project" : "Activate project",
            symbol: "power",
            startsGroup: true
        ) {
            model.settings.setProjectActive(!isActive, for: project.id)
        })
        if model.settings.hasProjectActivationOverride(for: project.id) {
            items.append(RowAction(title: "Follow global setting", symbol: "arrow.uturn.backward") {
                model.settings.clearProjectActivationOverride(for: project.id)
            })
        }
        return items
    }
}

/// One pair as the submenu shows it: its id and its title.
private struct ProjectPairChoice: Identifiable {
    let id: UUID
    let title: String
}

/// The items of the project row's pair submenu: one per pair the picker offers, plus one
/// that removes the rule. A check mark shows the current choice. Callbacks hold the model
/// weakly, as the other context-menu actions do.
private struct ProjectPairMenuItems: View {
    let projectID: UUID
    let selectedID: UUID?
    let pairs: [ProjectPairChoice]
    let model: AppModel

    var body: some View {
        Button { [weak model, projectID] in
            model?.setHydraPair(nil, forProject: projectID)
        } label: {
            if selectedID == nil {
                Label("The chat's last pair", systemImage: "checkmark")
            } else {
                Text("The chat's last pair")
            }
        }
        Divider()
        ForEach(pairs) { pair in
            Button { [weak model, projectID, pairID = pair.id] in
                model?.setHydraPair(pairID, forProject: projectID)
            } label: {
                if selectedID == pair.id {
                    Label(pair.title, systemImage: "checkmark")
                } else {
                    Text(pair.title)
                }
            }
        }
    }
}

private enum ThreadRowMetrics {
    static let detailedVerticalPadding: CGFloat = 7
    /// A two-line activity row: title, project line and their padding.
    static let detailedHeight: CGFloat = 48
    /// A helper's row under its parent: one small line, in either layout.
    static let helperHeight: CGFloat = 24
    /// A provider group's header under a thread: one line, the same height as the
    /// helper rows it sits among, so the connector's pitch does not change.
    static let headGroupHeight: CGFloat = helperHeight
    /// A settled thread's row: one small grey line, in either layout.
    static let settledHeight: CGFloat = 24
    /// The step between a project's last open thread and its settled ones.
    static let settledGap: CGFloat = 4
    /// Where the check sits: at the front of a settled row, and beside the ellipsis at the
    /// trailing end of an open one. The settled title starts past the check.
    static let settledCheckInset: CGFloat = 6
    static let openCheckInset: CGFloat = 26
    /// Where the fold button sits on a thread with helpers: past the ellipsis and the check
    /// (or the archive button) at the trailing end.
    static let foldInset: CGFloat = 46
    static let settledTitleInset: CGFloat = 22
    /// The connector's column: the dotted line runs down it, under the parent's badge.
    static let connectorWidth: CGFloat = 28
    static let connectorLineX: CGFloat = 18
    /// A head's mark is the size of the project icon that leads a thread title, so one
    /// mark size reads down the whole sidebar.
    static let headGlyphSize: CGFloat = 14
    /// A head glyph plus the gap a card row keeps at its tightest.
    static let headGlyphPitch: CGFloat = 22
    /// The room a glyph's outcome badge takes past its frame: HydraGlyph rides the disc
    /// `0.3 × its diameter` out, a shade under 3 pt at this glyph size. A card row keeps
    /// it clear on its trailing side, so a badge never eats the card's own padding.
    static let headBadgeOverhang: CGFloat = 3
    /// Between a head card's glyph rows, and the card's own padding all round.
    static let headRowGap: CGFloat = 6
    static let headCardPadding: CGFloat = 6
    /// A head card's height for `rows` rows of glyphs: the rows, the gaps between them
    /// and the padding. The card reports its own height as it lays out; this stands in
    /// until the first measurement lands.
    static func headCardHeight(rows: Int) -> CGFloat {
        let rows = max(1, rows)
        return 2 * headCardPadding + CGFloat(rows) * headGlyphSize + CGFloat(rows - 1) * headRowGap
    }
    /// A thread in thread mode has a slightly taller row than a plain helper row.
    static let headRowHeight: CGFloat = 28
    /// Additional horizontal step per deeper fork nesting level (under a head or another fork).
    static let forkIndentStep: CGFloat = 22
}

/// A helper under the thread it was spawned from: one small line, joined to its parent by a
/// dotted connector that runs down the rows and ends at the last. The connector folds the
/// helpers away; the folded line (HelperStubRow) unfolds them.
private struct SidebarHelperRow: View, Equatable {
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// The helper as the list last built it; `thread` below is the live record.
    let snapshot: ChatThread
    /// The row reads its own thread through the model's per-thread cell, so a change to it
    /// re-renders this row alone and a change to any other thread does not reach it. The
    /// snapshot is the fallback for a thread that has just been deleted.
    private var thread: ChatThread { model.thread(snapshot.id) ?? snapshot }
    /// The last helper under its parent: the connector ends at this row.
    let isLast: Bool
    /// Carries rename/delete intents out of the AppKit menu without retaining row state.
    /// Held strongly: the box is the list's, not the row's, so holding it pins no row
    /// state, and a weak one could go nil under a menu still on screen.
    let menuRequests: SidebarMenuRequests
    let onFold: () -> Void
    let onRename: () -> Void
    let onDelete: () -> Void

    @State private var isHovering = false
    @State private var isMenuPresented = false
    /// Whether this row is a Hydra head in thread mode: the parent thread has thread mode
    /// enabled and this row is a head helper.
    private var isThreadModeHead: Bool {
        guard let hydra = thread.hydra,
              let parentID = thread.parentThreadID,
              model.isThreadMode(for: parentID) else { return false }
        return true
    }
    /// Whether the parent thread still has helpers shown (not collapsed).
    private var parentShowsHelpers: Bool {
        guard let parentID = thread.parentThreadID else { return true }
        return !(model.thread(parentID)?.foldsHelpers ?? false)
    }

    nonisolated static func == (lhs: SidebarHelperRow, rhs: SidebarHelperRow) -> Bool {
        lhs.snapshot.id == rhs.snapshot.id
            && lhs.snapshot.title == rhs.snapshot.title
            && lhs.snapshot.updatedAt == rhs.snapshot.updatedAt
            && lhs.snapshot.isPinned == rhs.snapshot.isPinned
            && lhs.snapshot.isSettled == rhs.snapshot.isSettled
            && lhs.snapshot.hydra?.status == rhs.snapshot.hydra?.status
            && lhs.snapshot.hydra?.persona == rhs.snapshot.hydra?.persona
            && lhs.snapshot.hydra?.task == rhs.snapshot.hydra?.task
            && lhs.isLast == rhs.isLast
    }

    var body: some View {
        // Through the thread's own cell: a selection change re-renders the two rows it
        // touches, not every row in the list.
        let isSelected = model.isSelected(thread.id)
        let showsActions = isHovering || isMenuPresented
        // A helper goes out of sight the moment its parent's ghost takes off, so it never
        // lingers under the rows closing up.
        let isHidden = RowGlideAnimator.shared.isHiding(thread.parentThreadID ?? thread.id)
        let runtime = model.existingRuntime(for: thread.id)
        let needsInput = !(runtime?.approvals.isEmpty ?? true) || !(runtime?.questions.isEmpty ?? true)
        let helperIsRunning = thread.hydra?.status == .running
            || runtime?.isRunning == true
            || runtime?.isHydraMerging == true
            || !(runtime?.backgroundTasks.isEmpty ?? true)
        let shape = RoundedRectangle(cornerRadius: Chrome.rowCornerRadius, style: .continuous)
        HStack(spacing: 0) {
            HelperConnector(endsHere: isLast, action: onFold)
                .frame(width: ThreadRowMetrics.connectorWidth, height: isThreadModeHead ? ThreadRowMetrics.headRowHeight : ThreadRowMetrics.helperHeight)
                .accessibilityHidden(true)
            Button {
                model.selectedThreadID = thread.id
            } label: {
                if isThreadModeHead {
                    threadModeHeadContent(isSelected: isSelected, showsActions: showsActions, shape: shape)
                } else {
                    legacyHelperContent(isSelected: isSelected, showsActions: showsActions, shape: shape)
                }
            }
            .buttonStyle(.plain)
            .overlay(alignment: .trailing) {
                Group {
                    if showsActions {
                        RowActionsButton(actions: makeActions(), isPresented: $isMenuPresented)
                    } else {
                        ActivityStatus(thread: thread)
                    }
                }
                .padding(.trailing, 6)
            }
            .onHover { hovering in
                withAnimation(SidebarMotion.hover(reduceMotion: reduceMotion)) { isHovering = hovering }
                if hovering { model.warmDocuments([thread.id]) }
            }
            // Snapshots only: the menu builder must not capture the row, so the AppKit menu
            // it builds cannot pin the row's state storage (and its responder with it).
            .contextMenu { [thread, model, menuRequests] in
                let threadSnapshot = thread
                let modelSnapshot = model
                let requestsSnapshot = menuRequests
                let settleFirstSnapshot = !threadSnapshot.isHelper && modelSnapshot.settings.threadFinishAction == .settle
                RowActionMenuButtons(actions: ThreadActions.makeContextMenu(
                    model: modelSnapshot,
                    thread: threadSnapshot,
                    settleFirst: settleFirstSnapshot,
                    requests: requestsSnapshot,
                    itemID: threadSnapshot.sidebarItemID
                ))
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text(SidebarAccessibility.helperLabel(thread: thread)))
            .accessibilityValue(Text(SidebarAccessibility.helperValue(
                hydraStatus: thread.hydra?.status,
                needsInput: needsInput,
                isRunning: helperIsRunning,
                hasUnread: thread.hasUnread
            )))
            .accessibilityAddTraits(SidebarAccessibility.rowTraits(isSelected: isSelected))
            .accessibilityAction { model.selectedThreadID = thread.id }
            .accessibilityActions {
                Button("Rename") { onRename() }
                Button("Delete") { onDelete() }
                Button("Fork") {
                    withAnimation(SidebarMotion.slide(reduceMotion: reduceMotion)) { _ = model.fork(thread.id) }
                }
                Button("Archive") {
                    withAnimation(SidebarMotion.slide(reduceMotion: reduceMotion)) { model.archive(thread.id) }
                }
            }
        }
        .opacity(isHidden ? 0 : 1)
    }

    /// The original one-line helper row, used for plain helpers and for heads outside
    /// thread mode. Kept as its own function so the thread-mode head path reads cleanly
    /// alongside it.
    @ViewBuilder
    private func legacyHelperContent(isSelected: Bool, showsActions: Bool, shape: RoundedRectangle) -> some View {
        HStack(spacing: 6) {
            // A head keeps its glyph, so the team reads at a glance under its lead,
            // at the same size the card draws it.
            if let head = thread.hydra {
                HydraGlyph(persona: head.persona, size: ThreadRowMetrics.headGlyphSize, status: head.status)
            }
            Text(verbatim: thread.title)
                .font(.system(size: 12, weight: isSelected || thread.hasUnread ? .medium : .regular))
                .foregroundStyle(Chrome.primaryText.opacity(isSelected ? 0.96 : 0.8))
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: 4)
        }
        .padding(.leading, 6)
        .padding(.trailing, Chrome.rowHorizontalPadding + (showsActions ? 26 : 18))
        .frame(height: ThreadRowMetrics.helperHeight)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background {
            shape
                .fill(isSelected ? Chrome.overlay(0.12) : (isHovering ? Chrome.overlay(0.06) : Color.clear))
                .animation(SidebarMotion.hover(reduceMotion: reduceMotion), value: isSelected)
        }
        .contentShape(shape)
    }

    /// The thread-mode head row: a two-line card showing the head's task with an
    /// animated working indicator while it runs. The persona's colour tints the
    /// running pill, and the task rotates the working word on a steady tick.
    @ViewBuilder
    private func threadModeHeadContent(isSelected: Bool, showsActions: Bool, shape: RoundedRectangle) -> some View {
        let hydra = thread.hydra
        let isRunning = hydra?.status == .running
        let isFinished = hydra.map { $0.status == .completed || $0.status == .failed || $0.status == .stopped } ?? false
        ThreadModeHeadRow(
            head: thread,
            hydra: hydra,
            isRunning: isRunning,
            isFinished: isFinished,
            isSelected: isSelected,
            showsActions: showsActions,
            isHovering: isHovering,
            shape: shape
        )
        .padding(.leading, 2)
        .padding(.trailing, Chrome.rowHorizontalPadding + (showsActions ? 26 : 0))
        .frame(height: ThreadRowMetrics.headRowHeight)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background {
            shape
                .fill(isSelected ? Chrome.overlay(0.12) : (isHovering ? Chrome.overlay(0.06) : Color.clear))
                .animation(SidebarMotion.hover(reduceMotion: reduceMotion), value: isSelected)
        }
        .contentShape(shape)
    }

    /// The ellipsis popover's items. Kept on the instance: a popover is not an AppKit menu.
    private func makeActions() -> [RowAction] {
        ThreadActions.make(model: model, thread: thread, onRename: onRename, onDelete: onDelete)
    }
}

/// A Hydra head rendered as a child thread under its parent. The row carries
/// the persona glyph on the left (with its own built-in breath ring while the
/// head is running), the head's task as a single line, the rotating working
/// word as the second line, and the same segmented "Scheming..." spinner the
/// chat uses for a still-working assistant on the right. When the head has
/// finished the spinner freezes, the rotating word becomes a status label and
/// the row mutes.
///
/// Reads the head's running word off a shared 1 s ticker managed via `.task(id: isRunning)`
/// so leaving the row or finishing the head tears down its subscription automatically.
private struct ThreadModeHeadRow: View {
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let head: ChatThread
    let hydra: HydraHeadInfo?
    let isRunning: Bool
    let isFinished: Bool
    let isSelected: Bool
    let showsActions: Bool
    let isHovering: Bool
    let shape: RoundedRectangle

    private var workingWord: String {
        let started = hydra?.startedAt ?? head.createdAt
        let elapsedSeconds = isRunning ? Int64(max(0, SidebarWorkingTicker.shared.now.timeIntervalSince(started))) : 0
        let seed = WorkingWords.seed(head.id.uuidString)
        return WorkingWords.word(seed: seed, elapsedSeconds: elapsedSeconds)
    }

    /// The status line under the task: the working word while running, a
    /// completed/failed label once the head has stopped. Stays a single short
    /// string so the row never wraps.
    private var statusText: String {
        if isRunning { return workingWord }
        guard let hydra else { return "" }
        switch hydra.status {
        case .completed: return "Done"
        case .failed:    return "Failed"
        case .stopped:   return "Stopped"
        case .running:   return workingWord
        }
    }

    var body: some View {
        HStack(spacing: 6) {
            // The persona glyph: the existing view already wraps the running
            // head in a breath ring and stamps a small status badge on the
            // corner when the head has finished.
            HydraGlyph(
                persona: hydra?.persona ?? HydraRoster.personas[0],
                size: 16,
                isRunning: isRunning,
                status: hydra?.status
            )
            .padding(.leading, 2)

            VStack(alignment: .leading, spacing: 0) {
                // The head's task as a single line.
                Text(verbatim: head.title)
                    .font(.system(size: 11, weight: isSelected ? .medium : .regular))
                    .foregroundStyle(Chrome.primaryText.opacity(isSelected ? 0.95 : 0.82))
                    .lineLimit(1)
                    .truncationMode(.tail)
                // The working word / status line. A working head shows the
                // rotating word; a finished head shows a single label.
                // The id() forces a clean crossfade when the word changes.
                Text(verbatim: statusText)
                    .font(.system(size: 9, weight: .medium))
                    .foregroundStyle(Chrome.secondaryText.opacity(isFinished ? 0.55 : 0.85))
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .id(statusText)
                    .transition(reduceMotion ? .opacity : .opacity.combined(with: .move(edge: .top)))
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            // The animated working indicator: the same segmented spinner the
            // chat uses while an assistant is thinking. Running heads get the
            // animated mini spinner; finished heads get a still frame.
            if isRunning {
                MiniSpinner(cellSize: 2.4)
                    .help(workingWord)
            } else if isFinished {
                MiniSpinner(cellSize: 2.4, isStill: true)
                    .opacity(0.35)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .task(id: isRunning) {
            guard isRunning else { return }
            let token = SidebarWorkingTicker.shared.acquire()
            defer { SidebarWorkingTicker.shared.release(token) }
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(60))
            }
        }
        .animation(SidebarMotion.hover(reduceMotion: reduceMotion), value: isFinished)
    }
}

private struct HeadCardsRow: View {
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let parentSnapshot: ChatThread
    let headSnapshots: [ChatThread]
    var endsConnector: Bool = true
    let menuRequests: SidebarMenuRequests
    let onFold: () -> Void

    @State private var width: CGFloat = 0
    @State private var hoveredID: UUID?
    /// The card shows the first twelve faces and keeps the rest behind the chevron: a
    /// long-running chat's team must not push the card half the sidebar tall.
    @State private var showsAllHeads = false

    var body: some View {
        let heads = SidebarView.orderedHeads(headSnapshots.map { model.thread($0.id) ?? $0 })
        let capped = heads.count > 12
        let visible = showsAllHeads ? heads : Array(heads.prefix(12))
        // The glyphs' room: the row's width less the connector's column and the card's
        // own padding, which is the same on both sides, less the room the last mark's
        // badge needs. The last glyph of a row needs its own 14 pt, not a whole 22 pt
        // pitch, so seven glyphs (7 x 14 + 6 x 8 = 146) and the badge's 3 pt fit the
        // 170 pt the card has at the sidebar's 210 pt minimum. Seven to a row until
        // the row has been measured.
        let cardInner = width - ThreadRowMetrics.connectorWidth - 2 * ThreadRowMetrics.headCardPadding
        let usable = cardInner - ThreadRowMetrics.headBadgeOverhang
        let perRow = width == 0 ? 7 : max(1, Int((usable + ThreadRowMetrics.headGlyphPitch - ThreadRowMetrics.headGlyphSize) / ThreadRowMetrics.headGlyphPitch))
        // The marks share the card's inner width: a row stretches its gaps past the
        // tightest one until the last mark's badge sits on the card's padding, so the
        // room left of the first mark and right of the last one come out the same. A
        // short last row keeps the step of the rows above it.
        let tightGap = ThreadRowMetrics.headGlyphPitch - ThreadRowMetrics.headGlyphSize
        let rowGap = perRow > 1 && width > 0
            ? max(tightGap, (usable - CGFloat(perRow) * ThreadRowMetrics.headGlyphSize) / CGFloat(perRow - 1))
            : tightGap
        let rows = Self.chunk(visible, by: perRow)
        let cardRows = rows.count + (capped ? 1 : 0)
        HStack(spacing: 0) {
            HelperConnector(endsHere: endsConnector, action: onFold)
                .frame(
                    width: ThreadRowMetrics.connectorWidth,
                    height: ThreadRowMetrics.headCardHeight(rows: cardRows)
                )
            VStack(alignment: .leading, spacing: ThreadRowMetrics.headRowGap) {
                ForEach(rows, id: \.first?.id) { row in
                    HStack(spacing: rowGap) {
                        ForEach(row, id: \.id) { head in
                            if let info = head.hydra {
                                Button {
                                    model.selectedThreadID = head.id
                                } label: {
                                    HydraGlyph(persona: info.persona, size: ThreadRowMetrics.headGlyphSize, isRunning: info.status == .running, status: info.status)
                                        .background {
                                            if model.isSelected(head.id) {
                                                Circle().fill(Chrome.overlay(0.14)).padding(-3)
                                            }
                                        }
                                }
                                .buttonStyle(.plain)
                                .scaleEffect(hoveredID == head.id && !reduceMotion ? 1.18 : 1)
                                .animation(SidebarMotion.hover(reduceMotion: reduceMotion), value: hoveredID == head.id)
                                .onHover { hovering in
                                    withAnimation(SidebarMotion.hover(reduceMotion: reduceMotion)) { hoveredID = hovering ? head.id : (hoveredID == head.id ? nil : hoveredID) }
                                    if hovering { model.warmDocuments([head.id]) }
                                }
                                .help("\(info.persona.name) · \(info.task)")
                                // Snapshots only: the menu builder must not capture the row, so the AppKit menu
                                // it builds cannot pin the row's state storage (and its responder with it).
                                .contextMenu { [head, model, menuRequests] in
                                    let threadSnapshot = head
                                    let modelSnapshot = model
                                    let requestsSnapshot = menuRequests
                                    RowActionMenuButtons(actions: ThreadActions.makeContextMenu(
                                        model: modelSnapshot,
                                        thread: threadSnapshot,
                                        settleFirst: false,
                                        requests: requestsSnapshot
                                    ))
                                }
                                .accessibilityLabel(Text(SidebarAccessibility.headCardLabel(personaName: info.persona.name, task: info.task)))
                                .accessibilityValue(Text(SidebarAccessibility.headCardValue(status: info.status)))
                                .accessibilityAddTraits(SidebarAccessibility.rowTraits(isSelected: model.isSelected(head.id)))
                                .accessibilityActions {
                                    Button("Fork") {
                                        withAnimation(SidebarMotion.slide(reduceMotion: reduceMotion)) { _ = model.fork(head.id) }
                                    }
                                    Button("Rename") { menuRequests.rename = SidebarMenuRequests.ThreadTarget(thread: head) }
                                    Button("Delete") { menuRequests.delete = SidebarMenuRequests.ThreadTarget(thread: head) }
                                }
                            }
                        }
                    }
                    // The last mark's badge rides past its frame: the row trails it so the
                    // card's padding stays whole on that side.
                    .padding(.trailing, ThreadRowMetrics.headBadgeOverhang)
                }
                if capped {
                    Button {
                        withAnimation(reduceMotion ? nil : .snappy(duration: 0.18)) { showsAllHeads.toggle() }
                    } label: {
                        Image(systemName: showsAllHeads ? "chevron.up" : "chevron.down")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(Chrome.secondaryText)
                            .frame(width: ThreadRowMetrics.headGlyphSize, height: ThreadRowMetrics.headGlyphSize)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help(showsAllHeads ? "Show fewer heads" : "Show all \(heads.count) heads")
                    .accessibilityLabel(Text(showsAllHeads ? "Show fewer heads" : "Show all \(heads.count) heads"))
                    .accessibilityAddTraits(.isButton)
                }
            }
            .padding(ThreadRowMetrics.headCardPadding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .frame(height: ThreadRowMetrics.headCardHeight(rows: cardRows), alignment: .top)
            .background {
                RoundedRectangle(cornerRadius: Chrome.rowCornerRadius, style: .continuous).fill(Chrome.overlay(0.04))
            }
            .clipShape(RoundedRectangle(cornerRadius: Chrome.rowCornerRadius, style: .continuous))
            .animation(reduceMotion ? nil : .snappy(duration: 0.18), value: cardRows)
        }
        .onGeometryChange(for: CGFloat.self, of: { $0.size.width }) { width = $0 }
        // A helper goes out of sight the moment its parent's ghost takes off, so it never
        // lingers under the rows closing up.
        .opacity(RowGlideAnimator.shared.isHiding(parentSnapshot.id) ? 0 : 1)
        .animation(SidebarMotion.slide(reduceMotion: reduceMotion), value: heads.map(\.id))
    }

    /// The heads in rows of `size`, in the order given; the last row takes the rest.
    private static func chunk(_ heads: [ChatThread], by size: Int) -> [[ChatThread]] {
        stride(from: 0, to: heads.count, by: size).map { Array(heads[$0 ..< min($0 + size, heads.count)]) }
    }
}

/// A parent's folded helpers or forks as one small line: the connector's stub, a chevron and
/// their count, with a pulse when any of them is still working. Clicking it unfolds them.
private struct HelperStubRow: View {
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// The parent as the list last built it; `parent` below is the live record.
    let parentSnapshot: ChatThread
    /// Handed in by the list, which groups every child once per pass; the body reads each
    /// one's live record through the model's per-thread cell.
    let helperSnapshots: [ChatThread]
    var depth: Int = 0
    var endsConnector: Bool = true
    var nounOverride: String? = nil
    var hideWithID: UUID? = nil
    let action: () -> Void

    @State private var isHovering = false

    /// The row reads its parent through the model's per-thread cell, so a change to it
    /// re-renders this row alone and a change to any other thread does not reach it. The
    /// snapshot is the fallback for a thread that has just been deleted.
    private var parent: ChatThread { model.thread(parentSnapshot.id) ?? parentSnapshot }

    var body: some View {
        // Each helper's live record, read once per render through its own cell.
        let helpers = helperSnapshots.map { model.thread($0.id) ?? $0 }
        let count = helpers.count
        let working = helpers.contains { helper in
            let runtime = model.existingRuntime(for: helper.id)
            return runtime?.isRunning == true || runtime?.isHydraMerging == true || !(runtime?.backgroundTasks.isEmpty ?? true)
        }
        // A team of heads is called that; forks use "fork"; merges alone stay "helpers".
        let noun = nounOverride ?? (helpers.allSatisfy(\.isHydraHead) ? "head" : "helper")
        // A child row goes out of sight the moment its top-level parent's ghost takes off.
        let isHidden = RowGlideAnimator.shared.isHiding(hideWithID ?? parentSnapshot.id)
        let shape = RoundedRectangle(cornerRadius: Chrome.rowCornerRadius, style: .continuous)
        Button(action: action) {
            HStack(spacing: 0) {
                if depth > 0 {
                    Color.clear.frame(width: CGFloat(depth) * ThreadRowMetrics.forkIndentStep, height: ThreadRowMetrics.helperHeight)
                }
                HelperConnectorShape(endsHere: endsConnector)
                    .stroke(HelperConnector.color(hovering: isHovering), style: HelperConnector.style)
                    .frame(width: ThreadRowMetrics.connectorWidth, height: ThreadRowMetrics.helperHeight)
                HStack(spacing: 5) {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 8, weight: .bold))
                    Text(verbatim: count == 1 ? "1 \(noun)" : "\(count) \(noun)s")
                        .font(.system(size: 11))
                    Spacer(minLength: 4)
                    if working {
                        MiniSpinner(cellSize: 2.4)
                            .padding(.trailing, 4)
                    }
                }
                .foregroundStyle(Chrome.secondaryText.opacity(isHovering ? 1 : 0.85))
                .padding(.leading, 6)
                .padding(.trailing, Chrome.rowHorizontalPadding)
                .frame(height: ThreadRowMetrics.helperHeight)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background {
                    shape.fill(isHovering ? Chrome.overlay(0.06) : Color.clear)
                }
                .contentShape(shape)
            }
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            withAnimation(SidebarMotion.hover(reduceMotion: reduceMotion)) { isHovering = hovering }
        }
        .help(count == 1 ? "Show the \(noun)" : "Show \(count) \(noun)s")
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(count == 1 ? "1 folded \(noun)" : "\(count) folded \(noun)s"))
        .accessibilityValue(Text(working ? "Collapsed, working" : "Collapsed"))
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { action() }
        .accessibilityAction(named: Text("Expand")) { action() }
        .opacity(isHidden ? 0 : 1)
    }
}

/// Nested row for a forked thread shown directly under its source parent or Hydra head.
private struct SidebarForkRow: View, Equatable {
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let snapshot: ChatThread
    private var thread: ChatThread { model.thread(snapshot.id) ?? snapshot }
    let depth: Int
    let isLast: Bool
    let hasSubforks: Bool
    let rootParentID: UUID
    let menuRequests: SidebarMenuRequests
    let onFoldSource: () -> Void
    var onToggleSubforks: (() -> Void)?
    let onRename: () -> Void
    let onDelete: () -> Void

    @State private var isHovering = false
    @State private var isMenuPresented = false

    nonisolated static func == (lhs: SidebarForkRow, rhs: SidebarForkRow) -> Bool {
        lhs.snapshot.id == rhs.snapshot.id
            && lhs.snapshot.title == rhs.snapshot.title
            && lhs.snapshot.updatedAt == rhs.snapshot.updatedAt
            && lhs.snapshot.isPinned == rhs.snapshot.isPinned
            && lhs.snapshot.isSettled == rhs.snapshot.isSettled
            && lhs.snapshot.foldsForks == rhs.snapshot.foldsForks
            && lhs.depth == rhs.depth
            && lhs.isLast == rhs.isLast
            && lhs.hasSubforks == rhs.hasSubforks
    }

    var body: some View {
        let isSelected = model.isSelected(thread.id)
        let showsActions = isHovering || isMenuPresented
        let showsFold = showsActions && onToggleSubforks != nil
        let isHidden = RowGlideAnimator.shared.isHiding(rootParentID)
        let runtime = model.existingRuntime(for: thread.id)
        let needsInput = !(runtime?.approvals.isEmpty ?? true) || !(runtime?.questions.isEmpty ?? true)
        let mergeStage = SidebarThreadRow.mergeStage(of: runtime)
        let isRunning = runtime?.isRunning == true || mergeStage != nil || runtime?.hasWorkingHelpers == true || !(runtime?.backgroundTasks.isEmpty ?? true)
        let shape = RoundedRectangle(cornerRadius: Chrome.rowCornerRadius, style: .continuous)
        HStack(spacing: 0) {
            if depth > 0 {
                Color.clear.frame(width: CGFloat(depth) * ThreadRowMetrics.forkIndentStep, height: ThreadRowMetrics.helperHeight)
            }
            HelperConnector(endsHere: isLast, helpText: "Hide forks", action: onFoldSource)
                .frame(width: ThreadRowMetrics.connectorWidth, height: ThreadRowMetrics.helperHeight)
                .accessibilityHidden(true)
            Button {
                model.selectedThreadID = thread.id
            } label: {
                HStack(spacing: 5) {
                    ProviderIcon(provider: thread.provider, size: 12)
                    Image(systemName: "arrow.triangle.branch")
                        .font(.system(size: 9, weight: .medium))
                        .foregroundStyle(Chrome.secondaryText.opacity(0.8))
                    Text(verbatim: thread.title)
                        .font(.system(size: 12, weight: isSelected || thread.hasUnread ? .medium : .regular))
                        .foregroundStyle(Chrome.primaryText.opacity(isSelected ? 0.96 : 0.85))
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Spacer(minLength: 4)
                }
                .padding(.leading, 6)
                .padding(.trailing, Chrome.rowHorizontalPadding + (showsActions ? (showsFold ? 38 : 20) : 18))
                .frame(height: ThreadRowMetrics.helperHeight)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background {
                    shape
                        .fill(isSelected ? Chrome.overlay(0.12) : (isHovering ? Chrome.overlay(0.06) : Color.clear))
                        .animation(SidebarMotion.hover(reduceMotion: reduceMotion), value: isSelected)
                }
                .contentShape(shape)
            }
            .buttonStyle(.plain)
            .overlay(alignment: .trailing) {
                HStack(spacing: 2) {
                    if showsFold, let onToggleSubforks {
                        let folded = thread.foldsForks
                        Button(action: onToggleSubforks) {
                            RowAccessoryIcon("chevron.right")
                                .rotationEffect(SidebarMotion.chevronAngle(collapsed: folded))
                                .animation(SidebarMotion.slide(reduceMotion: reduceMotion), value: folded)
                        }
                        .buttonStyle(.plain)
                        .help(folded ? "Show forks" : "Hide forks")
                        .accessibilityLabel(Text(folded ? "Show forks" : "Hide forks"))
                    }
                    if showsActions {
                        RowActionsButton(actions: ThreadActions.make(model: model, thread: thread, requests: menuRequests, onRename: onRename, onDelete: onDelete), isPresented: $isMenuPresented)
                    } else {
                        ActivityStatus(thread: thread)
                    }
                }
                .padding(.trailing, 6)
            }
            .onHover { hovering in
                withAnimation(SidebarMotion.hover(reduceMotion: reduceMotion)) { isHovering = hovering }
                if hovering { model.warmDocuments([thread.id]) }
            }
            .contextMenu { [thread, model, menuRequests] in
                let threadSnapshot = thread
                let modelSnapshot = model
                let requestsSnapshot = menuRequests
                let settleFirstSnapshot = modelSnapshot.settings.threadFinishAction == .settle
                RowActionMenuButtons(actions: ThreadActions.makeContextMenu(
                    model: modelSnapshot,
                    thread: threadSnapshot,
                    settleFirst: settleFirstSnapshot,
                    requests: requestsSnapshot,
                    itemID: threadSnapshot.sidebarItemID
                ))
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text(SidebarAccessibility.forkLabel(thread: thread)))
            .accessibilityValue(Text(SidebarAccessibility.forkValue(
                thread: thread,
                needsInput: needsInput,
                isRunning: isRunning,
                mergeStage: mergeStage,
                hasSubforks: onToggleSubforks != nil
            )))
            .accessibilityAddTraits(SidebarAccessibility.rowTraits(isSelected: isSelected))
            .accessibilityAction { model.selectedThreadID = thread.id }
            .accessibilityActions {
                if let onToggleSubforks {
                    Button(SidebarAccessibility.foldActionTitle(collapsed: thread.foldsForks)) { onToggleSubforks() }
                }
                Button("Rename") { onRename() }
                Button("Delete") { onDelete() }
                Button("Fork") {
                    withAnimation(SidebarMotion.slide(reduceMotion: reduceMotion)) { _ = model.fork(thread.id) }
                }
                if !thread.isHelper, !thread.isSettled {
                    Button(thread.isPinned ? "Unpin" : "Pin") {
                        withAnimation(SidebarMotion.slide(reduceMotion: reduceMotion)) {
                            model.updateThread(thread.id) { $0.isPinned.toggle() }
                        }
                    }
                    ForEach(SidebarAccessibility.moveToGroupTargets(for: thread, groups: model.orderedSidebarGroups), id: \.group.id) { target in
                        Button(target.actionTitle) {
                            withAnimation(SidebarMotion.slide(reduceMotion: reduceMotion)) {
                                _ = model.moveThread(thread.id, toSidebarGroup: target.group.id)
                            }
                        }
                    }
                    Button("Move to group: New group") { menuRequests.newGroupForThreadID = thread.id }
                    if thread.groupID != nil {
                        Button("Remove from group") {
                            withAnimation(SidebarMotion.slide(reduceMotion: reduceMotion)) {
                                _ = model.moveThread(thread.id, toSidebarGroup: nil)
                            }
                        }
                    }
                }
                if !thread.isHelper {
                    Button(thread.isSettled ? "Reopen" : "Settle") {
                        withAnimation(SidebarMotion.slide(reduceMotion: reduceMotion)) {
                            if thread.isSettled { model.reopen(thread.id) } else { model.settle(thread.id) }
                        }
                    }
                }
                Button("Archive") {
                    withAnimation(SidebarMotion.slide(reduceMotion: reduceMotion)) { model.archive(thread.id) }
                }
            }
        }
        .opacity(isHidden ? 0 : 1)
    }
}

/// A helper row or the folded line under a thread being dragged moves with it, lifted the
/// same way, so the thread and its helpers travel as one block.
private struct RidesWithDraggedParent: ViewModifier {
    let parentID: UUID?
    let drag: RowDrag<UUID>

    func body(content: Content) -> some View {
        let rides = parentID != nil && drag.id == parentID
        content
            .offset(y: rides ? drag.visualOffset : 0)
            .zIndex(rides ? 1 : 0)
    }
}

/// The dotted connector beside a helper or fork row: down from the row above, and a tick to
/// the row. Where the children end it stops at the tick. The whole column folds them away.
private struct HelperConnector: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let endsHere: Bool
    var helpText: String = "Hide helpers"
    let action: () -> Void

    @State private var isHovering = false

    static let style = StrokeStyle(lineWidth: 1, lineCap: .round, dash: [0.1, 3.6])

    static func color(hovering: Bool) -> Color {
        Chrome.secondaryText.opacity(hovering ? 0.9 : 0.45)
    }

    var body: some View {
        Button(action: action) {
            HelperConnectorShape(endsHere: endsHere)
                .stroke(Self.color(hovering: isHovering), style: Self.style)
                .animation(SidebarMotion.hover(reduceMotion: reduceMotion), value: isHovering)
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .onHover { isHovering = $0 }
        .help(helpText)
        .accessibilityLabel(Text(helpText))
    }
}

private struct HelperConnectorShape: Shape {
    let endsHere: Bool

    func path(in rect: CGRect) -> Path {
        var path = Path()
        let x = ThreadRowMetrics.connectorLineX
        let midY = rect.midY
        path.move(to: CGPoint(x: x, y: rect.minY))
        path.addLine(to: CGPoint(x: x, y: endsHere ? midY : rect.maxY))
        path.move(to: CGPoint(x: x, y: midY))
        path.addLine(to: CGPoint(x: rect.maxX - 2, y: midY))
        return path
    }
}

/// A thread in either sidebar layout. In the project layout it is one line with the thread's badge; in
/// the activity layout the project it belongs to shows underneath. It is the same row in both, so
/// switching layouts animates its height and contents rather than swapping one row for another.
/// Settled, it is one small grey line with a green check at the front in either layout: a row of its
/// own that the open row's ghost glides down to (see RowGlideAnimator).
private struct SidebarThreadRow: View, Equatable {
    @Environment(AppModel.self) private var model
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// The thread as the list last built it; `thread` below is the live record.
    let snapshot: ChatThread
    /// The row reads its own thread through the model's per-thread cell, so a change to it
    /// re-renders this row alone and a change to any other thread does not reach it. The
    /// snapshot is the fallback for a thread that has just been deleted.
    private var thread: ChatThread { model.thread(snapshot.id) ?? snapshot }
    /// The project shown under the title in the activity layout; nil in the project layout.
    let projectName: String?
    /// The project's mark: the folder or the picked emoji or symbol. In the icon style it
    /// holds the slot in front of the title; in the project-name style it leads the title
    /// once a mark has been picked, and the project line below drops.
    let projectIcon: ProjectIcon?
    let peers: [UUID]?
    let movesInActivity: Bool
    /// Carries rename/delete intents out of the AppKit menu without retaining row state.
    /// Held strongly: the box is the list's, not the row's, so holding it pins no row
    /// state, and a weak one could go nil under a menu still on screen.
    let menuRequests: SidebarMenuRequests
    var isAutoPinned = false
    /// Lifted and following the pointer in a reorder.
    var isDragged = false
    /// The list's frame in the window, for the glide; nil where no glide can show.
    var listFrame: FrameHolder?
    var hasHelpers = false
    var hasForks = false
    /// Folds the helpers/forks under this thread away or brings them back; nil when it has none.
    var onToggleFold: (() -> Void)?
    let onRename: () -> Void
    let onDelete: () -> Void

    @State private var isHovering = false
    @State private var isMenuPresented = false
    /// The check was just clicked: it pops green as the row takes off.
    @State private var isSettling = false
    @State private var windowFrame = FrameHolder()

    var body: some View {
        // Through the thread's own cell (see `AppModel.isSelected`): a selection change
        // re-renders the row that lost it and the row that gained it, no other. The
        // runtime read below is this thread's alone; `existingRuntime` observes nothing
        // of the model, and the runtime's fields are observed per runtime.
        let isSelected = model.isSelected(thread.id)
        let isSettled = thread.isSettled
        let isDetailed = projectName != nil && !isSettled
        let showsActions = (isHovering || isMenuPresented) && !isDragged
        let showsFold = showsActions && onToggleFold != nil
        let settles = model.settings.threadFinishAction == .settle
        // The check shows at the trailing end while the thread is open (beside the ellipsis,
        // on hover) and sits at the front once it has settled.
        let showsCheck = isSettled || (settles && (showsActions || isSettling))
        // While the row's ghost is in the air the row itself stays out of sight, and shows
        // again just as the ghost lands on it.
        let isHidden = RowGlideAnimator.shared.isHiding(thread.id)
        // Read here, in the body, so the row follows the merge as it moves from stage to stage.
        let runtime = model.existingRuntime(for: thread.id)
        let needsInput = !(runtime?.approvals.isEmpty ?? true) || !(runtime?.questions.isEmpty ?? true)
        let mergeStage = Self.mergeStage(of: runtime)
        let isRunning = runtime?.isRunning == true || mergeStage != nil || runtime?.hasWorkingHelpers == true || !(runtime?.backgroundTasks.isEmpty ?? true)
        let childrenCollapsed = (!hasHelpers || thread.foldsHelpers) && (!hasForks || thread.foldsForks)
        let moveTargets = peers.map { SidebarAccessibility.moveTargets(for: thread.id, among: $0) } ?? (up: nil, down: nil)
        let showAutoPin = isAutoPinned && !thread.isPinned && !isSettled
        let badgeShowsAutoPin = !isDetailed && projectIcon == nil && !needsInput && !isRunning
        let showsInlineAutoPin = showAutoPin && !badgeShowsAutoPin
        let shape = RoundedRectangle(cornerRadius: Chrome.rowCornerRadius, style: .continuous)
        Button {
            model.selectedThreadID = thread.id
        } label: {
            ThreadRowFace(
                thread: thread,
                projectName: projectName,
                projectIcon: projectIcon,
                isSelected: isSelected,
                trailingClearance: Self.trailingClearance(isSettled: isSettled, isDetailed: isDetailed, showsActions: showsActions || isSettling, showsFold: showsFold),
                mergeStage: mergeStage,
                showsInlineAutoPin: showsInlineAutoPin
            ) {
                ThreadBadge(thread: thread, isAutoPinned: showAutoPin)
            }
            .background {
                // Only the fill animates with selection; the row's place is never animated from here.
                let baseFill: Color = if thread.isPinned && !isSelected {
                    Chrome.danger.opacity(0.10)
                } else if showAutoPin && !isSelected {
                    Chrome.accent.opacity(0.08)
                } else {
                    Chrome.overlay(Self.fill(isSelected: isSelected, isHovering: isHovering))
                }
                shape
                    .fill(baseFill)
                    .animation(SidebarMotion.hover(reduceMotion: reduceMotion), value: isSelected)
            }
            .overlay {
                if thread.isPinned && isSelected {
                    shape.fill(Chrome.danger.opacity(0.06))
                } else if showAutoPin && isSelected {
                    shape.fill(Chrome.accent.opacity(0.05))
                }
            }
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .overlay(alignment: isSettled ? .leading : .trailing) {
            if showsCheck {
                SettleCheck(isSettled: isSettled, isPopping: isSettling) {
                    if isSettled { reopen() } else { settle() }
                }
                .padding(.leading, isSettled ? ThreadRowMetrics.settledCheckInset : 0)
                .padding(.trailing, isSettled ? 0 : ThreadRowMetrics.openCheckInset)
            }
        }
        .overlay(alignment: .trailing) {
            Group {
                if showsActions {
                    HStack(spacing: 0) {
                        if !settles, !isSettled {
                            Button {
                                archiveWithGenie()
                            } label: {
                                RowAccessoryIcon("archivebox")
                            }
                            .buttonStyle(.plain)
                            .help("Archive thread")
                        }
                        RowActionsButton(actions: makeActions(), isPresented: $isMenuPresented)
                    }
                } else if isDetailed || isSettled {
                    ActivityStatus(thread: thread)
                } else if projectIcon != nil {
                    // The project's mark holds the badge's place at the front in the compact
                    // layout, so the thread's own state reads at the back, beside the time.
                    HStack(spacing: 6) {
                        ActivityStatus(thread: thread)
                        RelativeTimeLabel(date: thread.updatedAt)
                    }
                } else {
                    RelativeTimeLabel(date: thread.updatedAt)
                }
            }
            .padding(.trailing, 6)
        }
        // The helpers or forks under the thread fold away and come back from here, as they do from
        // the connector beside them. The button sits before the check (or the archive) and the ellipsis.
        .overlay(alignment: .trailing) {
            if showsFold, let onToggleFold {
                let folded = (!hasHelpers || thread.foldsHelpers) && (!hasForks || thread.foldsForks)
                Button(action: onToggleFold) {
                    RowAccessoryIcon("chevron.right")
                        .rotationEffect(SidebarMotion.chevronAngle(collapsed: folded))
                        .animation(SidebarMotion.slide(reduceMotion: reduceMotion), value: folded)
                }
                .buttonStyle(.plain)
                .padding(.trailing, ThreadRowMetrics.foldInset)
                .help(folded ? "Show nested threads" : "Hide nested threads")
                .accessibilityLabel(Text(folded ? "Show nested threads" : "Hide nested threads"))
            }
        }
        .onHover { hovering in
            withAnimation(SidebarMotion.hover(reduceMotion: reduceMotion)) { isHovering = hovering }
            // The pointer resting on a row usually means a click is coming: decode its history now.
            if hovering { model.warmDocuments([thread.id]) }
        }
        .onGeometryChange(for: CGRect.self, of: Self.windowFrame) { frame in
            // Scrolling moves every row every frame: the frame is tracked only while a
            // settle or reopen can need it — while this row is dragged, under the pointer
            // (a settle starts from the row under it), or while a glide is in the air (the
            // arriving row reports where the ghost lands). `glides` is read in the event
            // closure, not the body, so it observes nothing.
            guard isDragged || isHovering || !RowGlideAnimator.shared.glides.isEmpty else { return }
            windowFrame.note(frame)
            // A row that has just arrived where a ghost of it is headed tells the ghost where to land.
            RowGlideAnimator.shared.land(threadID: thread.id, settled: snapshot.isSettled, at: frame)
        }
        .opacity(isHidden ? 0 : 1)
        // Hiding is instant, since the ghost takes over the row's frame in the same pass;
        // showing eases in over the 0.12 s handover window in which the ghost still covers
        // the row (see `RowGlideAnimator`).
        .animation(isHidden || reduceMotion ? nil : .easeOut(duration: 0.12), value: isHidden)
        // Lifted: a touch larger with a shadow, over an opaque fill so the rows sliding
        // underneath never show through. The queue's rows lift the same way.
        .background {
            if isDragged {
                shape
                    .fill(Chrome.overlay(0.12))
                    .shadow(color: .black.opacity(0.28), radius: 10, y: 4)
            }
        }
        .scaleEffect(isDragged && !reduceMotion ? 1.02 : 1)
        .animation(SidebarMotion.dragRelease(reduceMotion: reduceMotion), value: isDragged)
        // Snapshots only: the menu builder must not capture the row (its frames, its settle
        // handlers), so the AppKit menu it builds cannot pin row state after dismiss. Settle
        // and reopen go through finishRequest, which the row takes up with its glide below.
        .contextMenu { [thread, model, menuRequests] in
            let threadSnapshot = thread
            let modelSnapshot = model
            let requestsSnapshot = menuRequests
            let settleFirstSnapshot = !threadSnapshot.isHelper && modelSnapshot.settings.threadFinishAction == .settle
            RowActionMenuButtons(actions: ThreadActions.makeContextMenu(
                model: modelSnapshot,
                thread: threadSnapshot,
                settleFirst: settleFirstSnapshot,
                requests: requestsSnapshot,
                itemID: threadSnapshot.sidebarItemID
            ))
        }
        // A settle or reopen asked for from the menu, the shortcut or the palette lands here,
        // so it looks the same as a click on the check.
        .onChange(of: model.finishRequest) { _, request in
            guard let request, request.threadID == thread.id, request.reopens == isSettled else { return }
            model.finishRequest = nil
            if request.reopens { reopen() } else { settle() }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(SidebarAccessibility.threadLabel(thread: thread, projectName: projectName)))
        .accessibilityValue(Text(SidebarAccessibility.threadValue(
            thread: thread,
            isAutoPinned: showAutoPin,
            needsInput: needsInput,
            isRunning: isRunning,
            mergeStage: mergeStage,
            hasChildren: hasHelpers || hasForks,
            childrenCollapsed: childrenCollapsed
        )))
        .accessibilityAddTraits(SidebarAccessibility.rowTraits(isSelected: isSelected))
        .accessibilityAction { model.selectedThreadID = thread.id }
        .accessibilityActions {
            if let onToggleFold {
                Button(SidebarAccessibility.foldActionTitle(collapsed: childrenCollapsed)) { onToggleFold() }
            }
            Button("Rename") { onRename() }
            Button("Delete") { onDelete() }
            Button("Fork") {
                withAnimation(SidebarMotion.slide(reduceMotion: reduceMotion)) { _ = model.fork(thread.id) }
            }
            if !thread.isHelper, !thread.isSettled {
                Button(thread.isPinned ? "Unpin" : "Pin") {
                    withAnimation(SidebarMotion.slide(reduceMotion: reduceMotion)) {
                        model.updateThread(thread.id) { $0.isPinned.toggle() }
                    }
                }
                ForEach(SidebarAccessibility.moveToGroupTargets(for: thread, groups: model.orderedSidebarGroups), id: \.group.id) { target in
                    Button(target.actionTitle) {
                        withAnimation(SidebarMotion.slide(reduceMotion: reduceMotion)) {
                            _ = model.moveThread(thread.id, toSidebarGroup: target.group.id)
                        }
                    }
                }
                Button("Move to group: New group") { menuRequests.newGroupForThreadID = thread.id }
                if thread.groupID != nil {
                    Button("Remove from group") {
                        withAnimation(SidebarMotion.slide(reduceMotion: reduceMotion)) {
                            _ = model.moveThread(thread.id, toSidebarGroup: nil)
                        }
                    }
                }
                if let upTarget = moveTargets.up {
                    Button("Move up") { performAccessibilityMove(to: upTarget, placeAfter: false) }
                }
                if let downTarget = moveTargets.down {
                    Button("Move down") { performAccessibilityMove(to: downTarget, placeAfter: true) }
                }
            }
            if !thread.isHelper {
                Button(isSettled ? "Reopen" : "Settle") {
                    if isSettled { reopen() } else { settle() }
                }
            }
            Button("Archive") { archiveWithGenie() }
        }
    }

    private func performAccessibilityMove(to targetID: UUID, placeAfter: Bool) {
        withAnimation(SidebarMotion.slide(reduceMotion: reduceMotion)) {
            if movesInActivity, let peers {
                _ = model.moveInActivity(thread.id, to: targetID, placeAfter: placeAfter, among: peers)
            } else {
                let mode = model.settings.sidebarAutoPinMode
                let now = mode == .runningOrRecent ? MinuteClock.shared.now : .distantPast
                let autoPinnedIDs = SidebarAutoPin.autoPinnedIDs(
                    threads: model.threads,
                    isRuntimeRunning: {
                        guard let runtime = model.existingRuntime(for: $0) else { return false }
                        return runtime.isRunning || runtime.isHydraMerging || runtime.hasWorkingHelpers || !runtime.backgroundTasks.isEmpty
                    },
                    mode: mode,
                    windowMinutes: model.settings.sidebarAutoPinWindowMinutes,
                    now: now
                )
                _ = model.moveThread(thread.id, to: targetID, placeAfter: placeAfter, extraAutoPinnedIDs: autoPinnedIDs)
            }
        }
    }

    private static func fill(isSelected: Bool, isHovering: Bool) -> Double {
        if isSelected { return 0.12 }
        return isHovering ? 0.06 : 0
    }

    /// Value inputs only: closures and the frame holder are ignored, so the parent's
    /// re-evaluation skips rows whose thread did not change. Live state still reaches the
    /// body through the model's per-thread cells.
    nonisolated static func == (lhs: SidebarThreadRow, rhs: SidebarThreadRow) -> Bool {
        MainActor.assumeIsolated {
            lhs.snapshot.id == rhs.snapshot.id
                && lhs.snapshot.title == rhs.snapshot.title
                && lhs.snapshot.updatedAt == rhs.snapshot.updatedAt
                && lhs.snapshot.isPinned == rhs.snapshot.isPinned
                && lhs.snapshot.isSettled == rhs.snapshot.isSettled
                && lhs.snapshot.groupID == rhs.snapshot.groupID
                && lhs.projectName == rhs.projectName
                && lhs.peers == rhs.peers
                && lhs.movesInActivity == rhs.movesInActivity
                && lhs.isAutoPinned == rhs.isAutoPinned
                && lhs.isDragged == rhs.isDragged
                && lhs.hasHelpers == rhs.hasHelpers
                && lhs.hasForks == rhs.hasForks
                && (lhs.onToggleFold != nil) == (rhs.onToggleFold != nil)
        }
    }

    /// The room the title leaves for what sits at the row's trailing end: the check and the
    /// ellipsis on hover, the status or the time otherwise.
    private static func trailingClearance(isSettled: Bool, isDetailed: Bool, showsActions: Bool, showsFold: Bool = false) -> CGFloat {
        if showsActions { return (isSettled ? 30 : 52) + (showsFold ? 20 : 0) }
        return isDetailed || isSettled ? 18 : 52
    }

    /// Built when the ellipsis shows or the context menu opens, never on a plain render.
    private func makeActions() -> [RowAction] {
        ThreadActions.make(model: model, thread: thread, requests: menuRequests, onRename: onRename, onDelete: onDelete, onSettle: settle, onReopen: reopen)
    }

    private nonisolated static func windowFrame(_ proxy: GeometryProxy) -> CGRect {
        proxy.frame(in: .named(GenieAnimator.coordinateSpace))
    }

    // MARK: Settling

    /// The row's exit on a settle: the check pops and the thread changes in the same pass, so
    /// the space closes, the rows below make room and the Settled header moves as one
    /// motion. The row itself leaves on the list's removal fade (see `AnyTransition.sidebarRow`).
    private func settle() {
        guard !isSettling, !thread.isSettled else { return }
        _ = model.playSoundCue(.settle)
        withAnimation(reduceMotion ? nil : .spring(response: 0.3, dampingFraction: 0.45)) { isSettling = true }
        withAnimation(SidebarMotion.slide(reduceMotion: reduceMotion)) { model.settle(thread.id, sounds: false) }
    }

    private func reopen() {
        guard thread.isSettled else { return }
        glide(.reopen)
        if reduceMotion {
            model.reopen(thread.id)
        } else {
            model.reopenAnimated(thread.id)
        }
    }

    /// Sends the row's ghost on its way: from this row's frame, looking like this row, to
    /// where the thread's other row will be (or the list's edge, when that is out of view),
    /// looking like that one. Launched just before the thread changes, so the new row can
    /// report its frame to the ghost as it arrives. Only a reopen flies now: a settle leaves
    /// in place (see `settle`), so the settle branches below are kept for the flight's shape
    /// but no longer run.
    private func glide(_ direction: RowGlideAnimator.Glide.Direction) {
        guard let listFrame, !reduceMotion else { return }
        let from = windowFrame.frame
        let bounds = listFrame.frame
        let isSelected = model.selectedThreadID == thread.id
        let settled = direction == .settle
        // The thread as its other row will show it: the settled one keeps its place at the
        // bottom unpinned and read; the reopened one is open again.
        var arriving = thread
        arriving.isSettled = settled
        if settled {
            arriving.isPinned = false
            arriving.hasUnread = false
        }
        let arrivalHeight = settled ? ThreadRowMetrics.settledHeight : (projectName != nil ? ThreadRowMetrics.detailedHeight : Chrome.rowHeight)
        let fallback = CGRect(
            x: from.minX,
            y: settled ? bounds.maxY : bounds.minY - arrivalHeight,
            width: from.width,
            height: arrivalHeight
        )
        let animator = RowGlideAnimator.shared
        let badge = ThreadGhostBadge(thread: thread, runtime: model.existingRuntime(for: thread.id), isAutoPinned: isAutoPinned && !thread.isPinned)
        // The faces leave the same room at the trailing end as the rows they stand in for: the
        // departing row is hovered, with its buttons out; the arriving one shows its status.
        let departureClearance = Self.trailingClearance(isSettled: thread.isSettled, isDetailed: projectName != nil, showsActions: true)
        let arrivalClearance = Self.trailingClearance(isSettled: settled, isDetailed: !settled && projectName != nil, showsActions: false)
        guard let departure = animator.render(
            ThreadRowFace(thread: thread, projectName: projectName, projectIcon: projectIcon, isSelected: isSelected, trailingClearance: departureClearance) { badge },
            size: from.size, colorScheme: colorScheme
        ), let arrival = animator.render(
            ThreadRowFace(thread: arriving, projectName: projectName, projectIcon: projectIcon, isSelected: isSelected, trailingClearance: arrivalClearance) { badge },
            size: CGSize(width: from.width, height: arrivalHeight), colorScheme: colorScheme
        ) else { return }
        animator.launch(
            threadID: thread.id,
            direction: direction,
            from: from,
            fallback: fallback,
            bounds: bounds,
            departure: departure,
            arrival: arrival,
            departureFill: Self.fill(isSelected: isSelected, isHovering: isHovering),
            arrivalFill: Self.fill(isSelected: isSelected, isHovering: false)
        )
    }

    /// What the team's merge is doing, with an ellipsis, while it runs; nil otherwise.
    static func mergeStage(of runtime: ThreadRuntime?) -> String? {
        guard let runtime, runtime.isHydraMerging else { return nil }
        return (runtime.hydraMergeStage ?? "Merging") + "\u{2026}"
    }

    // MARK: Archiving

    private func archiveWithGenie() {
        if !reduceMotion {
            let isSelected = model.selectedThreadID == thread.id
            // The ghost mirrors the row's label — same text, badge, padding and
            // translucent fill — so the row hands over to it without a visible change.
            let fill = Chrome.overlay(isSelected ? 0.12 : 0.06)
            let shape = RoundedRectangle(cornerRadius: Chrome.rowCornerRadius, style: .continuous)
            let badge = ThreadGhostBadge(thread: thread, runtime: model.existingRuntime(for: thread.id), isAutoPinned: isAutoPinned && !thread.isPinned)
            GenieAnimator.shared.launch(frame: windowFrame.frame, colorScheme: colorScheme) {
                ThreadRowFace(thread: thread, projectName: projectName, projectIcon: projectIcon, isSelected: isSelected, trailingClearance: 52) { badge }
                    .background { shape.fill(fill) }
            }
        }
        withAnimation(SidebarMotion.slide(reduceMotion: reduceMotion)) { model.archive(thread.id) }
    }
}

/// What a thread row shows: the badge, title and project line while the thread is open, one
/// small grey title with room for the check once it has settled. The live row and its ghosts
/// draw the same face, so a ghost takes over from the row without a visible change.
private struct ThreadRowFace<Badge: View>: View {
    let thread: ChatThread
    /// The project under the title in the activity layout; nil in the project layout.
    let projectName: String?
    var projectIcon: ProjectIcon? = nil
    let isSelected: Bool
    /// The room left at the trailing end for the row's status, time or buttons.
    let trailingClearance: CGFloat
    /// What the team's merge is doing, shown in the project line's place while it runs.
    var mergeStage: String? = nil
    var showsInlineAutoPin: Bool = false
    /// The badge at the front of an open row in the project layout.
    @ViewBuilder let badge: Badge

    var body: some View {
        let isSettled = thread.isSettled
        let isDetailed = projectName != nil && !isSettled
        HStack(spacing: 8) {
            if !isDetailed, !isSettled {
                Group {
                    if let projectIcon {
                        ProjectIconMark(icon: projectIcon, size: 12)
                    } else {
                        badge
                    }
                }
                .frame(width: Chrome.iconSize)
                .transition(.opacity)
            }
            VStack(alignment: .leading, spacing: 3) {
                // A project with a picked icon leads the title with it and drops the project
                // line below; without one the row is exactly as it was.
                if isDetailed, let projectIcon {
                    HStack(spacing: 6) {
                        ProjectIconMark(icon: projectIcon, size: 14)
                        Text(verbatim: thread.title)
                            .font(.system(size: isSettled ? 12 : 13, weight: !isSettled && (isSelected || thread.hasUnread) ? .medium : .regular))
                            .foregroundStyle(Chrome.primaryText.opacity(Self.titleOpacity(isSettled: isSettled, isSelected: isSelected)))
                            .lineLimit(1)
                            .truncationMode(.tail)
                        if showsInlineAutoPin {
                            SidebarAutoPinBadge()
                        }
                    }
                } else {
                    HStack(spacing: 4) {
                        Text(verbatim: thread.title)
                            .font(.system(size: isSettled ? 12 : 13, weight: !isSettled && (isSelected || thread.hasUnread) ? .medium : .regular))
                            .foregroundStyle(Chrome.primaryText.opacity(Self.titleOpacity(isSettled: isSettled, isSelected: isSelected)))
                            .lineLimit(1)
                            .truncationMode(.tail)
                        if showsInlineAutoPin {
                            SidebarAutoPinBadge()
                        }
                    }
                }
                if let projectName, !isSettled, projectIcon == nil {
                    HStack(spacing: 4) {
                        Image(systemName: thread.worktreePath == nil ? "folder" : "arrow.triangle.branch")
                            .font(.system(size: 10))
                        Text(verbatim: mergeStage ?? projectName)
                            .font(.system(size: 12))
                            .lineLimit(1)
                    }
                    .foregroundStyle(Chrome.secondaryText)
                    .transition(.opacity)
                }
            }
            Spacer(minLength: 4)
        }
        .padding(.leading, Chrome.rowHorizontalPadding + (isSettled ? ThreadRowMetrics.settledTitleInset : 0))
        .padding(.trailing, Chrome.rowHorizontalPadding + trailingClearance)
        .padding(.vertical, isDetailed ? ThreadRowMetrics.detailedVerticalPadding : 0)
        .frame(minHeight: isSettled ? ThreadRowMetrics.settledHeight : Chrome.rowHeight)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// A settled title is grey; selected, it comes up a little so the selection reads.
    private static func titleOpacity(isSettled: Bool, isSelected: Bool) -> Double {
        if isSettled { return isSelected ? 0.75 : 0.55 }
        return isSelected ? 1 : 0.92
    }
}

private struct SidebarAutoPinBadge: View {
    var body: some View {
        Image(systemName: "pin")
            .font(.system(size: 10, weight: .semibold))
            .foregroundStyle(Chrome.accent.opacity(0.9))
            .help("Auto-pinned")
            .accessibilityHidden(true)
    }
}

/// The badge as a ghost carries it: the same marks as ThreadBadge, from a snapshot of the
/// runtime, with the spinner held still because a ghost is an image and cannot animate.
private struct ThreadGhostBadge: View {
    let thread: ChatThread
    let needsInput: Bool
    let isRunning: Bool
    let isAutoPinned: Bool

    init(thread: ChatThread, runtime: ThreadRuntime?, isAutoPinned: Bool = false) {
        self.thread = thread
        needsInput = !(runtime?.approvals.isEmpty ?? true) || !(runtime?.questions.isEmpty ?? true)
        isRunning = runtime?.isRunning == true || runtime?.isHydraMerging == true || runtime?.hasWorkingHelpers == true || !(runtime?.backgroundTasks.isEmpty ?? true)
        self.isAutoPinned = isAutoPinned
    }

    var body: some View {
        SidebarIconBadge {
            if needsInput {
                SidebarSymbol("hand.raised.fill")
                    .foregroundStyle(Chrome.orange)
            } else if isRunning {
                MiniSpinner(cellSize: 2.4, isStill: true)
            } else if thread.isPinned {
                SidebarSymbol("pin.fill", scale: 0.9)
                    .foregroundStyle(Chrome.danger.opacity(0.85))
            } else if isAutoPinned {
                SidebarSymbol("pin", scale: 0.9)
                    .foregroundStyle(Chrome.accent.opacity(0.9))
            } else {
                ProviderIcon(provider: thread.provider, size: 14)
            }
        }
    }
}

/// The check on a thread row. Open, it shows on hover at the trailing end and settles the
/// thread; settled, it is the green mark at the front of the row, and clicking it reopens
/// the thread. Hovering a settled one outlines it, the way a box about to be unticked would.
private struct SettleCheck: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let isSettled: Bool
    /// Just clicked: filled green and popped, while the thread is about to settle.
    let isPopping: Bool
    let action: () -> Void

    @State private var isHovering = false

    var body: some View {
        let isDone = isSettled || isPopping
        let filled = isPopping || (isSettled && !isHovering)
        Button(action: action) {
            Image(systemName: filled ? "checkmark.circle.fill" : "checkmark.circle")
                .font(Chrome.inlineIconFont)
                .foregroundStyle(isDone || isHovering ? Chrome.success.opacity(isSettled && !isHovering ? 0.8 : 1) : Chrome.secondaryText)
                .contentTransition(reduceMotion ? .identity : .symbolEffect(.replace))
                .frame(width: 20, height: 20)
                .contentShape(.rect)
                .scaleEffect(isPopping && !reduceMotion ? 1.35 : 1)
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            withAnimation(SidebarMotion.hover(reduceMotion: reduceMotion)) { isHovering = hovering }
        }
        .help(isSettled ? "Reopen thread" : "Settle thread")
        .accessibilityLabel(Text(isSettled ? "Reopen thread" : "Settle thread"))
    }
}

private struct ThreadBadge: View {
    @Environment(AppModel.self) private var model
    let thread: ChatThread
    var isAutoPinned: Bool = false

    var body: some View {
        let runtime = model.existingRuntime(for: thread.id)
        let needsInput = !(runtime?.approvals.isEmpty ?? true) || !(runtime?.questions.isEmpty ?? true)
        let mergeStage = SidebarThreadRow.mergeStage(of: runtime)
        let backgroundCount = runtime?.backgroundTasks.count ?? 0
        let isRunning = runtime?.isRunning == true || mergeStage != nil || runtime?.hasWorkingHelpers == true || backgroundCount > 0
        SidebarIconBadge {
            if needsInput {
                SidebarSymbol("hand.raised.fill")
                    .foregroundStyle(Chrome.orange)
            } else if isRunning {
                MiniSpinner(cellSize: 2.4)
                    .help(mergeStage ?? (runtime?.isRunning != true && backgroundCount > 0 ? (backgroundCount == 1 ? "Waiting on a background task" : "Waiting on \(backgroundCount) background tasks") : ""))
            } else if thread.isPinned {
                SidebarSymbol("pin.fill", scale: 0.9)
                    .foregroundStyle(Chrome.danger.opacity(0.85))
                    .help("Pinned")
            } else if isAutoPinned {
                SidebarSymbol("pin", scale: 0.9)
                    .foregroundStyle(Chrome.accent.opacity(0.9))
                    .help("Auto-pinned")
            } else {
                ProviderIcon(provider: thread.provider, size: 14)
            }
        }
        .overlay(alignment: .topTrailing) {
            if thread.hasUnread, !needsInput, !isRunning {
                Circle()
                    .fill(thread.lastStatus == .failed ? Chrome.danger : Chrome.accent)
                    .frame(width: 7, height: 7)
                    .offset(x: 2.5, y: -2.5)
            }
        }
    }
}

/// Carries sidebar context-menu intents outside any row's @State. An AppKit context menu
/// outlives the right-click that opened it, so its callbacks must never retain a row's
/// state storage: menu -> closure -> row state -> view node -> menu responder is the back
/// edge that pinned ContextMenuResponder/NSMenu pairs after dismiss. Menu actions post a
/// value-type request here; the list takes it up. The rows and the menu hold this box
/// strongly: it belongs to the list, so nothing of a row hangs off it, and there is no
/// cycle back to the menu. Owned by the list's @State, touched on the main thread only.
@Observable
final class SidebarMenuRequests {
    struct ThreadTarget: Equatable {
        let thread: ChatThread
        let itemID: String?

        init(thread: ChatThread, itemID: String? = nil) {
            self.thread = thread
            self.itemID = itemID
        }
    }

    var rename: ThreadTarget?
    var delete: ThreadTarget?
    var newGroupForThreadID: UUID?
    var renameGroup: SidebarGroup?
}

/// What a thread row offers from its ellipsis popover and its context menu, in both sidebar layouts.
@MainActor
enum ThreadActions {
    private static func moveToGroupAction(
        model: AppModel,
        thread: ChatThread,
        requests: SidebarMenuRequests?
    ) -> RowAction {
        let threadID = thread.id
        var children = model.orderedSidebarGroups.map { group in
            RowAction(
                title: group.name,
                symbol: "folder",
                isChecked: thread.groupID == group.id
            ) { [weak model] in
                guard let model else { return }
                withAnimation(SidebarMotion.slide(reduceMotion: NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)) {
                    _ = model.moveThread(threadID, toSidebarGroup: group.id)
                }
            }
        }
        children.append(RowAction(
            title: "New group…",
            symbol: "folder.badge.plus",
            startsGroup: !children.isEmpty
        ) { [weak requests] in
            requests?.newGroupForThreadID = threadID
        })
        if thread.groupID != nil {
            children.append(RowAction(
                title: "Remove from group",
                symbol: "tray.and.arrow.up"
            ) { [weak model] in
                guard let model else { return }
                withAnimation(SidebarMotion.slide(reduceMotion: NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)) {
                    _ = model.moveThread(threadID, toSidebarGroup: nil)
                }
            })
        }
        return RowAction(title: "Move to group", symbol: "folder", children: children) {}
    }

    static func make(
        model: AppModel,
        thread: ChatThread,
        requests: SidebarMenuRequests? = nil,
        onRename: @escaping () -> Void,
        onDelete: @escaping () -> Void,
        onSettle: (() -> Void)? = nil,
        onReopen: (() -> Void)? = nil
    ) -> [RowAction] {
        var items = [RowAction(title: "Rename", symbol: "pencil") { onRename() }]
        // A helper keeps its place under its parent, and a settled thread its place at the
        // bottom; pinning would pull either out of it.
        if !thread.isHelper, !thread.isSettled {
            items.append(RowAction(title: thread.isPinned ? "Unpin" : "Pin", symbol: thread.isPinned ? "pin.slash" : "pin") {
                withAnimation(SidebarMotion.slide(reduceMotion: NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)) {
                    model.updateThread(thread.id) { $0.isPinned.toggle() }
                }
            })
            items.append(moveToGroupAction(model: model, thread: thread, requests: requests))
        }
        items.append(RowAction(title: "Fork", symbol: "arrow.triangle.branch") {
            withAnimation(SidebarMotion.slide(reduceMotion: NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)) { _ = model.fork(thread.id) }
        })
        // Forwarding starts a new thread that continues this one, at the same place in
        // the list rather than under the settle/archive group.
        items.append(RowAction(title: "Forward to new thread", symbol: "arrowshape.turn.up.right") {
            Task { await model.forwardThread(thread.id) }
        })
        if let path = thread.worktreePath {
            items.append(RowAction(title: "Reveal worktree in Finder", symbol: "folder") { Workspace.revealInFinder(path) })
        }
        // A helper has no place of its own to settle into: it only archives, with its parent
        // or on its own. A thread offers both, the one Settings chose first.
        let settleFirst = !thread.isHelper && model.settings.threadFinishAction == .settle
        let archive = RowAction(title: "Archive", symbol: "archivebox", startsGroup: !settleFirst) {
            withAnimation(SidebarMotion.slide(reduceMotion: NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)) { model.archive(thread.id) }
        }
        if thread.isHelper {
            items.append(archive)
        } else {
            let settle = RowAction(
                title: thread.isSettled ? "Reopen" : "Settle",
                symbol: thread.isSettled ? "arrow.uturn.backward" : "checkmark.circle",
                startsGroup: settleFirst
            ) {
                // The row's own handlers fly the ghost; without them the thread just moves.
                if thread.isSettled {
                    if let onReopen { onReopen() } else { model.reopenAnimated(thread.id) }
                } else if let onSettle {
                    onSettle()
                } else {
                    model.settleAnimated(thread.id)
                }
            }
            items += settleFirst ? [settle, archive] : [archive, settle]
        }
        items.append(RowAction(title: "Delete…", symbol: "trash", isDestructive: true) { onDelete() })
        return items
    }

    /// The context menu's items, built from value snapshots with weak captures: the AppKit
    /// menu outlives the right-click, so its callbacks must not retain the row, its frames,
    /// or its settle handlers. Rename and delete post to `requests`; the list takes them up. Settle and reopen post a finish request, which the row takes up with
    /// its pop and glide, the way the shortcut's and palette's do. Everything else touches
    /// only the model. (The ellipsis popover keeps `make`; it is not an AppKit menu.)
    static func makeContextMenu(
        model: AppModel,
        thread: ChatThread,
        settleFirst: Bool,
        requests: SidebarMenuRequests,
        itemID: String? = nil
    ) -> [RowAction] {
        let threadID = thread.id
        var items = [RowAction(title: "Rename", symbol: "pencil") { [weak model, requests, thread, itemID] in
            guard model != nil else { return }
            requests.rename = SidebarMenuRequests.ThreadTarget(thread: thread, itemID: itemID)
        }]
        // A helper keeps its place under its parent, and a settled thread its place at the
        // bottom; pinning would pull either out of it.
        if !thread.isHelper, !thread.isSettled {
            let isPinned = thread.isPinned
            items.append(RowAction(title: isPinned ? "Unpin" : "Pin", symbol: isPinned ? "pin.slash" : "pin") { [weak model, threadID] in
                guard let model else { return }
                withAnimation(SidebarMotion.slide(reduceMotion: NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)) {
                    model.updateThread(threadID) { $0.isPinned.toggle() }
                }
            })
            items.append(moveToGroupAction(model: model, thread: thread, requests: requests))
        }
        items.append(RowAction(title: "Fork", symbol: "arrow.triangle.branch") { [weak model, threadID] in
            guard let model else { return }
            withAnimation(SidebarMotion.slide(reduceMotion: NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)) { _ = model.fork(threadID) }
        })
        // Forwarding starts a new thread that continues this one, at the same place in
        // the list rather than under the settle/archive group.
        items.append(RowAction(title: "Forward to new thread", symbol: "arrowshape.turn.up.right") { [weak model, threadID] in
            guard let model else { return }
            Task { await model.forwardThread(threadID) }
        })
        // Thread mode: show a toggle on threads with Hydra heads.
        if !thread.isHelper && thread.hydraEnabled {
            let label = thread.hydraThreadMode ? "Switch to Floating Panel" : "Switch to Thread View"
            let symbol = thread.hydraThreadMode ? "square.grid.2x2" : "bubble.left.and.bubble.right"
            items.append(RowAction(title: label, symbol: symbol) { [weak model, threadID] in
                guard let model else { return }
                model.setHydraThreadMode(!thread.hydraThreadMode, for: threadID)
            })
        }
        if let path = thread.worktreePath {
            items.append(RowAction(title: "Reveal worktree in Finder", symbol: "folder") { [weak model, path] in
                guard model != nil else { return }
                Workspace.revealInFinder(path)
            })
        }
        // A helper has no place of its own to settle into: it only archives, with its parent
        // or on its own. A thread offers both, the one Settings chose first.
        let archive = RowAction(title: "Archive", symbol: "archivebox", startsGroup: !settleFirst) { [weak model, threadID] in
            guard let model else { return }
            withAnimation(SidebarMotion.slide(reduceMotion: NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)) { model.archive(threadID) }
        }
        if thread.isHelper {
            items.append(archive)
        } else {
            let isSettled = thread.isSettled
            let settle = RowAction(
                title: isSettled ? "Reopen" : "Settle",
                symbol: isSettled ? "arrow.uturn.backward" : "checkmark.circle",
                startsGroup: settleFirst
            ) { [weak model, threadID, isSettled] in
                guard let model else { return }
                model.finishRequest = AppModel.FinishRequest(threadID: threadID, reopens: isSettled)
            }
            items += settleFirst ? [settle, archive] : [archive, settle]
        }
        items.append(RowAction(title: "Delete…", symbol: "trash", isDestructive: true) { [weak model, requests, thread, itemID] in
            guard model != nil else { return }
            requests.delete = SidebarMenuRequests.ThreadTarget(thread: thread, itemID: itemID)
        })
        return items
    }
}

/// The bell beside the search field that switches the sidebar between projects and activity.
private struct ActivityViewToggle: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Binding var isOn: Bool
    @State private var isHovering = false

    var body: some View {
        let chord = ShortcutStore.shared.chord(for: .toggleActivityView).map { " (\($0.description))" } ?? ""
        Button {
            withAnimation(SidebarMotion.slide(reduceMotion: reduceMotion)) { isOn.toggle() }
        } label: {
            Image(systemName: "bell")
                .font(Chrome.iconFont)
                .foregroundStyle(isOn ? Chrome.accent : Chrome.secondaryText)
                .frame(width: 30, height: 30)
                .background {
                    Circle()
                        .fill(isOn ? Chrome.accent.opacity(0.16) : (isHovering ? Chrome.overlay(0.08) : Color.clear))
                }
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            withAnimation(SidebarMotion.hover(reduceMotion: reduceMotion)) { isHovering = hovering }
        }
        .help((isOn ? "Turn off activity view" : "Turn on activity view") + chord)
        .accessibilityLabel(Text("Activity view"))
        .accessibilityValue(Text(isOn ? "On" : "Off"))
        .accessibilityAddTraits(.isButton)
    }
}

private struct ActivityHeader: View {
    let title: String
    let isFirst: Bool

    var body: some View {
        Text(verbatim: title)
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(Chrome.secondaryText)
            .padding(.horizontal, Chrome.rowHorizontalPadding)
            .padding(.top, isFirst ? 2 : 14)
            .padding(.bottom, 4)
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityAddTraits(.isHeader)
    }
}

/// A provider's heads under one parent thread: a disclosure chevron, the provider's
/// name and how many heads it holds. Clicking the row folds that provider's heads away
/// or brings them back, with the sidebar's motion. The choice persists in settings, so
/// the group stays as left across relaunch. The dotted line is the parent's connector,
/// passing through the header and ending where `endsConnector` says.
private struct HeadGroupHeader: View {
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let parentID: UUID
    let provider: ProviderKind
    let count: Int
    /// The connector stops on this header: the group is folded and no row follows it.
    let endsConnector: Bool

    @State private var isHovering = false

    var body: some View {
        let collapsed = model.settings.isSidebarGroupCollapsed(parent: parentID, provider: provider)
        let noun = count == 1 ? "head" : "heads"
        // A group goes out of sight with its parent, the moment that parent's ghost takes off.
        let isHidden = RowGlideAnimator.shared.isHiding(parentID)
        Button {
            withAnimation(SidebarMotion.slide(reduceMotion: reduceMotion)) {
                model.settings.toggleSidebarGroupCollapsed(parent: parentID, provider: provider)
            }
        } label: {
            HStack(spacing: 0) {
                HelperConnectorShape(endsHere: endsConnector)
                    .stroke(HelperConnector.color(hovering: isHovering), style: HelperConnector.style)
                    .frame(width: ThreadRowMetrics.connectorWidth, height: ThreadRowMetrics.headGroupHeight)
                HStack(spacing: 5) {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 9, weight: .semibold))
                        .rotationEffect(SidebarMotion.chevronAngle(collapsed: collapsed))
                        .animation(SidebarMotion.slide(reduceMotion: reduceMotion), value: collapsed)
                    ProviderIcon(provider: provider, size: 12)
                    Text(verbatim: provider.displayName)
                        .font(.system(size: 12, weight: .semibold))
                    // Keep the inherited layout animation so the count travels with the title.
                    Text(verbatim: "\(count)")
                        .font(.system(size: 12))
                        .monospacedDigit()
                        .opacity(0.8)
                        .fixedSize()
                        .contentTransition(.identity)
                    Spacer(minLength: 4)
                }
                .foregroundStyle(Chrome.secondaryText)
                .padding(.trailing, Chrome.rowHorizontalPadding)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            withAnimation(SidebarMotion.hover(reduceMotion: reduceMotion)) { isHovering = hovering }
        }
        .help(collapsed ? "Show \(provider.displayName) \(noun)" : "Hide \(provider.displayName) \(noun)")
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(SidebarAccessibility.headGroupLabel(providerName: provider.displayName, count: count)))
        .accessibilityValue(Text(SidebarAccessibility.collapseValue(collapsed: collapsed)))
        .accessibilityAddTraits(SidebarAccessibility.headerTraits(interactive: true))
        .accessibilityAction {
            withAnimation(SidebarMotion.slide(reduceMotion: reduceMotion)) {
                model.settings.toggleSidebarGroupCollapsed(parent: parentID, provider: provider)
            }
        }
        .accessibilityAction(named: Text(SidebarAccessibility.foldActionTitle(collapsed: collapsed))) {
            withAnimation(SidebarMotion.slide(reduceMotion: reduceMotion)) {
                model.settings.toggleSidebarGroupCollapsed(parent: parentID, provider: provider)
            }
        }
        .frame(height: ThreadRowMetrics.headGroupHeight)
        .opacity(isHidden ? 0 : 1)
    }
}

/// Collapsible user-defined group header cloned from the sidebar section header style.
private struct UserGroupHeader: View {
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let snapshot: SidebarGroup
    let count: Int
    let isFirst: Bool
    let isDropTargeted: Bool
    let menuRequests: SidebarMenuRequests

    @State private var isHovering = false
    @State private var isMenuPresented = false

    private var group: SidebarGroup { model.sidebarGroup(snapshot.id) ?? snapshot }

    private static func actions(group: SidebarGroup, model: AppModel, requests: SidebarMenuRequests) -> [RowAction] {
        let groupID = group.id
        return [
            RowAction(title: "Rename", symbol: "pencil") { [weak model, requests, group] in
                guard model != nil else { return }
                requests.renameGroup = group
            },
            RowAction(title: "Delete group", symbol: "trash", isDestructive: true, startsGroup: true) { [weak model] in
                guard let model else { return }
                withAnimation(SidebarMotion.slide(reduceMotion: NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)) {
                    model.deleteSidebarGroup(groupID)
                }
            }
        ]
    }

    var body: some View {
        let current = group
        let collapsed = current.collapsed
        let showsMenu = isHovering || isMenuPresented
        HStack(spacing: 4) {
            Button {
                withAnimation(SidebarMotion.slide(reduceMotion: reduceMotion)) {
                    model.toggleSidebarGroupCollapsed(current.id)
                }
            } label: {
                HStack(alignment: .firstTextBaseline, spacing: 5) {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 9, weight: .semibold))
                        .rotationEffect(SidebarMotion.chevronAngle(collapsed: collapsed))
                        .animation(SidebarMotion.slide(reduceMotion: reduceMotion), value: collapsed)
                    Text(verbatim: current.name)
                        .font(.system(size: 12, weight: .semibold))
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Text(verbatim: "\(count)")
                        .font(.system(size: 12))
                        .monospacedDigit()
                        .opacity(0.8)
                        .fixedSize()
                        .contentTransition(.identity)
                    Spacer(minLength: 4)
                }
                .foregroundStyle(isDropTargeted ? Chrome.accent : Chrome.secondaryText)
                .contentShape(.rect)
            }
            .buttonStyle(.plain)

            if showsMenu {
                RowActionsButton(actions: Self.actions(group: current, model: model, requests: menuRequests), isPresented: $isMenuPresented)
            }
        }
        .padding(.horizontal, Chrome.rowHorizontalPadding)
        .padding(.top, isFirst ? 2 : 14)
        .padding(.bottom, 4)
        .background {
            if isDropTargeted {
                RoundedRectangle(cornerRadius: Chrome.rowCornerRadius, style: .continuous)
                    .fill(Chrome.accent.opacity(0.12))
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(.rect)
        .animation(SidebarMotion.slide(reduceMotion: reduceMotion), value: isFirst)
        .animation(SidebarMotion.hover(reduceMotion: reduceMotion), value: isDropTargeted)
        .onHover { hovering in
            withAnimation(SidebarMotion.hover(reduceMotion: reduceMotion)) { isHovering = hovering }
        }
        .help(collapsed ? "Show \(current.name)" : "Hide \(current.name)")
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(SidebarAccessibility.groupLabel(name: current.name, count: count)))
        .accessibilityValue(Text(SidebarAccessibility.collapseValue(collapsed: collapsed)))
        .accessibilityAddTraits(SidebarAccessibility.headerTraits(interactive: true))
        .accessibilityAction {
            withAnimation(SidebarMotion.slide(reduceMotion: reduceMotion)) {
                model.toggleSidebarGroupCollapsed(current.id)
            }
        }
        .accessibilityActions {
            Button(SidebarAccessibility.foldActionTitle(collapsed: collapsed)) {
                withAnimation(SidebarMotion.slide(reduceMotion: reduceMotion)) {
                    model.toggleSidebarGroupCollapsed(current.id)
                }
            }
            Button("Rename") { menuRequests.renameGroup = current }
            Button("Delete") {
                withAnimation(SidebarMotion.slide(reduceMotion: reduceMotion)) {
                    model.deleteSidebarGroup(current.id)
                }
            }
        }
        .contextMenu { [current, model, menuRequests] in
            RowActionMenuButtons(actions: Self.actions(group: current, model: model, requests: menuRequests))
        }
    }
}

/// Collapsible "Running" section header at the top of the sidebar showing live running count.
private struct RunningHeader: View {
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let count: Int
    let isCollapsed: Bool
    let isFirst: Bool

    var body: some View {
        Button {
            withAnimation(SidebarMotion.slide(reduceMotion: reduceMotion)) {
                model.settings.runningSectionCollapsed.toggle()
            }
        } label: {
            HStack(alignment: .firstTextBaseline, spacing: 5) {
                Image(systemName: "chevron.right")
                    .font(.system(size: 9, weight: .semibold))
                    .rotationEffect(SidebarMotion.chevronAngle(collapsed: isCollapsed))
                    .animation(SidebarMotion.slide(reduceMotion: reduceMotion), value: isCollapsed)
                MiniSpinner(cellSize: 2.0)
                Text(verbatim: "Running")
                    .font(.system(size: 12, weight: .semibold))
                Text(verbatim: "\(count)")
                    .font(.system(size: 12))
                    .monospacedDigit()
                    .opacity(0.8)
                    .fixedSize()
                    .contentTransition(.identity)
                Spacer(minLength: 4)
            }
            .foregroundStyle(Chrome.secondaryText)
            .padding(.horizontal, Chrome.rowHorizontalPadding)
            .padding(.top, isFirst ? 2 : 14)
            .padding(.bottom, 4)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .help(isCollapsed ? "Show running threads" : "Hide running threads")
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(SidebarAccessibility.runningLabel(count: count)))
        .accessibilityValue(Text(SidebarAccessibility.collapseValue(collapsed: isCollapsed)))
        .accessibilityAddTraits(SidebarAccessibility.headerTraits(interactive: true))
        .accessibilityAction {
            withAnimation(SidebarMotion.slide(reduceMotion: reduceMotion)) {
                model.settings.runningSectionCollapsed.toggle()
            }
        }
        .accessibilityAction(named: Text(SidebarAccessibility.foldActionTitle(collapsed: isCollapsed))) {
            withAnimation(SidebarMotion.slide(reduceMotion: reduceMotion)) {
                model.settings.runningSectionCollapsed.toggle()
            }
        }
    }
}

/// Prominent live running row surfacing active Hydra heads and parent/standalone threads.
private struct RunningThreadRow: View {
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let snapshot: ChatThread
    let projectName: String?
    let projectIcon: ProjectIcon?
    let isNested: Bool
    let runningChildCount: Int
    var isAutoPinned: Bool = false
    let menuRequests: SidebarMenuRequests
    let onRename: () -> Void
    let onDelete: () -> Void

    @State private var isHovering = false
    @State private var isMenuPresented = false

    private var thread: ChatThread { model.thread(snapshot.id) ?? snapshot }

    private var workingWord: String {
        let runtime = model.existingRuntime(for: thread.id)
        let started = thread.hydra?.startedAt ?? runtime?.turnStartedAt ?? thread.createdAt
        let elapsedSeconds = Int64(max(0, SidebarWorkingTicker.shared.now.timeIntervalSince(started)))
        let seed = WorkingWords.seed(thread.id.uuidString)
        return WorkingWords.word(seed: seed, elapsedSeconds: elapsedSeconds)
    }

    private var statusDetail: String {
        if runningChildCount > 0 {
            let noun = runningChildCount == 1 ? "head" : "heads"
            return "\(workingWord) · \(runningChildCount) \(noun)"
        }
        if let projectName, !projectName.isEmpty {
            return "\(workingWord) · \(projectName)"
        }
        return workingWord
    }

    var body: some View {
        let isSelected = model.isSelected(thread.id)
        let showsActions = isHovering || isMenuPresented
        let shape = RoundedRectangle(cornerRadius: Chrome.rowCornerRadius, style: .continuous)
        Button {
            model.selectedThreadID = thread.id
        } label: {
            HStack(spacing: 8) {
                if let hydra = thread.hydra {
                    HydraGlyph(
                        persona: hydra.persona,
                        size: 14,
                        isRunning: hydra.status == .running,
                        status: hydra.status
                    )
                    .frame(width: Chrome.iconSize)
                } else if let projectIcon {
                    ProjectIconMark(icon: projectIcon, size: 12)
                        .frame(width: Chrome.iconSize)
                } else {
                    ProviderIcon(provider: thread.provider, size: 13)
                        .frame(width: Chrome.iconSize)
                }
                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 4) {
                        Text(verbatim: thread.title)
                            .font(.system(size: isNested ? 12 : 12.5, weight: isSelected ? .semibold : .medium))
                            .foregroundStyle(Chrome.primaryText.opacity(isSelected ? 1 : 0.92))
                            .lineLimit(1)
                            .truncationMode(.tail)
                        if isAutoPinned && !thread.isPinned {
                            SidebarAutoPinBadge()
                        }
                    }
                    Text(verbatim: statusDetail)
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(Chrome.secondaryText.opacity(0.85))
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .id(statusDetail)
                        .transition(reduceMotion ? .opacity : .opacity.combined(with: .move(edge: .top)))
                }
                Spacer(minLength: 4)
            }
            .padding(.leading, Chrome.rowHorizontalPadding + (isNested ? 14 : 0))
            .padding(.trailing, Chrome.rowHorizontalPadding + (showsActions ? 26 : 18))
            .padding(.vertical, 5)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background {
                shape
                    .fill(isSelected ? Chrome.overlay(0.12) : (isHovering ? Chrome.overlay(0.06) : Color.clear))
                    .animation(SidebarMotion.hover(reduceMotion: reduceMotion), value: isSelected)
            }
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .overlay(alignment: .trailing) {
            Group {
                if showsActions {
                    RowActionsButton(
                        actions: ThreadActions.make(model: model, thread: thread, requests: menuRequests, onRename: onRename, onDelete: onDelete),
                        isPresented: $isMenuPresented
                    )
                } else {
                    MiniSpinner(cellSize: 2.4)
                        .help(workingWord)
                }
            }
            .padding(.trailing, 6)
        }
        .onHover { hovering in
            withAnimation(SidebarMotion.hover(reduceMotion: reduceMotion)) { isHovering = hovering }
            if hovering { model.warmDocuments([thread.id]) }
        }
        .contextMenu { [thread, model, menuRequests] in
            let settleFirstSnapshot = !thread.isHelper && model.settings.threadFinishAction == .settle
            RowActionMenuButtons(actions: ThreadActions.makeContextMenu(
                model: model,
                thread: thread,
                settleFirst: settleFirstSnapshot,
                requests: menuRequests,
                itemID: SidebarRunningProminence.itemID(for: thread.id)
            ))
        }
        .task(id: thread.id) {
            let token = SidebarWorkingTicker.shared.acquire()
            defer { SidebarWorkingTicker.shared.release(token) }
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(60))
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(SidebarAccessibility.runningRowLabel(thread: thread, projectName: projectName)))
        .accessibilityValue(Text(SidebarAccessibility.runningRowValue(
            workingWord: workingWord,
            runningChildCount: runningChildCount,
            isPinned: thread.isPinned,
            isAutoPinned: isAutoPinned && !thread.isPinned
        )))
        .accessibilityAddTraits(SidebarAccessibility.rowTraits(isSelected: isSelected))
        .accessibilityAction { model.selectedThreadID = thread.id }
        .accessibilityActions {
            Button("Rename") { onRename() }
            Button("Delete") { onDelete() }
            Button("Fork") {
                withAnimation(SidebarMotion.slide(reduceMotion: reduceMotion)) { _ = model.fork(thread.id) }
            }
            if !thread.isHelper, !thread.isSettled {
                Button(thread.isPinned ? "Unpin" : "Pin") {
                    withAnimation(SidebarMotion.slide(reduceMotion: reduceMotion)) {
                        model.updateThread(thread.id) { $0.isPinned.toggle() }
                    }
                }
                ForEach(SidebarAccessibility.moveToGroupTargets(for: thread, groups: model.orderedSidebarGroups), id: \.group.id) { target in
                    Button(target.actionTitle) {
                        withAnimation(SidebarMotion.slide(reduceMotion: reduceMotion)) {
                            _ = model.moveThread(thread.id, toSidebarGroup: target.group.id)
                        }
                    }
                }
                Button("Move to group: New group") { menuRequests.newGroupForThreadID = thread.id }
                if thread.groupID != nil {
                    Button("Remove from group") {
                        withAnimation(SidebarMotion.slide(reduceMotion: reduceMotion)) {
                            _ = model.moveThread(thread.id, toSidebarGroup: nil)
                        }
                    }
                }
            }
            if !thread.isHelper {
                Button(thread.isSettled ? "Reopen" : "Settle") {
                    withAnimation(SidebarMotion.slide(reduceMotion: reduceMotion)) {
                        if thread.isSettled { model.reopen(thread.id) } else { model.settle(thread.id) }
                    }
                }
            }
            Button("Archive") {
                withAnimation(SidebarMotion.slide(reduceMotion: reduceMotion)) { model.archive(thread.id) }
            }
        }
    }
}

/// The Settled section's header: a disclosure chevron, the title and its count. Clicking
/// it folds the settled threads away or brings them back, with the sidebar's motion. The
/// choice persists in settings, so the section stays as left across relaunch.
private struct SettledHeader: View {
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let count: Int
    let isFirst: Bool
    @State private var isConfirmingDelete = false

    var body: some View {
        let collapsed = model.settings.settledCollapsed
        Button {
            withAnimation(SidebarMotion.slide(reduceMotion: reduceMotion)) {
                model.settings.settledCollapsed.toggle()
            }
        } label: {
            HStack(alignment: .firstTextBaseline, spacing: 5) {
                Image(systemName: "chevron.right")
                    .font(.system(size: 9, weight: .semibold))
                    .rotationEffect(SidebarMotion.chevronAngle(collapsed: collapsed))
                    .animation(SidebarMotion.slide(reduceMotion: reduceMotion), value: collapsed)
                Text(verbatim: "Settled")
                    .font(.system(size: 12, weight: .semibold))
                // Update the digits without a separate roll while the whole header moves.
                // Keep the inherited layout animation so the count travels with the title.
                Text(verbatim: "\(count)")
                    .font(.system(size: 12))
                    .monospacedDigit()
                    .opacity(0.8)
                    .fixedSize()
                    .contentTransition(.identity)
                Spacer(minLength: 4)
            }
            .foregroundStyle(Chrome.secondaryText)
            .padding(.horizontal, Chrome.rowHorizontalPadding)
            .padding(.top, isFirst ? 2 : 14)
            .padding(.bottom, 4)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(.rect)
            .animation(SidebarMotion.slide(reduceMotion: reduceMotion), value: isFirst)
        }
        .buttonStyle(.plain)
        .help(collapsed ? "Show settled threads" : "Hide settled threads")
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(SidebarAccessibility.settledLabel(count: count)))
        .accessibilityValue(Text(SidebarAccessibility.collapseValue(collapsed: collapsed)))
        .accessibilityAddTraits(SidebarAccessibility.headerTraits(interactive: true))
        .accessibilityAction {
            withAnimation(SidebarMotion.slide(reduceMotion: reduceMotion)) {
                model.settings.settledCollapsed.toggle()
            }
        }
        .accessibilityAction(named: Text(SidebarAccessibility.foldActionTitle(collapsed: collapsed))) {
            withAnimation(SidebarMotion.slide(reduceMotion: reduceMotion)) {
                model.settings.settledCollapsed.toggle()
            }
        }
        .contextMenu {
            Button("Delete Settled and Archived Threads…", role: .destructive) {
                if model.settings.confirmBeforeDeleting {
                    isConfirmingDelete = true
                } else {
                    withAnimation(SidebarMotion.slide(reduceMotion: reduceMotion)) { model.deleteFinishedThreads() }
                }
            }
        }
        .popover(isPresented: $isConfirmingDelete, arrowEdge: .bottom) {
            let total = model.finishedThreads.count
            PopoverMenu {
                PopoverSectionHeader(total == 1 ? "Delete the finished thread?" : "Delete all settled and archived threads?")
                PopoverNote(total == 1
                    ? "Its history will be removed. Files in your project stay as they are."
                    : "The histories of all \(total) threads, across every project, will be removed. Files in your projects stay as they are.")
                PopoverDivider()
                PopoverItem(total == 1 ? "Delete thread" : "Delete \(total) threads", symbol: "trash", isDestructive: true) {
                    withAnimation(SidebarMotion.slide(reduceMotion: reduceMotion)) { model.deleteFinishedThreads() }
                }
            }
        }
    }
}

private struct ActivityStatus: View {
    @Environment(AppModel.self) private var model
    let thread: ChatThread

    var body: some View {
        let runtime = model.existingRuntime(for: thread.id)
        if !(runtime?.approvals.isEmpty ?? true) || !(runtime?.questions.isEmpty ?? true) {
            Image(systemName: "hand.raised.fill")
                .font(.system(size: 11))
                .foregroundStyle(Chrome.warning)
        } else if runtime?.isRunning == true || runtime?.isHydraMerging == true || runtime?.hasWorkingHelpers == true {
            MiniSpinner(cellSize: 2.4)
                .help(SidebarThreadRow.mergeStage(of: runtime) ?? "")
        } else if let count = runtime?.backgroundTasks.count, count > 0 {
            MiniSpinner(cellSize: 2.4)
                .help(count == 1 ? "Waiting on a background task" : "Waiting on \(count) background tasks")
        } else if thread.hasUnread {
            Circle()
                .fill(thread.lastStatus == .failed ? Chrome.danger : Chrome.accent)
                .frame(width: 7, height: 7)
                .padding(.trailing, 4)
        }
    }
}

/// A row's latest frame, kept out of SwiftUI's observation: scrolling updates it on every frame,
/// and only an archive tap ever reads it. Writes skip when unchanged, so a resize frame
/// that moved nothing in the row costs nothing.
private final class FrameHolder {
    var frame: CGRect = .zero

    func note(_ frame: CGRect) {
        guard frame != self.frame else { return }
        self.frame = frame
    }
}

/// Every row's measured height, kept out of observation for the same reason: the list writes
/// one on every layout pass, and only a drag reads them. Unchanged reports are skipped,
/// so a width-only pass never touches the table.
private final class RowHeights {
    var values: [String: CGFloat] = [:]

    func note(_ id: String, _ height: CGFloat) {
        guard values[id] != height else { return }
        values[id] = height
    }
}

/// Every open thread row's frame in the list's space, kept out of observation like the
/// heights: the rows write as they lay out, and only the grab of a drag reads them.
private final class RowFrames {
    private var frames: [UUID: CGRect] = [:]

    func note(_ id: UUID, _ frame: CGRect) {
        guard frames[id] != frame else { return }
        frames[id] = frame
    }

    func forget(_ id: UUID) {
        frames[id] = nil
    }

    func frame(for id: UUID) -> CGRect? {
        frames[id]
    }

    /// The thread whose row is under `point`, if an open one is.
    func thread(at point: CGPoint) -> UUID? {
        frames.first { $0.value.contains(point) }?.key
    }
}

/// Pure drop-target resolution for dragging sidebar rows onto user groups or out of them.
enum SidebarGroupDropTarget {
    enum Action: Equatable {
        case moveInto(UUID)
        case removeFromGroup
        case unchanged
    }

    static func resolve(
        pointY: CGFloat,
        headerFrames: [UUID: CGRect],
        sectionBands: [UUID: ClosedRange<CGFloat>],
        currentGroupID: UUID?
    ) -> Action {
        if let (groupID, _) = headerFrames.first(where: { ($0.value.minY...$0.value.maxY).contains(pointY) }) {
            return currentGroupID == groupID ? .unchanged : .moveInto(groupID)
        }
        if let (groupID, _) = sectionBands.first(where: { $0.value.contains(pointY) }) {
            return currentGroupID == groupID ? .unchanged : .moveInto(groupID)
        }
        return currentGroupID != nil ? .removeFromGroup : .unchanged
    }
}

/// Tracks user-defined group header and member row frames without SwiftUI observation.
private final class GroupSectionFrames {
    private(set) var headerFrames: [UUID: CGRect] = [:]
    private var memberEntries: [String: (groupID: UUID, frame: CGRect)] = [:]

    var sectionBands: [UUID: ClosedRange<CGFloat>] {
        var bounds: [UUID: (minY: CGFloat, maxY: CGFloat)] = [:]
        for (groupID, frame) in headerFrames {
            bounds[groupID] = (frame.minY, frame.maxY)
        }
        for (_, entry) in memberEntries {
            let existing = bounds[entry.groupID]
            let low = existing.map { min($0.minY, entry.frame.minY) } ?? entry.frame.minY
            let high = existing.map { max($0.maxY, entry.frame.maxY) } ?? entry.frame.maxY
            bounds[entry.groupID] = (low, high)
        }
        return bounds.mapValues { $0.minY...$0.maxY }
    }

    func noteHeader(_ groupID: UUID, frame: CGRect) {
        guard headerFrames[groupID] != frame else { return }
        headerFrames[groupID] = frame
    }

    func forgetHeader(_ groupID: UUID) {
        headerFrames[groupID] = nil
    }

    func noteMember(groupID: UUID?, itemID: String, frame: CGRect) {
        guard let groupID else {
            memberEntries[itemID] = nil
            return
        }
        if let existing = memberEntries[itemID], existing.groupID == groupID, existing.frame == frame { return }
        memberEntries[itemID] = (groupID, frame)
    }

    func forgetMember(itemID: String) {
        memberEntries[itemID] = nil
    }
}

/// One project's search hits: the threads matching, and how many it has in all.
private struct SidebarSearchResult {
    let project: Project
    let threads: [ChatThread]
    let count: Int
}

/// The sidebar's `threadPlacements`, kept while a cheap fingerprint of the threads stands:
/// a selection change or hover re-renders the list without rebuilding placements for
/// hundreds of threads. The fingerprint covers every field `ThreadPlacement` reads, so a
/// placement change always rebuilds.
private final class PlacementCache {
    private struct Fingerprint: Equatable {
        let id: UUID
        let projectID: UUID
        let provider: ProviderKind
        let parentThreadID: UUID?
        let forkedFromThreadID: UUID?
        let groupID: UUID?
        let isArchived: Bool
        let isInPanel: Bool
        let isSettled: Bool
        let settledAt: Date?
        let isPinned: Bool
        let sortOrder: Double?
        let activityOrder: Double?
        let activityOrderDay: Date?
        let createdAt: Date
        let updatedAt: Date
        let foldsHelpers: Bool
        let foldsForks: Bool
        let hydraThreadMode: Bool
        let isHydraHead: Bool
        let hydraIndex: Int?
        let hasUnread: Bool

        init(_ thread: ChatThread) {
            id = thread.id
            projectID = thread.projectID
            provider = thread.provider
            parentThreadID = thread.parentThreadID
            forkedFromThreadID = thread.forkedFromThreadID
            groupID = thread.groupID
            isArchived = thread.isArchived
            isInPanel = thread.isInPanel
            isSettled = thread.isSettled
            settledAt = thread.settledAt
            isPinned = thread.isPinned
            sortOrder = thread.sortOrder
            activityOrder = thread.activityOrder
            activityOrderDay = thread.activityOrderDay
            createdAt = thread.createdAt
            updatedAt = thread.updatedAt
            foldsHelpers = thread.foldsHelpers
            foldsForks = thread.foldsForks
            hydraThreadMode = thread.hydraThreadMode
            isHydraHead = thread.isHydraHead
            hydraIndex = thread.hydra?.index
            hasUnread = thread.hasUnread
        }
    }

    private var fingerprint: [Fingerprint]?
    private var cached: [ThreadPlacement] = []

    func placements(for threads: [ChatThread]) -> [ThreadPlacement] {
        let next = threads.map(Fingerprint.init)
        if next == fingerprint { return cached }
        fingerprint = next
        cached = threads.map(ThreadPlacement.init)
        return cached
    }
}

/// The fields that decide where a thread sits in the list and how its group is ordered:
/// which project, provider or parent it is under, whether it is shown at all, settled,
/// pinned or folded, and the dates and orders the sorts read. A title, an unread flag or
/// a head's progress note changes none of them, so those never rebuild the list; the rows
/// read them through the model's per-thread cells instead.
struct ThreadPlacement: Equatable {
    let id: UUID
    let projectID: UUID
    let provider: ProviderKind
    let parentThreadID: UUID?
    let forkedFromThreadID: UUID?
    let groupID: UUID?
    let isArchived: Bool
    let isInPanel: Bool
    let isSettled: Bool
    let settledAt: Date?
    let isPinned: Bool
    let sortOrder: Double?
    /// The activity layout's own order within a day (see `placed`).
    let activityOrder: Double?
    let activityOrderDay: Date?
    let createdAt: Date
    let updatedAt: Date
    let foldsHelpers: Bool
    let foldsForks: Bool
    let hydraThreadMode: Bool
    let isHydraHead: Bool
    let hydraIndex: Int?
    let hasUnread: Bool

    init(_ thread: ChatThread) {
        id = thread.id
        projectID = thread.projectID
        provider = thread.provider
        parentThreadID = thread.parentThreadID
        forkedFromThreadID = thread.forkedFromThreadID
        groupID = thread.groupID
        isArchived = thread.isArchived
        isInPanel = thread.isInPanel
        isSettled = thread.isSettled
        settledAt = thread.settledAt
        isPinned = thread.isPinned
        sortOrder = thread.sortOrder
        activityOrder = thread.activityOrder
        activityOrderDay = thread.activityOrderDay
        createdAt = thread.createdAt
        updatedAt = thread.updatedAt
        foldsHelpers = thread.foldsHelpers
        foldsForks = thread.foldsForks
        hydraThreadMode = thread.hydraThreadMode
        isHydraHead = thread.isHydraHead
        hydraIndex = thread.hydra?.index
        hasUnread = thread.hasUnread
    }
}

/// The sidebar's built list, kept while its inputs stand, the way `TimelineBlockCache`
/// keeps a chat's blocks. The key holds each thread's placement (not the thread: a title
/// or a progress note is the row's to pick up) and the project array itself, so a render
/// that moved nothing costs one pass of comparisons and no filter or sort, and one that
/// did rebuilds exactly once. Owned by the list's @State, main thread only.
final class SidebarItemCache {
    struct Key: Equatable {
        var placements: [ThreadPlacement]
        var projects: [Project]
        var sidebarGroups: [SidebarGroup]
        /// The threads heading the activity layout under "Needs attention".
        var attention: Set<UUID>
        /// Active running threads/heads and parents shown in the prominent Running section.
        var running: Set<UUID>
        var runningCollapsed: Bool
        var activityView: Bool
        var activityThreadStyle: ActivityThreadStyle
        var settledCollapsed: Bool
        /// Provider groups of Hydra heads folded away under a parent
        /// (`"<parent uuid>|<provider>"`). A group missing here is open, so folding
        /// one redraws the heads under it.
        var collapsedHeadGroups: Set<String>
        /// The sidebar's head-card option, and the parents that still draw a card under it.
        var autoHidesIdleHeads: Bool
        var parentsShowingHeads: Set<UUID>
        var autoPinMode: SidebarAutoPinMode
        var autoPinWindowMinutes: Int
        var autoPinned: Set<UUID>

        init(
            placements: [ThreadPlacement],
            projects: [Project],
            sidebarGroups: [SidebarGroup],
            attention: Set<UUID>,
            running: Set<UUID>,
            runningCollapsed: Bool,
            activityView: Bool,
            activityThreadStyle: ActivityThreadStyle,
            settledCollapsed: Bool,
            collapsedHeadGroups: Set<String>,
            autoHidesIdleHeads: Bool,
            parentsShowingHeads: Set<UUID>,
            autoPinMode: SidebarAutoPinMode = .off,
            autoPinWindowMinutes: Int = AppSettings.defaultSidebarAutoPinWindowMinutes,
            autoPinned: Set<UUID> = []
        ) {
            self.placements = placements
            self.projects = projects
            self.sidebarGroups = sidebarGroups
            self.attention = attention
            self.running = running
            self.runningCollapsed = runningCollapsed
            self.activityView = activityView
            self.activityThreadStyle = activityThreadStyle
            self.settledCollapsed = settledCollapsed
            self.collapsedHeadGroups = collapsedHeadGroups
            self.autoHidesIdleHeads = autoHidesIdleHeads
            self.parentsShowingHeads = parentsShowingHeads
            self.autoPinMode = autoPinMode
            self.autoPinWindowMinutes = autoPinWindowMinutes
            self.autoPinned = autoPinned
        }
    }

    struct SearchKey: Equatable {
        var threads: [ChatThread]
        var projects: [Project]
        var query: String
    }

    private var key: Key?
    private var built: [SidebarItem] = []
    private var helpersFor: [ThreadPlacement]?
    private var helpers: [UUID: [ChatThread]] = [:]
    private var searchKey: SearchKey?
    private var found: [SidebarSearchResult] = []
    /// Each thread's title lowercased once, for the search to match against; a thread
    /// keeps its entry until its title changes.
    private var titlesFor: [ChatThread]?
    private var titles: [UUID: String] = [:]

    func items(for wanted: Key, build: () -> [SidebarItem]) -> [SidebarItem] {
        if wanted == key { return built }
        built = build()
        key = wanted
        return built
    }

    /// The helper grouping, kept while the placements stand; `group` runs only when they changed.
    func helpers(for placements: [ThreadPlacement], group: () -> [UUID: [ChatThread]]) -> [UUID: [ChatThread]] {
        if placements == helpersFor { return helpers }
        helpers = group()
        helpersFor = placements
        return helpers
    }

    fileprivate func search(for wanted: SearchKey, find: ([UUID: String]) -> [SidebarSearchResult]) -> [SidebarSearchResult] {
        if wanted == searchKey { return found }
        found = find(lowercasedTitles(for: wanted.threads))
        searchKey = wanted
        return found
    }

    private func lowercasedTitles(for threads: [ChatThread]) -> [UUID: String] {
        if threads == titlesFor { return titles }
        var next: [UUID: String] = [:]
        next.reserveCapacity(threads.count)
        // Only a title that changed is lowercased again; the rest carry over.
        let previous = titlesFor.map { Dictionary($0.map { ($0.id, $0.title) }, uniquingKeysWith: { first, _ in first }) } ?? [:]
        for thread in threads {
            if previous[thread.id] == thread.title, let kept = titles[thread.id] {
                next[thread.id] = kept
            } else {
                next[thread.id] = thread.title.lowercased()
            }
        }
        titles = next
        titlesFor = threads
        return titles
    }
}

/// The minute hand behind the sidebar's relative times. One tick for the whole list, read by
/// the time labels and nothing else, so an idle app keeps "3m" truthful without re-rendering
/// the rows around it.
@MainActor
@Observable
final class MinuteClock {
    static let shared = MinuteClock()

    private(set) var now = Date.now

    @ObservationIgnored private var tick: Task<Void, Never>?

    private init() {
        tick = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(60))
                guard let self else { return }
                self.now = .now
            }
        }
    }
}

/// How long ago a thread was last active, at the trailing end of its row. A view of its own,
/// so the minute's tick re-renders this label alone.
private struct RelativeTimeLabel: View {
    let date: Date

    var body: some View {
        Text(verbatim: RelativeTime.short(date, now: MinuteClock.shared.now))
            .font(.system(size: 11).monospacedDigit())
            .foregroundStyle(Chrome.secondaryText.opacity(0.8))
            .padding(.trailing, 4)
    }
}

/// Pure VoiceOver label, value, trait, and action target rules for sidebar rows and headers.
enum SidebarAccessibility {
    static func projectLabel(name: String, count: Int, isActive: Bool) -> String {
        let base = "\(name), \(count) \(count == 1 ? "thread" : "threads")"
        return isActive ? base : "\(base), inactive"
    }

    static func projectValue(togglesExpansion: Bool, isExpanded: Bool) -> String {
        togglesExpansion ? collapseValue(collapsed: !isExpanded) : ""
    }

    static func groupLabel(name: String, count: Int) -> String {
        "\(name), \(count) \(count == 1 ? "thread" : "threads")"
    }

    static func settledLabel(count: Int) -> String {
        "Settled, \(count) \(count == 1 ? "thread" : "threads")"
    }

    static func runningLabel(count: Int) -> String {
        "Running, \(count) \(count == 1 ? "thread" : "threads")"
    }

    static func runningRowLabel(thread: ChatThread, projectName: String?) -> String {
        thread.isHelper ? helperLabel(thread: thread) : threadLabel(thread: thread, projectName: projectName)
    }

    static func runningRowValue(
        workingWord: String,
        runningChildCount: Int,
        isPinned: Bool = false,
        isAutoPinned: Bool = false
    ) -> String {
        var parts: [String] = []
        if isPinned {
            parts.append("Pinned")
        } else if isAutoPinned {
            parts.append("Auto-pinned")
        }
        if runningChildCount > 0 {
            let noun = runningChildCount == 1 ? "head" : "heads"
            parts.append("Working, \(workingWord), \(runningChildCount) \(noun)")
        } else {
            parts.append("Working, \(workingWord)")
        }
        return parts.joined(separator: ", ")
    }

    static func pinHelpText(isPinned: Bool, isAutoPinned: Bool) -> String? {
        if isPinned { return "Pinned" }
        if isAutoPinned { return "Auto-pinned" }
        return nil
    }

    static func headGroupLabel(providerName: String, count: Int) -> String {
        "\(providerName), \(count) \(count == 1 ? "head" : "heads")"
    }

    static func collapseValue(collapsed: Bool) -> String {
        collapsed ? "Collapsed" : "Expanded"
    }

    static func foldActionTitle(collapsed: Bool) -> String {
        collapsed ? "Expand" : "Collapse"
    }

    static func headerTraits(interactive: Bool) -> AccessibilityTraits {
        interactive ? [.isHeader, .isButton] : .isHeader
    }

    static func rowTraits(isSelected: Bool) -> AccessibilityTraits {
        isSelected ? [.isSelected, .isButton] : .isButton
    }

    static func threadLabel(thread: ChatThread, projectName: String?) -> String {
        var parts = [thread.title]
        if let projectName, !projectName.isEmpty {
            parts.append(projectName)
        }
        parts.append(thread.provider.displayName)
        return parts.joined(separator: ", ")
    }

    static func threadValue(
        thread: ChatThread,
        isAutoPinned: Bool = false,
        needsInput: Bool,
        isRunning: Bool,
        mergeStage: String?,
        hasChildren: Bool,
        childrenCollapsed: Bool
    ) -> String {
        if thread.isSettled { return "Settled" }
        var parts: [String] = []
        if thread.isPinned {
            parts.append("Pinned")
        } else if isAutoPinned {
            parts.append("Auto-pinned")
        }
        if needsInput {
            parts.append("Needs attention")
        } else if let mergeStage {
            parts.append(mergeStage)
        } else if isRunning {
            parts.append("Working")
        } else if thread.hasUnread {
            parts.append("Unread")
        }
        if hasChildren {
            parts.append(collapseValue(collapsed: childrenCollapsed))
        }
        return parts.joined(separator: ", ")
    }

    static func forkLabel(thread: ChatThread) -> String {
        "\(thread.title), forked thread, \(thread.provider.displayName)"
    }

    static func forkValue(
        thread: ChatThread,
        isAutoPinned: Bool = false,
        needsInput: Bool,
        isRunning: Bool,
        mergeStage: String?,
        hasSubforks: Bool
    ) -> String {
        if thread.isSettled { return "Settled" }
        var parts: [String] = []
        if thread.isPinned {
            parts.append("Pinned")
        } else if isAutoPinned {
            parts.append("Auto-pinned")
        }
        if needsInput {
            parts.append("Needs attention")
        } else if let mergeStage {
            parts.append(mergeStage)
        } else if isRunning {
            parts.append("Working")
        } else if thread.hasUnread {
            parts.append("Unread")
        }
        if hasSubforks {
            parts.append(collapseValue(collapsed: thread.foldsForks))
        }
        return parts.joined(separator: ", ")
    }

    static func helperLabel(thread: ChatThread) -> String {
        if let hydra = thread.hydra {
            return "\(hydra.persona.name), \(thread.title)"
        }
        return "\(thread.title), helper"
    }

    static func helperValue(
        hydraStatus: HydraHeadInfo.Status?,
        needsInput: Bool,
        isRunning: Bool,
        hasUnread: Bool
    ) -> String {
        if needsInput { return "Needs attention" }
        if let hydraStatus {
            return headCardValue(status: hydraStatus)
        }
        if isRunning { return "Working" }
        return hasUnread ? "Unread" : ""
    }

    static func headCardLabel(personaName: String, task: String) -> String {
        "\(personaName), \(task)"
    }

    static func headCardValue(status: HydraHeadInfo.Status) -> String {
        switch status {
        case .running: "Working"
        case .completed: "Done"
        case .failed: "Failed"
        case .stopped: "Stopped"
        }
    }

    static func moveTargets(for threadID: UUID, among peers: [UUID]) -> (up: UUID?, down: UUID?) {
        guard let index = peers.firstIndex(of: threadID) else { return (nil, nil) }
        let up = index > 0 ? peers[index - 1] : nil
        let down = index + 1 < peers.count ? peers[index + 1] : nil
        return (up, down)
    }

    static func moveToGroupTargets(for thread: ChatThread, groups: [SidebarGroup]) -> [(group: SidebarGroup, actionTitle: String)] {
        groups.compactMap { group in
            guard group.id != thread.groupID else { return nil }
            return (group, "Move to group: \(group.name)")
        }
    }
}

/// Interactive visible sidebar rows visited by keyboard Up/Down/Left/Right/Return navigation.
enum SidebarFocusableRow: Equatable {
    case runningHeader(itemID: String, isCollapsed: Bool)
    case runningThread(id: UUID, itemID: String, parentItemID: String?)
    case project(id: UUID, itemID: String, isExpanded: Bool, togglesExpansion: Bool)
    case userGroup(id: UUID, itemID: String, isCollapsed: Bool)
    case settledHeader(parentItemID: String? = nil, itemID: String, isCollapsed: Bool)
    case headGroup(parentID: UUID, provider: ProviderKind, itemID: String, isCollapsed: Bool)
    case thread(id: UUID, itemID: String, parentItemID: String?, isCollapsible: Bool, isCollapsed: Bool)
    case helper(id: UUID, itemID: String, parentItemID: String?, isCollapsible: Bool, isCollapsed: Bool)
    case fork(id: UUID, itemID: String, parentItemID: String?, isCollapsible: Bool, isCollapsed: Bool)
    case helperStub(parentID: UUID, itemID: String)
    case forkStub(sourceID: UUID, itemID: String)
    case headCards(parentID: UUID, firstHeadID: UUID?, itemID: String)

    var itemID: String {
        switch self {
        case .runningHeader(let itemID, _),
             .runningThread(_, let itemID, _),
             .project(_, let itemID, _, _),
             .userGroup(_, let itemID, _),
             .settledHeader(_, let itemID, _),
             .headGroup(_, _, let itemID, _),
             .thread(_, let itemID, _, _, _),
             .helper(_, let itemID, _, _, _),
             .fork(_, let itemID, _, _, _),
             .helperStub(_, let itemID),
             .forkStub(_, let itemID),
             .headCards(_, _, let itemID):
            itemID
        }
    }

    var parentItemID: String? {
        switch self {
        case .runningHeader, .project, .userGroup:
            nil
        case .runningThread(_, _, let parentItemID),
             .settledHeader(let parentItemID, _, _):
            parentItemID
        case .headGroup(let parentID, _, _, _):
            parentID.uuidString
        case .thread(_, _, let parentItemID, _, _),
             .helper(_, _, let parentItemID, _, _),
             .fork(_, _, let parentItemID, _, _):
            parentItemID
        case .helperStub(let parentID, _),
             .headCards(let parentID, _, _):
            parentID.uuidString
        case .forkStub(let sourceID, _):
            sourceID.uuidString
        }
    }

    var threadID: UUID? {
        switch self {
        case .runningThread(let id, _, _),
             .thread(let id, _, _, _, _),
             .helper(let id, _, _, _, _),
             .fork(let id, _, _, _, _):
            id
        case .headCards(_, let firstHeadID, _):
            firstHeadID
        default:
            nil
        }
    }
}

/// Pure keyboard focus movement, collapse/expand, and Return activation rules for the sidebar.
enum SidebarKeyboardNavigation {
    enum HorizontalDirection {
        case left
        case right
    }

    enum HorizontalAction: Equatable {
        case toggleRunning
        case toggleProject(UUID)
        case toggleUserGroup(UUID)
        case toggleSettled
        case toggleHeadGroup(parentID: UUID, provider: ProviderKind)
        case expandHelpersAndForks(UUID)
        case collapseHelpersAndForks(UUID)
        case expandForks(UUID)
        case collapseForks(UUID)
        case expandHelpers(UUID)
        case focusParent(String)
        case focusFirstChild
        case none
    }

    enum ActivateAction: Equatable {
        case openThread(UUID)
        case toggleRunning
        case toggleProject(UUID)
        case toggleUserGroup(UUID)
        case toggleSettled
        case toggleHeadGroup(parentID: UUID, provider: ProviderKind)
        case expandHelpers(UUID)
        case expandForks(UUID)
        case none
    }

    static func moveFocus(
        in rows: [SidebarFocusableRow],
        currentItemID: String?,
        selectedThreadID: UUID?,
        delta: Int
    ) -> String? {
        guard !rows.isEmpty else { return nil }
        let startIndex: Int? = if let currentItemID, let idx = rows.firstIndex(where: { $0.itemID == currentItemID }) {
            idx
        } else if let selectedThreadID, let idx = rows.firstIndex(where: { $0.threadID == selectedThreadID }) {
            idx
        } else {
            nil
        }
        guard let startIndex else {
            return (delta < 0 ? rows.last : rows.first)?.itemID
        }
        let next = min(max(startIndex + delta, 0), rows.count - 1)
        return rows[next].itemID
    }

    static func firstChildItemID(in rows: [SidebarFocusableRow], fromIndex index: Int) -> String? {
        guard rows.indices.contains(index), index + 1 < rows.count else { return nil }
        let parentID = rows[index].itemID
        return rows[index + 1].parentItemID == parentID ? rows[index + 1].itemID : nil
    }

    static func horizontalAction(for row: SidebarFocusableRow, direction: HorizontalDirection) -> HorizontalAction {
        switch row {
        case .runningHeader(_, let isCollapsed):
            switch direction {
            case .left: return isCollapsed ? .none : .toggleRunning
            case .right: return isCollapsed ? .toggleRunning : .focusFirstChild
            }
        case .runningThread(_, _, let parentItemID):
            return direction == .left ? (parentItemID.map(HorizontalAction.focusParent) ?? .none) : .none
        case .project(let id, _, let isExpanded, let togglesExpansion):
            guard togglesExpansion else { return .none }
            switch direction {
            case .left: return isExpanded ? .toggleProject(id) : .none
            case .right: return isExpanded ? .focusFirstChild : .toggleProject(id)
            }
        case .userGroup(let id, _, let isCollapsed):
            switch direction {
            case .left: return isCollapsed ? .none : .toggleUserGroup(id)
            case .right: return isCollapsed ? .toggleUserGroup(id) : .focusFirstChild
            }
        case .settledHeader(let parentItemID, _, let isCollapsed):
            switch direction {
            case .left: return isCollapsed ? (parentItemID.map(HorizontalAction.focusParent) ?? .none) : .toggleSettled
            case .right: return isCollapsed ? .toggleSettled : .focusFirstChild
            }
        case .headGroup(let parentID, let provider, _, let isCollapsed):
            switch direction {
            case .left: return isCollapsed ? .focusParent(parentID.uuidString) : .toggleHeadGroup(parentID: parentID, provider: provider)
            case .right: return isCollapsed ? .toggleHeadGroup(parentID: parentID, provider: provider) : .focusFirstChild
            }
        case .thread(let id, _, let parentItemID, let isCollapsible, let isCollapsed):
            switch direction {
            case .left:
                if isCollapsible, !isCollapsed { return .collapseHelpersAndForks(id) }
                return parentItemID.map(HorizontalAction.focusParent) ?? .none
            case .right:
                if isCollapsible, isCollapsed { return .expandHelpersAndForks(id) }
                return isCollapsible ? .focusFirstChild : .none
            }
        case .helper(let id, _, let parentItemID, let isCollapsible, let isCollapsed):
            switch direction {
            case .left:
                if isCollapsible, !isCollapsed { return .collapseForks(id) }
                return parentItemID.map(HorizontalAction.focusParent) ?? .none
            case .right:
                if isCollapsible, isCollapsed { return .expandForks(id) }
                return isCollapsible ? .focusFirstChild : .none
            }
        case .fork(let id, _, let parentItemID, let isCollapsible, let isCollapsed):
            switch direction {
            case .left:
                if isCollapsible, !isCollapsed { return .collapseForks(id) }
                return parentItemID.map(HorizontalAction.focusParent) ?? .none
            case .right:
                if isCollapsible, isCollapsed { return .expandForks(id) }
                return isCollapsible ? .focusFirstChild : .none
            }
        case .helperStub(let parentID, _):
            return direction == .right ? .expandHelpers(parentID) : .focusParent(parentID.uuidString)
        case .forkStub(let sourceID, _):
            return direction == .right ? .expandForks(sourceID) : .focusParent(sourceID.uuidString)
        case .headCards(let parentID, _, _):
            return direction == .left ? .focusParent(parentID.uuidString) : .none
        }
    }

    static func activateAction(for row: SidebarFocusableRow) -> ActivateAction {
        switch row {
        case .runningHeader:
            return .toggleRunning
        case .runningThread(let id, _, _),
             .thread(let id, _, _, _, _),
             .helper(let id, _, _, _, _),
             .fork(let id, _, _, _, _):
            return .openThread(id)
        case .headCards(_, let firstHeadID, _):
            return firstHeadID.map(ActivateAction.openThread) ?? .none
        case .project(let id, _, _, let togglesExpansion):
            return togglesExpansion ? .toggleProject(id) : .none
        case .userGroup(let id, _, _):
            return .toggleUserGroup(id)
        case .settledHeader:
            return .toggleSettled
        case .headGroup(let parentID, let provider, _, _):
            return .toggleHeadGroup(parentID: parentID, provider: provider)
        case .helperStub(let parentID, _):
            return .expandHelpers(parentID)
        case .forkStub(let sourceID, _):
            return .expandForks(sourceID)
        }
    }

    static func focusableRows(
        from items: [SidebarItem],
        isSettledCollapsed: Bool,
        isGroupCollapsed: (UUID, ProviderKind) -> Bool,
        threadLookup: (UUID) -> ChatThread?,
        forksLookup: (UUID) -> [ChatThread]
    ) -> [SidebarFocusableRow] {
        var rows: [SidebarFocusableRow] = []
        var sectionItemID: String?
        var settledItemID: String?
        var parentThreadItemID: String?
        var headGroupItemID: String?
        var currentHelperItemID: String?
        var forkStack: [(depth: Int, itemID: String)] = []

        for item in items {
            switch item.kind {
            case .gap, .header:
                continue
            case .runningHeader(_, let isCollapsed, _):
                sectionItemID = item.id
                settledItemID = nil
                parentThreadItemID = nil
                headGroupItemID = nil
                currentHelperItemID = nil
                forkStack = []
                rows.append(.runningHeader(itemID: item.id, isCollapsed: isCollapsed))
            case .runningThread(let thread, _, _, _, _):
                rows.append(.runningThread(id: thread.id, itemID: item.id, parentItemID: SidebarRunningProminence.headerItemID))
            case .userGroup(let group, _, _):
                sectionItemID = item.id
                settledItemID = nil
                parentThreadItemID = nil
                headGroupItemID = nil
                currentHelperItemID = nil
                forkStack = []
                rows.append(.userGroup(id: group.id, itemID: item.id, isCollapsed: group.collapsed))
            case .project(let project, _):
                sectionItemID = item.id
                settledItemID = nil
                parentThreadItemID = nil
                headGroupItemID = nil
                currentHelperItemID = nil
                forkStack = []
                rows.append(.project(id: project.id, itemID: item.id, isExpanded: project.isExpanded, togglesExpansion: true))
            case .settledHeader:
                let parent = item.id.hasPrefix("settled-header-") ? sectionItemID : nil
                settledItemID = item.id
                parentThreadItemID = nil
                headGroupItemID = nil
                currentHelperItemID = nil
                forkStack = []
                rows.append(.settledHeader(parentItemID: parent, itemID: item.id, isCollapsed: isSettledCollapsed))
            case .thread(let thread, _, _, _, _, let hasHelpers, let hasForks):
                parentThreadItemID = item.id
                headGroupItemID = nil
                currentHelperItemID = nil
                forkStack = []
                let live = threadLookup(thread.id) ?? thread
                let hasChildren = !live.isSettled && (hasHelpers || hasForks)
                let collapsed = (!hasHelpers || live.foldsHelpers) && (!hasForks || live.foldsForks)
                let enclosingParent = live.isSettled ? settledItemID : sectionItemID
                rows.append(.thread(
                    id: live.id,
                    itemID: item.id,
                    parentItemID: enclosingParent,
                    isCollapsible: hasChildren,
                    isCollapsed: collapsed
                ))
            case .headGroup(let parentID, let provider, _, _):
                headGroupItemID = item.id
                currentHelperItemID = nil
                let collapsed = isGroupCollapsed(parentID, provider)
                rows.append(.headGroup(parentID: parentID, provider: provider, itemID: item.id, isCollapsed: collapsed))
            case .helper(let helper, _):
                let live = threadLookup(helper.id) ?? helper
                let parentID = (live.isHydraHead ? headGroupItemID : nil) ?? parentThreadItemID
                let hasForks = !forksLookup(live.id).isEmpty
                rows.append(.helper(
                    id: live.id,
                    itemID: item.id,
                    parentItemID: parentID,
                    isCollapsible: hasForks,
                    isCollapsed: live.foldsForks
                ))
                currentHelperItemID = item.id
                forkStack = []
            case .helperStub(let parent, _, _):
                rows.append(.helperStub(parentID: parent.id, itemID: item.id))
            case .headCards(let parent, let heads, _):
                rows.append(.headCards(parentID: parent.id, firstHeadID: heads.first?.id, itemID: item.id))
            case .fork(let fork, _, let depth, _, let hasSubforks):
                let live = threadLookup(fork.id) ?? fork
                while let top = forkStack.last, top.depth >= depth { forkStack.removeLast() }
                let parentID = forkStack.last?.itemID ?? (depth == 1 ? currentHelperItemID : nil) ?? parentThreadItemID
                rows.append(.fork(
                    id: live.id,
                    itemID: item.id,
                    parentItemID: parentID,
                    isCollapsible: hasSubforks,
                    isCollapsed: live.foldsForks
                ))
                forkStack.append((depth, item.id))
            case .forkStub(let source, _, _, _, _):
                rows.append(.forkStub(sourceID: source.id, itemID: item.id))
            }
        }
        return rows
    }
}

/// Single shared 1 s clock for active sidebar working words. Only runs while at least one
/// running row holds a subscription token via structured `.task(id:)` cleanup.
@MainActor
@Observable
final class SidebarWorkingTicker {
    static let shared = SidebarWorkingTicker()

    private(set) var now: Date = .now
    @ObservationIgnored private var activeTokens: Set<UUID> = []
    @ObservationIgnored private var tickTask: Task<Void, Never>?

    var activeSubscriberCount: Int { activeTokens.count }
    var isTicking: Bool { tickTask != nil }

    init() {}

    @discardableResult
    func acquire() -> UUID {
        let token = UUID()
        activeTokens.insert(token)
        if tickTask == nil {
            now = .now
            tickTask = Task { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(1))
                    guard !Task.isCancelled, let self, !self.activeTokens.isEmpty else { return }
                    self.now = .now
                }
            }
        }
        return token
    }

    func release(_ token: UUID) {
        activeTokens.remove(token)
        if activeTokens.isEmpty {
            tickTask?.cancel()
            tickTask = nil
        }
    }
}

/// Pure selection and ordering of threads and Hydra heads surfaced in the top Running section.
/// Uses a mirror-at-top visibility rule (`running-<uuid>` item IDs) so running Hydra heads and
/// active parents surface prominently even when projects, groups, or helper folds are collapsed,
/// without disrupting project/group counts or drag-reorder peer lists underneath.
enum SidebarRunningProminence {
    static let headerItemID = "running-section-header"

    static func itemID(for threadID: UUID) -> String {
        "running-\(threadID.uuidString)"
    }

    struct Entry: Equatable {
        let thread: ChatThread
        let isNestedUnderParent: Bool
        let runningChildCount: Int
    }

    static func entries(
        threads: [ChatThread],
        isRuntimeRunning: (UUID) -> Bool
    ) -> [Entry] {
        let byID = Dictionary(uniqueKeysWithValues: threads.map { ($0.id, $0) })
        var runningChildrenByParent: [UUID: [ChatThread]] = [:]
        var runningStandalone: [ChatThread] = []
        var orphanRunningChildren: [ChatThread] = []

        for thread in threads where !thread.isArchived {
            if thread.isHydraHead {
                let running = thread.hydra?.status == .running || isRuntimeRunning(thread.id)
                guard running else { continue }
                if let parentID = thread.parentThreadID,
                   let parent = byID[parentID],
                   !parent.isArchived,
                   !parent.isSettled,
                   !parent.isInPanel {
                    runningChildrenByParent[parentID, default: []].append(thread)
                } else {
                    orphanRunningChildren.append(thread)
                }
            } else if thread.isHelper {
                guard !thread.isInPanel, isRuntimeRunning(thread.id) else { continue }
                if let parentID = thread.parentThreadID,
                   let parent = byID[parentID],
                   !parent.isArchived,
                   !parent.isSettled,
                   !parent.isInPanel {
                    runningChildrenByParent[parentID, default: []].append(thread)
                } else {
                    orphanRunningChildren.append(thread)
                }
            } else {
                guard !thread.isSettled, !thread.isInPanel, isRuntimeRunning(thread.id) else { continue }
                runningStandalone.append(thread)
            }
        }

        var topParentsByID: [UUID: ChatThread] = Dictionary(uniqueKeysWithValues: runningStandalone.map { ($0.id, $0) })
        for parentID in runningChildrenByParent.keys {
            if let parent = byID[parentID] {
                topParentsByID[parentID] = parent
            }
        }

        let orderedParents = topParentsByID.values.sorted { lhs, rhs in
            if lhs.updatedAt != rhs.updatedAt { return lhs.updatedAt > rhs.updatedAt }
            return lhs.createdAt > rhs.createdAt
        }

        var result: [Entry] = []
        var emittedIDs: Set<UUID> = []
        for parent in orderedParents {
            guard emittedIDs.insert(parent.id).inserted else { continue }
            let children = SidebarView.orderedHeads(runningChildrenByParent[parent.id] ?? [])
            result.append(Entry(thread: parent, isNestedUnderParent: false, runningChildCount: children.count))
            for child in children where emittedIDs.insert(child.id).inserted {
                result.append(Entry(thread: child, isNestedUnderParent: true, runningChildCount: 0))
            }
        }
        for orphan in SidebarView.orderedHeads(orphanRunningChildren) where emittedIDs.insert(orphan.id).inserted {
            result.append(Entry(thread: orphan, isNestedUnderParent: false, runningChildCount: 0))
        }
        return result
    }

    static func runningSet(from entries: [Entry]) -> Set<UUID> {
        Set(entries.map(\.thread.id))
    }

    static func resolvePopoverItemID(
        threadID: UUID,
        explicitItemID: String?,
        focusedItemID: String?,
        visibleItemIDs: [String]
    ) -> String {
        let canonicalItemID = threadID.uuidString
        if let explicitItemID {
            return explicitItemID
        }
        let mirroredItemID = itemID(for: threadID)
        if let focusedItemID,
           (focusedItemID == mirroredItemID || focusedItemID == canonicalItemID),
           visibleItemIDs.contains(focusedItemID) {
            return focusedItemID
        }
        if visibleItemIDs.contains(canonicalItemID) {
            return canonicalItemID
        }
        if visibleItemIDs.contains(mirroredItemID) {
            return mirroredItemID
        }
        return canonicalItemID
    }
}

/// Pure, non-mutating transient auto-pinning rules for active and recently updated sidebar threads.
enum SidebarAutoPin {
    static func isRecentlyUpdated(updatedAt: Date, windowMinutes: Int, now: Date) -> Bool {
        let clampedMinutes = AppSettings.clampSidebarAutoPinWindow(windowMinutes)
        return now.timeIntervalSince(updatedAt) <= TimeInterval(clampedMinutes * 60)
    }

    static func autoPinnedIDs(
        threads: [ChatThread],
        isRuntimeRunning: (UUID) -> Bool,
        mode: SidebarAutoPinMode,
        windowMinutes: Int,
        now: Date
    ) -> Set<UUID> {
        guard mode != .off else { return [] }
        let clampedMinutes = AppSettings.clampSidebarAutoPinWindow(windowMinutes)
        var parentsWithRunningChild: Set<UUID> = []
        for thread in threads where !thread.isArchived {
            guard let parentID = thread.parentThreadID else { continue }
            if thread.hydra?.status == .running || isRuntimeRunning(thread.id) {
                parentsWithRunningChild.insert(parentID)
            }
        }
        var result: Set<UUID> = []
        for thread in threads where thread.isStandaloneListCandidate && !thread.isSettled {
            let running = isRuntimeRunning(thread.id) || parentsWithRunningChild.contains(thread.id)
            if running {
                result.insert(thread.id)
                continue
            }
            if mode == .runningOrRecent,
               now.timeIntervalSince(thread.updatedAt) <= TimeInterval(clampedMinutes * 60) {
                result.insert(thread.id)
            }
        }
        return result
    }

    static func isRowAutoPinned(_ thread: ChatThread, autoPinnedIDs: Set<UUID>) -> Bool {
        !thread.isPinned && !thread.isSettled && autoPinnedIDs.contains(thread.id)
    }

    static func orderedOpenThreads(_ openThreads: [ChatThread], autoPinnedIDs: Set<UUID>) -> [ChatThread] {
        guard !autoPinnedIDs.isEmpty else {
            return openThreads.filter(\.isPinned) + openThreads.filter { !$0.isPinned }
        }
        let manual = openThreads.filter(\.isPinned)
        let auto = openThreads.filter { !$0.isPinned && autoPinnedIDs.contains($0.id) }
        let normal = openThreads.filter { !$0.isPinned && !autoPinnedIDs.contains($0.id) }
        return manual + auto + normal
    }

    static func pinSymbolName(isPinned: Bool, isAutoPinned: Bool) -> String? {
        if isPinned { return "pin.fill" }
        if isAutoPinned { return "pin" }
        return nil
    }

    enum PinTier: Equatable {
        case manual
        case autoPinned
        case normal
    }

    static func pinTier(of thread: ChatThread, autoPinnedIDs: Set<UUID>) -> PinTier {
        if thread.isPinned { return .manual }
        if !thread.isSettled && autoPinnedIDs.contains(thread.id) { return .autoPinned }
        return .normal
    }

    static func reorderPeers(
        for thread: ChatThread,
        in openThreads: [ChatThread],
        autoPinnedIDs: Set<UUID>
    ) -> [UUID] {
        guard !thread.isSettled else { return [] }
        let tier = pinTier(of: thread, autoPinnedIDs: autoPinnedIDs)
        return openThreads.filter { !$0.isSettled && pinTier(of: $0, autoPinnedIDs: autoPinnedIDs) == tier }.map(\.id)
    }
}
