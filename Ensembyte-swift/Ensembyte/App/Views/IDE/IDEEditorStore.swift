/**
 * [INPUT]: Uses authorized IDE file reads, revision-checked writes, and workspace-scoped recovery.
 * [OUTPUT]: Tracks workspace tabs and editor buffers and exports legacy drafts without adopting their paths.
 * [POS]: The application coordinator for IDE editor buffer state.
 * [PROTOCOL]: Update this header on change, then check AGENTS.md
 */
import Foundation
import Observation

/// The IDE pane's editor buffers and selection. Owned by `AppModel` so the
/// open files survive the pane toggling. The open files, dirty flags and
/// drift marks persist across launches through
/// `IDEEditorStore+Persistence.swift` through a coalesced recovery snapshot.
@MainActor
@Observable
final class IDEEditorStore {
    struct WorkspaceTabs: Codable, Sendable {
        var paths: [String] = []
        var selected: String?
    }

    enum DiskAvailability: Equatable {
        case available, missing, unavailable
    }

    /// A file open in the code view: its current text, the disk state its last
    /// load or save matched, and the last observed disk state.
    struct OpenFile: Identifiable {
        var workspace: String?
        /// The file's path; also the buffer's identity.
        let path: String
        /// The buffer's current text.
        var text: String
        /// The `IDEFileIO.snapshot` of the disk state the text last matched, after a load or save.
        var savedSnapshot: String?
        /// The last observed `IDEFileIO.snapshot` of the file on disk.
        var diskSnapshot: String?
        /// The text as it stood when the buffer last loaded or saved; the user
        /// has typed when `text` and this differ.
        var editedText: String
        /// A disk drift has landed while the buffer is being edited.
        var hasDiskChange: Bool = false
        var diskAvailability: DiskAvailability = .available

        var id: String { path }

        /// Dirty means the user typed, or the buffer's text has diverged from
        /// the disk state it was last saved against.
        var isDirty: Bool {
            hasDiskChange || diskSnapshot != savedSnapshot || text != editedText
        }
    }

    @ObservationIgnored let stateDirectory: URL?
    @ObservationIgnored private var conflictWrites: Set<String> = []
    @ObservationIgnored var recoveryLoaded = false
    @ObservationIgnored var recoveryBlocked = false
    @ObservationIgnored var recoveryNeedsWrite = false
    @ObservationIgnored var recoveryLoadTask: Task<Void, Never>?
    @ObservationIgnored var recoveryWriteTask: Task<Void, Never>?

    init(stateDirectory: URL? = nil) {
        self.stateDirectory = stateDirectory
    }

    var openFiles: [OpenFile] = []
    var selectedPath: String?
    var workspaceTabs: [String: WorkspaceTabs] = [:]
    var recoveryError: String?

    func isDirty(_ path: String, workspace: String) -> Bool {
        openFile(at: path, workspace: workspace)?.isDirty ?? false
    }

    func openFile(at path: String, workspace: String) -> OpenFile? {
        guard let index = bufferIndex(for: path, workspace: workspace) else { return nil }
        return openFiles[index]
    }

    func displayedFile(at path: String, workspace: String) -> OpenFile? {
        guard let buffer = openFile(at: path, workspace: workspace) else { return nil }
        do {
            _ = try WorkspaceFileAccess(root: workspace).authorize(path, operation: .read)
            return buffer
        } catch WorkspaceFileAccess.Failure.missing {
            return buffer
        } catch {
            return nil
        }
    }

    private func bufferIndex(for path: String, workspace: String) -> Int? {
        let scope = Self.workspaceScope(workspace)
        return openFiles.firstIndex { $0.path == path && $0.workspace == scope }
    }

    private static func workspaceScope(_ workspace: String) -> String {
        URL(fileURLWithPath: workspace).standardizedFileURL.path
    }

    func tabs(in workspace: String) -> WorkspaceTabs {
        workspaceTabs[Self.workspaceScope(workspace)] ?? WorkspaceTabs()
    }

    func selectRelativeTab(_ direction: Int, workspace: String) {
        let scope = Self.workspaceScope(workspace)
        guard var tabs = workspaceTabs[scope], !tabs.paths.isEmpty, direction != 0 else { return }
        let next: Int
        if let current = tabs.selected.flatMap(tabs.paths.firstIndex(of:)) {
            next = (current + direction.signum() + tabs.paths.count) % tabs.paths.count
        } else {
            next = direction < 0 ? tabs.paths.count - 1 : 0
        }
        tabs.selected = tabs.paths[next]
        workspaceTabs[scope] = tabs
        selectedPath = tabs.selected
        persistState()
    }

    func closeTab(_ path: String, workspace: String) {
        let scope = Self.workspaceScope(workspace)
        guard var tabs = workspaceTabs[scope], let index = tabs.paths.firstIndex(of: path) else { return }
        tabs.paths.remove(at: index)
        if tabs.selected == path {
            tabs.selected = tabs.paths.indices.contains(index) ? tabs.paths[index] : tabs.paths.last
        }
        workspaceTabs[scope] = tabs.paths.isEmpty ? nil : tabs
        if selectedPath == path { selectedPath = tabs.selected }
        if let buffer = bufferIndex(for: path, workspace: scope),
           !openFiles[buffer].isDirty, !conflictWrites.contains(path) {
            openFiles.remove(at: buffer)
        }
        persistState()
    }

    func recoverableDrafts(workspace: String) -> [OpenFile] {
        let scope = Self.workspaceScope(workspace)
        return openFiles.filter { $0.workspace == scope && $0.isDirty }.sorted { $0.path < $1.path }
    }

    func legacyDraftPaths(workspace: String) -> [String] {
        let root = URL(fileURLWithPath: workspace).standardizedFileURL.pathComponents
        return openFiles.filter { file in
            guard file.workspace == nil, file.isDirty, file.path.hasPrefix("/") else { return false }
            let path = URL(fileURLWithPath: file.path).standardizedFileURL.pathComponents
            return path.count > root.count && path.starts(with: root)
        }.map(\.path).sorted()
    }

    func updateText(_ text: String, at path: String, workspace: String) {
        guard let index = bufferIndex(for: path, workspace: workspace),
              openFiles[index].text != text else { return }
        openFiles[index].text = text
        persistState()
    }

    /// Loads `path` into a buffer and selects it. An already open file just
    /// re-selects; a file that cannot be read (binary or not text) is not opened.
    func open(_ path: String, workspace: String) async {
        await loadState()
        guard await loadBuffer(path, workspace: workspace), !Task.isCancelled else { return }
        let scope = Self.workspaceScope(workspace)
        var tabs = workspaceTabs[scope] ?? WorkspaceTabs()
        if !tabs.paths.contains(path) { tabs.paths.append(path) }
        tabs.selected = path
        workspaceTabs[scope] = tabs
        selectedPath = path
        persistState()
    }

    func loadTabContents(_ path: String, workspace: String) async {
        guard tabs(in: workspace).paths.contains(path) else { return }
        _ = await loadBuffer(path, workspace: workspace, requiresOpenTab: true)
    }

    private func loadBuffer(_ path: String, workspace: String, requiresOpenTab: Bool = false) async -> Bool {
        guard !Task.isCancelled else { return false }
        if bufferIndex(for: path, workspace: workspace) != nil {
            return displayedFile(at: path, workspace: workspace) != nil
        }
        guard let opened = await IDEFileIO.loadTextFile(path, workspace: workspace), !Task.isCancelled else { return false }
        if requiresOpenTab, !tabs(in: workspace).paths.contains(path) { return false }
        if bufferIndex(for: path, workspace: workspace) != nil { return true }
        let text = opened.text
        let snapshot = opened.snapshot
        openFiles.append(OpenFile(
            workspace: Self.workspaceScope(workspace),
            path: path,
            text: text,
            savedSnapshot: snapshot,
            diskSnapshot: snapshot,
            editedText: text
        ))
        return true
    }

    func belongsToWorkspace(_ path: String, workspace: String) -> Bool {
        (try? WorkspaceFileAccess(root: workspace).authorize(path, operation: .read)) != nil
    }

    /// Writes the buffer's text to disk. Returns nil on success, or a short
    /// failure string the view can show; a failed write leaves the buffer dirty.
    @discardableResult
    func save(_ path: String, workspace: String) async -> String? {
        guard let buffer = openFile(at: path, workspace: workspace) else {
            return "The file is no longer open."
        }
        guard conflictWrites.insert(path).inserted else { return "This file is already saving." }
        defer { conflictWrites.remove(path) }
        do {
            let result = try await IDEFileIO.save(
                text: buffer.text, to: path, workspace: workspace, matching: buffer.savedSnapshot
            )
            if let index = bufferIndex(for: path, workspace: workspace) {
                switch result {
                case .saved(let disk):
                    openFiles[index].diskAvailability = disk == nil ? .unavailable : .available
                    recordSave(buffer.text, disk: disk, index: index)
                case .drifted(let disk):
                    openFiles[index].diskAvailability = .available
                    openFiles[index].diskSnapshot = disk.snapshot
                    openFiles[index].hasDiskChange = true
                    persistState()
                    return "The file changed on disk. Review the changes before saving."
                }
            }
            return nil
        } catch WorkspaceFileAccess.Failure.missing {
            if let index = bufferIndex(for: path, workspace: workspace) {
                openFiles[index].diskAvailability = .missing
            }
            return "This file is missing. Use Save Copy to keep your edits."
        } catch WorkspaceFileAccess.Failure.unavailable {
            if let index = bufferIndex(for: path, workspace: workspace) {
                openFiles[index].diskAvailability = .unavailable
            }
            return "This file could not be read. Use Save Copy to keep your edits."
        } catch {
            return error.localizedDescription
        }
    }

    private func recordSave(_ text: String, disk: IDEFileIO.OpenedFile?, index: Int) {
        let matchesWrittenText = disk?.text == text
        openFiles[index].editedText = text
        openFiles[index].savedSnapshot = matchesWrittenText ? disk?.snapshot : nil
        openFiles[index].diskSnapshot = disk?.snapshot
        openFiles[index].hasDiskChange = !matchesWrittenText
        persistState()
    }

    func saveCopy(of source: String, to destination: String, workspace: String) async throws {
        guard let buffer = openFile(at: source, workspace: workspace) else {
            throw WorkspaceFileAccess.Failure.missing
        }
        let text = buffer.text
        try await IDEFileIO.saveCopy(text: text, to: destination, workspace: workspace)
    }

    func saveLegacyCopy(of source: String, to destination: String, workspace: String) async throws {
        guard legacyDraftPaths(workspace: workspace).contains(source),
              let buffer = openFiles.first(where: { $0.workspace == nil && $0.path == source && $0.isDirty }) else {
            throw WorkspaceFileAccess.Failure.missing
        }
        try await IDEFileIO.saveCopy(text: buffer.text, to: destination, workspace: workspace, recovering: source)
    }

    func reviewConflict(at path: String, workspace: String) async throws -> IDEFileIO.ConflictReview {
        guard let buffer = openFile(at: path, workspace: workspace) else {
            throw WorkspaceFileAccess.Failure.missing
        }
        return try await IDEFileIO.reviewConflict(
            at: path, workspace: workspace, base: buffer.editedText, draft: buffer.text
        )
    }

    private func reviewedBufferIndex(_ review: IDEFileIO.ConflictReview) throws -> Int {
        guard let index = bufferIndex(for: review.path, workspace: review.workspace),
              openFiles[index].text == review.draft,
              openFiles[index].editedText == review.base else {
            throw WorkspaceFileAccess.Failure.changed
        }
        return index
    }

    func overwriteReviewedConflict(_ review: IDEFileIO.ConflictReview) async throws {
        _ = try reviewedBufferIndex(review)
        guard conflictWrites.insert(review.path).inserted else { throw WorkspaceFileAccess.Failure.changed }
        defer { conflictWrites.remove(review.path) }
        let disk = try await IDEFileIO.applyReviewedOverwrite(review)
        if let index = bufferIndex(for: review.path, workspace: review.workspace) {
            openFiles[index].diskAvailability = disk == nil ? .unavailable : .available
            recordSave(review.draft, disk: disk, index: index)
        }
    }

    func reloadReviewedConflict(_ review: IDEFileIO.ConflictReview) async throws {
        let disk = try await IDEFileIO.loadReviewedVersion(review)
        let index = try reviewedBufferIndex(review)
        guard !conflictWrites.contains(review.path) else { throw WorkspaceFileAccess.Failure.changed }
        openFiles[index].text = disk.text
        openFiles[index].diskAvailability = .available
        recordSave(disk.text, disk: disk, index: index)
    }

    /// Takes a fresh `IDEFileIO.snapshot` of every open file. A drift under a
    /// buffer the user is editing is flagged for the banner; a clean buffer
    /// silently takes the new text, so an agent's write lands without
    /// bothering it.
    func checkDiskDrift(workspace: String) async {
        let scope = Self.workspaceScope(workspace)
        let buffers = openFiles.filter { $0.workspace == scope }
        var changed = false
        for buffer in buffers {
            if Task.isCancelled { break }
            let observation = await IDEFileIO.observeDisk(buffer.path, workspace: workspace)
            guard !Task.isCancelled,
                  let index = bufferIndex(for: buffer.path, workspace: workspace),
                  !conflictWrites.contains(buffer.path),
                  openFiles[index].diskSnapshot == buffer.diskSnapshot else { continue }
            let opened: IDEFileIO.OpenedFile
            switch observation {
            case .opened(let file):
                openFiles[index].diskAvailability = .available
                opened = file
            case .missing:
                openFiles[index].diskAvailability = .missing
                continue
            case .unavailable:
                openFiles[index].diskAvailability = .unavailable
                continue
            }
            guard opened.snapshot != buffer.diskSnapshot else { continue }
            changed = true
            let fresh = opened.snapshot
            if openFiles[index].isDirty {
                openFiles[index].diskSnapshot = fresh
                openFiles[index].hasDiskChange = true
            } else {
                openFiles[index].text = opened.text
                openFiles[index].editedText = opened.text
                // The buffer matches the new disk state again, so its saved
                // mark follows it and it reads as not dirty.
                openFiles[index].savedSnapshot = fresh
                openFiles[index].diskSnapshot = fresh
            }
        }
        if changed { persistState() }
    }
}
