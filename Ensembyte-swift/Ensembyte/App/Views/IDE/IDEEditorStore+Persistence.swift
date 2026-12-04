/**
 * [INPUT]: Uses editor buffers, their workspace scopes, and app-private storage.
 * [OUTPUT]: Loads draft recovery and serializes bounded atomic background writes.
 * [POS]: Preserves unreadable recovery and keeps file I/O off the main actor.
 * [PROTOCOL]: Update this header on change, then check AGENTS.md
 */
import Foundation

/// The IDE pane's persisted editor state: the open buffers and the selection,
/// one file on disk under `StoragePaths.directory("ide")`.
struct IDEPaneState: Codable, Sendable {
    var files: [FileState]
    var selectedPath: String?
    var workspaceTabs: [String: IDEEditorStore.WorkspaceTabs]? = nil

    /// One `OpenFile`'s fields, mirrored 1:1 for the buffer.
    struct FileState: Codable, Sendable {
        var workspace: String?
        var path: String
        var text: String
        var savedSnapshot: String?
        var diskSnapshot: String?
        var editedText: String
        var hasDiskChange: Bool
    }
}

extension IDEEditorStore {
    private var stateURL: URL {
        let directory = stateDirectory ?? StoragePaths.root.appendingPathComponent("ide", isDirectory: true)
        return directory.appendingPathComponent("editorState.json")
    }

    func loadState() async {
        guard !recoveryLoaded else { return }
        if let recoveryLoadTask {
            await recoveryLoadTask.value
            return
        }
        let url = stateURL
        let task = Task { [weak self] in
            let result = await IDERecoveryFile.read(url)
            guard let self else { return }
            switch result {
            case .missing:
                break
            case .snapshot(let state):
                restore(state)
            case .preserved(let reason):
                recoveryBlocked = true
                recoveryError = reason
            }
            recoveryLoaded = true
            recoveryLoadTask = nil
        }
        recoveryLoadTask = task
        await task.value
    }

    private func restore(_ state: IDEPaneState) {
        openFiles = state.files.map { file in
            OpenFile(
                workspace: file.workspace,
                path: file.path,
                text: file.text,
                savedSnapshot: file.savedSnapshot,
                diskSnapshot: file.diskSnapshot,
                editedText: file.editedText,
                hasDiskChange: file.hasDiskChange
            )
        }
        selectedPath = state.selectedPath
        if let saved = state.workspaceTabs {
            workspaceTabs = saved.mapValues { tabs in
                var found: Set<String> = []
                let paths = tabs.paths.filter { found.insert($0).inserted }
                let selected = tabs.selected.flatMap { paths.contains($0) ? $0 : nil } ?? paths.last
                return WorkspaceTabs(paths: paths, selected: selected)
            }
        } else {
            for file in state.files {
                guard let workspace = file.workspace else { continue }
                var tabs = workspaceTabs[workspace] ?? WorkspaceTabs()
                if !tabs.paths.contains(file.path) { tabs.paths.append(file.path) }
                if tabs.selected == nil || file.path == state.selectedPath { tabs.selected = file.path }
                workspaceTabs[workspace] = tabs
            }
        }
    }

    func persistState() {
        guard recoveryLoaded, !recoveryBlocked else { return }
        recoveryNeedsWrite = true
        guard recoveryWriteTask == nil else { return }
        recoveryWriteTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(200))
            await self?.writePendingRecovery()
        }
    }

    var hasPendingRecovery: Bool { recoveryWriteTask != nil }

    func flushRecovery() async {
        await recoveryWriteTask?.value
    }

    private func writePendingRecovery() async {
        defer { recoveryWriteTask = nil }
        // A mutation during a write sets the flag again. The same task publishes the next snapshot.
        while recoveryNeedsWrite {
            recoveryNeedsWrite = false
            let state = IDEPaneState(
                files: openFiles.filter(\.isDirty).map { file in
                    IDEPaneState.FileState(
                        workspace: file.workspace,
                        path: file.path,
                        text: file.text,
                        savedSnapshot: file.savedSnapshot,
                        diskSnapshot: file.diskSnapshot,
                        editedText: file.editedText,
                        hasDiskChange: file.hasDiskChange
                    )
                },
                selectedPath: selectedPath,
                workspaceTabs: workspaceTabs
            )
            recoveryError = await IDERecoveryFile.write(state, to: stateURL)
        }
    }
}

private enum IDERecoveryFile {
    private static let byteLimit = 32 * 1_024 * 1_024
    private static let tooLarge = "Editor drafts exceed the recovery limit. Save a file to free space."

    enum LoadResult: Sendable {
        case missing
        case snapshot(IDEPaneState)
        case preserved(String)
    }

    @concurrent
    static func read(_ url: URL) async -> LoadResult {
        do {
            let file = try FileHandle(forReadingFrom: url)
            defer { try? file.close() }
            var data = Data()
            while data.count <= byteLimit,
                  let chunk = try file.read(upToCount: min(64 * 1_024, byteLimit + 1 - data.count)),
                  !chunk.isEmpty {
                data.append(chunk)
            }
            guard data.count <= byteLimit else {
                return .preserved("The editor recovery file exceeds its size limit. It was preserved. Save new drafts as separate files.")
            }
            return .snapshot(try JSONDecoder().decode(IDEPaneState.self, from: data))
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            return .missing
        } catch let error as POSIXError where error.code == .ENOENT {
            return .missing
        } catch {
            return .preserved("The editor recovery file could not be read. It was preserved. Save new drafts as separate files.")
        }
    }

    @concurrent
    static func write(_ state: IDEPaneState, to url: URL) async -> String? {
        var budget = byteLimit
        for file in state.files {
            let fields = [file.path, file.text, file.editedText, file.workspace ?? "",
                          file.savedSnapshot ?? "", file.diskSnapshot ?? ""]
            for field in fields {
                let size = field.utf8.count
                guard size <= budget else { return tooLarge }
                budget -= size
            }
        }
        for (workspace, tabs) in state.workspaceTabs ?? [:] {
            for field in [workspace, tabs.selected ?? ""] + tabs.paths {
                let size = field.utf8.count
                guard size <= budget else { return tooLarge }
                budget -= size
            }
        }
        do {
            let data = try JSONEncoder().encode(state)
            guard data.count <= byteLimit else { return tooLarge }
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: url, options: .atomic)
            return nil
        } catch {
            return "Editor drafts could not be saved for recovery. Save the files before closing."
        }
    }
}
