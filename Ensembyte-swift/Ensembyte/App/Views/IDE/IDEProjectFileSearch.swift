/**
 * [INPUT]: Uses WorkspaceFileAccess for bounded directory listing and path authorization.
 * [OUTPUT]: Provides relative-path matches, keyboard selection, and authorized open targets.
 * [POS]: The Files tab picker retires results when its request or workspace changes.
 * [PROTOCOL]: Update this header on change, then check AGENTS.md
 */
import SwiftUI
import Foundation

enum IDEProjectFileSearch {
    struct Scope: Hashable, Identifiable, Sendable {
        let workspace: String
        let threadID: UUID

        var id: Self { self }
    }

    struct Request: Hashable, Sendable {
        let id = UUID()
        let scope: Scope
        let query: String
    }

    struct Limits: Sendable {
        var directories = 64
        var entriesPerDirectory = 500
        var results = 100
    }

    struct Response: Sendable {
        fileprivate let request: Request
        fileprivate let access: WorkspaceFileAccess
        fileprivate let matches: [String]
        let isLimited: Bool

        func paths(for current: Request) -> [String] {
            current == request ? matches : []
        }

        @concurrent
        func openPath(_ relativePath: String, for current: Request) async -> String? {
            guard !Task.isCancelled, current == request, matches.contains(relativePath),
                  IDEProjectFileSearch.isVisible(relativePath) else { return nil }
            let workspace = current.scope.workspace
            guard let root = try? access.authorize(".", operation: .list),
                  let activeRoot = try? WorkspaceFileAccess(root: workspace).authorize(".", operation: .list),
                  activeRoot == root,
                  (try? access.authorize(relativePath, operation: .read)) != nil,
                  !Task.isCancelled else { return nil }
            return (workspace as NSString).appendingPathComponent(relativePath)
        }
    }

    @concurrent
    static func search(_ request: Request, limits: Limits = Limits()) async throws -> Response {
        try Task.checkCancellation()
        guard (1...64).contains(limits.directories), (1...500).contains(limits.entriesPerDirectory),
              (1...100).contains(limits.results) else { throw WorkspaceFileAccess.Failure.tooLarge }

        let access = WorkspaceFileAccess(root: request.scope.workspace)
        let query = request.query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        var directories = ["."]
        var matches: [(path: String, folded: String, rank: Int)] = []
        var visited = 0
        var limited = false

        while visited < directories.count {
            try Task.checkCancellation()
            let directory = directories[visited]
            visited += 1
            let entries: [WorkspaceFileAccess.Entry]
            do {
                entries = try access.entries(directory, limit: limits.entriesPerDirectory, includeHidden: false)
            } catch is WorkspaceFileAccess.Failure where directory != "." {
                limited = true
                continue
            }
            if entries.count == limits.entriesPerDirectory { limited = true }
            for entry in entries.sorted(by: { $0.relativePath < $1.relativePath }) {
                try Task.checkCancellation()
                let path = entry.relativePath
                guard isVisible(path) else { continue }
                if entry.isDirectory {
                    if directories.count < limits.directories {
                        directories.append(path)
                    } else {
                        limited = true
                    }
                } else {
                    let folded = path.lowercased()
                    if let rank = matchRank(folded, query: query) { matches.append((path, folded, rank)) }
                }
            }
        }
        try Task.checkCancellation()
        _ = try access.authorize(".", operation: .list)
        matches.sort { ($0.rank, $0.folded, $0.path) < ($1.rank, $1.folded, $1.path) }
        return Response(
            request: request, access: access, matches: matches.prefix(limits.results).map { $0.path },
            isLimited: limited || matches.count > limits.results
        )
    }

    static func movedSelection(_ selection: Int, by direction: Int, count: Int) -> Int {
        guard count > 0 else { return 0 }
        let current = min(max(0, selection), count - 1)
        return min(max(0, current + direction.signum()), count - 1)
    }

    private static func isVisible(_ path: String) -> Bool {
        !path.isEmpty && path == path.trimmingCharacters(in: .whitespacesAndNewlines)
            && path.split(separator: "/", omittingEmptySubsequences: false).allSatisfy {
                !$0.isEmpty && !$0.hasPrefix(".")
            }
    }

    private static func matchRank(_ foldedPath: String, query: String) -> Int? {
        if query.isEmpty { return 0 }
        guard foldedPath.contains(query) else { return nil }
        let name = (foldedPath as NSString).lastPathComponent
        if name == query { return 0 }
        if name.hasPrefix(query) { return 1 }
        if name.contains(query) { return 2 }
        return 3
    }
}

struct IDEProjectFilePicker: View {
    private struct Activation: Hashable {
        let request: IDEProjectFileSearch.Request
        let path: String
    }

    let isActive: () -> Bool
    let open: (String) -> Void
    let close: () -> Void

    @State private var request: IDEProjectFileSearch.Request
    @State private var response: IDEProjectFileSearch.Response?
    @State private var selection = 0
    @State private var failure: String?
    @State private var pending: Activation?
    @FocusState private var queryFocused: Bool

    init(scope: IDEProjectFileSearch.Scope, isActive: @escaping () -> Bool, open: @escaping (String) -> Void,
         close: @escaping () -> Void) {
        _request = State(initialValue: .init(scope: scope, query: ""))
        self.isActive = isActive
        self.open = open
        self.close = close
    }

    var body: some View {
        let current = request
        let paths = isActive() ? response?.paths(for: current) ?? [] : []
        let opening = pending
        VStack(alignment: .leading, spacing: 10) {
            TextField("Find a workspace file", text: Binding(
                get: { request.query },
                set: { query in
                    request = .init(scope: request.scope, query: query)
                    selection = 0
                    response = nil
                    failure = nil
                    pending = nil
                }
            ))
            .focused($queryFocused)
            .onSubmit {
                if paths.indices.contains(selection) { activate(paths[selection], for: current) }
            }
            .onKeyPress(.upArrow) {
                selection = IDEProjectFileSearch.movedSelection(selection, by: -1, count: paths.count)
                return .handled
            }
            .onKeyPress(.downArrow) {
                selection = IDEProjectFileSearch.movedSelection(selection, by: 1, count: paths.count)
                return .handled
            }

            if !paths.isEmpty {
                results(paths, for: current)
            }
            if let failure {
                Text(failure).foregroundStyle(.secondary)
            } else if pending != nil {
                ProgressView("Opening file…")
            } else if let response {
                if paths.isEmpty {
                    Text("No matching files.").foregroundStyle(.secondary)
                }
                if response.isLimited {
                    Text("Showing a limited set of files.").foregroundStyle(.secondary)
                }
            } else {
                ProgressView("Finding files…")
            }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel, action: close)
                    .keyboardShortcut(.cancelAction)
            }
        }
        .padding(16)
        .frame(width: 500)
        .onAppear { queryFocused = true }
        .task(id: current) {
            do {
                let result = try await IDEProjectFileSearch.search(current)
                guard !Task.isCancelled, request == current, isActive() else { return }
                response = result
            } catch {
                guard !Task.isCancelled, request == current, isActive() else { return }
                failure = "This workspace could not be searched."
            }
        }
        .task(id: opening) {
            guard let opening, let response else { return }
            let path = await response.openPath(opening.path, for: opening.request)
            guard !Task.isCancelled, request == opening.request, pending == opening, isActive() else { return }
            pending = nil
            if let path {
                open(path)
            } else {
                failure = "This file is no longer available in the workspace."
            }
        }
    }

    private func activate(_ path: String, for current: IDEProjectFileSearch.Request) {
        guard request == current, pending == nil, isActive() else { return }
        failure = nil
        pending = Activation(request: current, path: path)
    }

    private func results(_ paths: [String], for current: IDEProjectFileSearch.Request) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    ForEach(Array(paths.enumerated()), id: \.element) { offset, path in
                        Button { activate(path, for: current) } label: {
                            Text(verbatim: path)
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(6)
                                .background(offset == selection ? Chrome.accent.opacity(0.16) : .clear,
                                            in: .rect(cornerRadius: 6))
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(offset == selection ? .isSelected : [])
                        .id(path)
                    }
                }
            }
            .frame(maxHeight: 300)
            .onChange(of: selection) { _, offset in
                if paths.indices.contains(offset) { proxy.scrollTo(paths[offset]) }
            }
        }
    }
}
