/**
 * [INPUT]: Uses authorized IDE file reads, revision-checked writes, and persisted buffers.
 * [OUTPUT]: Tracks open files, disk changes, and user-confirmed saves for the selected workspace.
 * [POS]: The application coordinator for IDE editor buffer state.
 * [PROTOCOL]: Update this header on change, then check AGENTS.md
 */
import Foundation
import Observation

/// The IDE pane's editor buffers and selection. Owned by `AppModel` so the
/// open files survive the pane toggling. The open files, dirty flags and
/// drift marks persist across launches through
/// `IDEEditorStore+Persistence.swift`, writing on every mutation.
@MainActor
@Observable
final class IDEEditorStore {
    /// A file open in the code view: its current text, the disk state its last
    /// load or save matched, and the last observed disk state.
    struct OpenFile: Identifiable {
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

        var id: String { path }

        /// Dirty means the user typed, or the buffer's text has diverged from
        /// the disk state it was last saved against.
        var isDirty: Bool {
            diskSnapshot != savedSnapshot || text != editedText
        }
    }

    var openFiles: [OpenFile] = []
    var selectedPath: String?

    /// Whether the buffer at `path`, when it is open, is dirty.
    func isDirty(_ path: String) -> Bool {
        openFiles.first { $0.path == path }?.isDirty ?? false
    }

    /// The buffer at `path`, when one is open.
    func openFile(at path: String) -> OpenFile? {
        openFiles.first { $0.path == path }
    }

    /// Loads `path` into a buffer and selects it. An already open file just
    /// re-selects; a file that cannot be read (binary or not text) is not opened.
    func open(_ path: String, workspace: String) {
        guard belongsToWorkspace(path, workspace: workspace) else { return }
        if openFiles.contains(where: { $0.path == path }) {
            selectedPath = path
            persistState()
            return
        }
        guard let opened = IDEFileIO.open(path, workspace: workspace) else { return }
        let text = opened.text
        let snapshot = opened.snapshot
        openFiles.append(OpenFile(
            path: path,
            text: text,
            savedSnapshot: snapshot,
            diskSnapshot: snapshot,
            editedText: text
        ))
        selectedPath = path
        persistState()
    }

    func belongsToWorkspace(_ path: String, workspace: String) -> Bool {
        (try? WorkspaceFileAccess(root: workspace).authorize(path, operation: .read)) != nil
    }

    /// The view's selection, without touching any buffer.
    func select(_ path: String?) {
        selectedPath = path
        persistState()
    }

    /// Writes the buffer's text to disk. Returns nil on success, or a short
    /// failure string the view can show; a failed write leaves the buffer dirty.
    @discardableResult
    func save(_ path: String, workspace: String) -> String? {
        guard let index = openFiles.firstIndex(where: { $0.path == path }) else {
            return "The file is no longer open."
        }
        guard let current = IDEFileIO.open(path, workspace: workspace) else {
            return "The selected workspace no longer grants access to this file."
        }
        guard current.snapshot == openFiles[index].savedSnapshot else {
            openFiles[index].diskSnapshot = current.snapshot
            openFiles[index].hasDiskChange = true
            persistState()
            return "The file changed on disk. Reload it or choose Keep mine before saving."
        }
        do {
            try IDEFileIO.write(text: openFiles[index].text, to: path, workspace: workspace, expecting: current.revision)
        } catch {
            return error.localizedDescription
        }
        let snapshot = IDEFileIO.open(path, workspace: workspace)?.snapshot
        openFiles[index].editedText = openFiles[index].text
        openFiles[index].savedSnapshot = snapshot
        openFiles[index].diskSnapshot = snapshot
        openFiles[index].hasDiskChange = false
        persistState()
        return nil
    }

    /// An inaccessible file leaves the unsaved buffer intact.
    func reload(_ path: String, workspace: String) {
        guard let index = openFiles.firstIndex(where: { $0.path == path }),
              let opened = IDEFileIO.open(path, workspace: workspace) else { return }
        openFiles[index].text = opened.text
        openFiles[index].editedText = opened.text
        openFiles[index].savedSnapshot = opened.snapshot
        openFiles[index].diskSnapshot = opened.snapshot
        openFiles[index].hasDiskChange = false
        persistState()
    }

    /// Dismisses the drift banner without touching the buffer's text: the
    /// edits stay, and the buffer shows as dirty against the newer disk state.
    func keepMine(_ path: String, workspace: String) {
        guard let index = openFiles.firstIndex(where: { $0.path == path }),
              let opened = IDEFileIO.open(path, workspace: workspace),
              opened.snapshot == openFiles[index].diskSnapshot else { return }
        openFiles[index].savedSnapshot = opened.snapshot
        openFiles[index].hasDiskChange = false
        persistState()
    }

    /// Takes a fresh `IDEFileIO.snapshot` of every open file. A drift under a
    /// buffer the user is editing is flagged for the banner; a clean buffer
    /// silently takes the new text, so an agent's write lands without
    /// bothering it.
    func checkDiskDrift(workspace: String) {
        for index in openFiles.indices {
            let path = openFiles[index].path
            guard let opened = IDEFileIO.open(path, workspace: workspace),
                  opened.snapshot != openFiles[index].diskSnapshot else { continue }
            let fresh = opened.snapshot
            if openFiles[index].text != openFiles[index].editedText {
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
        persistState()
    }
}
