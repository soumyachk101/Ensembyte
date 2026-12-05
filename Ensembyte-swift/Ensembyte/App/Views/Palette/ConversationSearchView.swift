/**
 * [INPUT]: Receives the palette query and authorized library scope from AppModel.
 * [OUTPUT]: Presents local conversation and artifact matches, project filters, keyboard/button paging, accessibility metadata, and cache controls.
 * [POS]: Revalidates scope before presenting excerpts or activating a matching conversation.
 * [PROTOCOL]: Update this header on change, then check AGENTS.md
 */
import AppKit
import SwiftUI

nonisolated enum ConversationSearchNavigation {
    static func moveSelection(_ selection: Int, step: Int, count: Int) -> Int {
        guard count > 0 else { return 0 }
        return min(count - 1, max(0, selection + step))
    }

    static func nextPage(from page: Int, delta: Int, hasNextPage: Bool) -> Int? {
        guard delta != 0 else { return nil }
        if delta < 0 {
            return page > 0 ? page - 1 : nil
        }
        return hasNextPage ? page + 1 : nil
    }
}

struct ConversationSearchView: View {
    @Environment(AppModel.self) private var model
    @Binding var query: String
    let showCommands: () -> Void
    let close: () -> Void
    var willOpenResult: () -> Void = {}

    @State private var projectID: UUID?
    @State private var page = 0
    @State private var selection = 0
    @State private var revision = 0
    @State private var changingCache = false
    @State private var indexDeleted = false
    @State private var openingResultID: String?
    @State private var response: (Request, LocalSearchService.Results)?
    @State private var failure: (Request, String)?
    @FocusState private var queryFocused: Bool

    private struct Request: Equatable {
        let query: String
        let scope: [UUID: LocalSearchService.Scope]
        let projectID: UUID?
        let page: Int
        let revision: Int
        let isReady: Bool
    }

    private var request: Request {
        Request(
            query: query.trimmingCharacters(in: .whitespacesAndNewlines),
            scope: model.localSearchScope,
            projectID: projectID, page: page, revision: revision,
            isReady: model.isLibraryLoaded && !model.isTransferringWorkspace && !changingCache && !indexDeleted
        )
    }

    var body: some View {
        let current = request
        let result = response.flatMap { $0.0 == current ? $0.1 : nil }
        let rows = result?.matches ?? []

        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Search conversations and artifacts", text: Binding(
                    get: { query }, set: { value in
                        clearResults()
                        page = 0
                        indexDeleted = false
                        query = value
                    }
                ))
                    .textFieldStyle(.plain)
                    .font(.title3)
                    .focused($queryFocused)
                    .accessibilityIdentifier("conversationSearch.query")
                    .onSubmit {
                        if rows.indices.contains(selection) { open(rows[selection], for: current) }
                    }
                    .onKeyPress(.upArrow) {
                        selection = ConversationSearchNavigation.moveSelection(selection, step: -1, count: rows.count)
                        return .handled
                    }
                    .onKeyPress(.downArrow) {
                        selection = ConversationSearchNavigation.moveSelection(selection, step: 1, count: rows.count)
                        return .handled
                    }
                    .onKeyPress(.pageUp) {
                        movePage(-1, hasNextPage: result?.hasNextPage ?? false)
                        return .handled
                    }
                    .onKeyPress(.pageDown) {
                        movePage(1, hasNextPage: result?.hasNextPage ?? false)
                        return .handled
                    }
                    .onKeyPress(.escape) {
                        close()
                        return .handled
                    }
                Button("Commands") {
                    queryFocused = false
                    showCommands()
                }
                    .accessibilityHint("Switches back to workspace commands")
                Button(action: close) {
                    Image(systemName: "xmark")
                }
                .buttonStyle(.plain)
                .keyboardShortcut(.cancelAction)
                .accessibilityLabel("Close command palette")
            }

            HStack {
                Picker("Project", selection: Binding(
                    get: { projectID }, set: { value in
                        clearResults()
                        page = 0
                        projectID = value
                    }
                )) {
                    Text("All projects").tag(UUID?.none)
                    ForEach(model.projects) { project in
                        Text(project.name).tag(Optional(project.id))
                    }
                }
                .fixedSize()
                Spacer()
                Menu("Search Index") {
                    Button("Rebuild Search Index") { clear(rebuild: true) }
                    Button("Delete Search Index") { clear(rebuild: false) }
                }
                .fixedSize()
                .disabled(changingCache || !model.isLibraryLoaded || model.isTransferringWorkspace)
            }

            if !rows.isEmpty {
                ScrollViewReader { proxy in
                    ScrollView {
                        VStack(alignment: .leading, spacing: 2) {
                            ForEach(Array(rows.enumerated()), id: \.element.id) { offset, match in
                                let title = match.artifact?.displayName ?? model.thread(match.threadID)?.title ?? ChatThread.untitled
                                Button { open(match, for: current) } label: {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Label(
                                            title,
                                            systemImage: match.artifact == nil ? "bubble.left" : "doc.text"
                                        )
                                        .lineLimit(1)
                                        Text(match.excerpt).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                                    }
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(8)
                                    .background(
                                        offset == selection ? Color.accentColor.opacity(0.16) : .clear,
                                        in: .rect(cornerRadius: 8)
                                    )
                                }
                                .buttonStyle(.plain)
                                .accessibilityIdentifier("conversationSearch.result.\(match.id)")
                                .accessibilityLabel("\(match.artifact == nil ? "Conversation" : "Artifact"): \(title)")
                                .accessibilityValue(match.excerpt)
                                .accessibilityHint("Opens match in its workspace")
                                .accessibilityAddTraits(offset == selection ? .isSelected : [])
                                .id(match.id)
                                .onHover { if $0 { selection = offset } }
                            }
                        }
                    }
                    .frame(maxHeight: 360)
                    .onChange(of: selection) { _, offset in
                        if rows.indices.contains(offset) { proxy.scrollTo(rows[offset].id) }
                    }
                }
            } else {
                Text(status(current, result: result)).foregroundStyle(.secondary)
            }

            if let result, page > 0 || result.hasNextPage {
                HStack {
                    Button("Previous Page") {
                        movePage(-1, hasNextPage: result.hasNextPage)
                    }
                    .accessibilityIdentifier("conversationSearch.previousPage")
                    .help("Page Up")
                    .disabled(page == 0)
                    Text("Page \(page + 1)")
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("conversationSearch.page")
                    Button("Next Page") {
                        movePage(1, hasNextPage: result.hasNextPage)
                    }
                    .accessibilityIdentifier("conversationSearch.nextPage")
                    .help("Page Down")
                    .disabled(!result.hasNextPage)
                }
            }
            if let omitted = result?.omittedThreads, omitted > 0 {
                Text("\(omitted) conversations could not be indexed.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(16)
        .onAppear { focusQuery() }
        .onDisappear { queryFocused = false }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { notification in
            guard let window = notification.object as? NSWindow, window.isKeyWindow,
                  !(window.firstResponder is NSTextView) else { return }
            focusQuery()
        }
        .onChange(of: model.projects.map(\.id)) {
            if let projectID, model.project(projectID) == nil {
                clearResults()
                page = 0
                self.projectID = nil
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: Storage.searchSourceDidChange).receive(on: RunLoop.main)) { _ in
            revision &+= 1
        }
        .task(id: current) {
            selection = 0
            guard current.isReady, !current.query.isEmpty else { return }
            do {
                try await Task.sleep(for: .milliseconds(175))
                let result = try await model.localSearch.search(
                    current.query, scope: current.scope, projectID: current.projectID, page: current.page
                )
                try Task.checkCancellation()
                guard request == current else { return }
                response = (current, result)
                failure = nil
            } catch is CancellationError {
                return
            } catch {
                guard request == current else { return }
                failure = (current, error.localizedDescription)
            }
        }
    }

    private func status(_ current: Request, result: LocalSearchService.Results?) -> String {
        if let failure, failure.0 == current { return failure.1 }
        if changingCache { return "Updating the search index…" }
        if indexDeleted { return "Search index deleted. Enter a new query to rebuild it." }
        if !current.isReady { return "Search is available after the workspace library loads." }
        if current.query.isEmpty { return "Enter text to search conversations and artifacts." }
        if result != nil { return "No matches." }
        return "Updating the index and searching locally…"
    }

    private func open(_ match: LocalSearchService.Match, for current: Request) {
        guard request == current, current.isReady, current.scope[match.threadID] == match.scope else { return }
        guard let target = match.artifact else {
            willOpenResult()
            model.openSearchResult(match)
            return
        }
        openingResultID = match.id
        Task {
            let url = await model.localSearch.currentArtifactURL(target)
            guard openingResultID == match.id else { return }
            openingResultID = nil
            guard model.isCommandPalettePresented, request == current else { return }
            guard url != nil else {
                clearResults()
                model.showToast("This artifact changed. Search results are refreshing.")
                revision &+= 1
                return
            }
            willOpenResult()
            model.openSearchResult(match)
        }
    }

    private func focusQuery() {
        queryFocused = false
        Task { @MainActor in
            queryFocused = true
        }
    }

    private func movePage(_ delta: Int, hasNextPage: Bool) {
        guard let next = ConversationSearchNavigation.nextPage(from: page, delta: delta, hasNextPage: hasNextPage) else { return }
        clearResults()
        page = next
        queryFocused = true
    }

    private func clearResults() {
        response = nil
        failure = nil
        openingResultID = nil
    }

    private func clear(rebuild: Bool) {
        changingCache = true
        clearResults()
        Task {
            do {
                try await model.localSearch.clearCache()
                indexDeleted = !rebuild
                page = 0
                revision &+= 1
                changingCache = false
            } catch {
                changingCache = false
                failure = (request, error.localizedDescription)
            }
        }
    }
}
