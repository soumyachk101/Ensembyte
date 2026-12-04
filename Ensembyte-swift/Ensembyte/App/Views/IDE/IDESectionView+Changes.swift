/**
 * [INPUT]: Uses Git working changes, DiffParser, and RevertPreview line counts.
 * [OUTPUT]: Provides IDEChangesColumn for the current workspace diff.
 * [POS]: Owns the Changes tab's polling and selected diff within IDESectionView.
 * [PROTOCOL]: Update this header on change, then check AGENTS.md
 */
import Foundation
import SwiftUI

/// The Changes tab: the working tree's diff, polled every two seconds while
/// on screen. The changed files list with their +/- counts; a tapped file
/// shows its hunks inline, added lines green-tinted, removed red.
struct IDEChangesColumn: View {
    let directory: String
    let store: IDEEditorStore

    @State private var files: [DiffFile] = []
    @State private var selectedDiffPath: String?
    @State private var hasLoaded = false
    @State private var isPolling = false
    /// The directory the pane is pointed at now: an in-flight poll captures the
    /// one it started against and drops its result once this has moved on.
    @State private var currentDirectory = ""

    @ViewBuilder
    var body: some View {
        Group {
            if files.isEmpty {
                emptyHint(hasLoaded ? "No changes in the working tree" : "Loading changes…")
            } else {
                HStack(spacing: 0) {
                    VStack(spacing: 0) {
                        changesSummary
                        fileList
                    }
                    .frame(width: 220)
                    Rectangle()
                        .fill(Chrome.overlay(0.12))
                        .frame(width: 1)
                    diffDetail
                }
            }
        }
        // The loop runs while the pane is on screen and this tab is selected;
        // the task cancels when the view disappears, so switching tabs stops
        // it, and `isPolling` keeps one poll in flight at a time.
        .task(id: directory) {
            currentDirectory = directory
            while !Task.isCancelled {
                guard !isPolling else { break }
                isPolling = true
                await poll()
                isPolling = false
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }

    /// The list's header line: the grand total of changed files and their
    /// added/removed line counts across the whole working tree.
    private var changesSummary: some View {
        let totalAdd = files.reduce(0) { $0 + $1.additions }
        let totalDel = files.reduce(0) { $0 + $1.deletions }
        return HStack(spacing: 4) {
            Text("\(files.count) files")
                .foregroundStyle(Chrome.secondaryText)
            Text("+\(totalAdd)")
                .foregroundStyle(Color.green)
            Text("−\(totalDel)")
                .foregroundStyle(Color.red)
        }
        .font(.system(size: 11))
        .lineLimit(1)
        .padding(.horizontal, 6)
        .padding(.vertical, 4)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var fileList: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 2) {
                ForEach(files) { file in
                    row(file)
                }
            }
            .padding(6)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    /// The diff on display, looked up from the newest poll by path so the open
    /// detail always shows the file's current hunks instead of a frozen
    /// snapshot; it reads back nil when the path leaves the working tree.
    private var selectedDiff: DiffFile? {
        guard let selectedDiffPath else { return nil }
        return files.first { $0.path == selectedDiffPath }
    }

    private var diffDetail: some View {
        Group {
            if let selectedDiff {
                if selectedDiff.hunks.isEmpty {
                    emptyHint(selectedDiff.isBinary ? "\(selectedDiff.name) is binary." : "No line-by-line diff for \(selectedDiff.name).")
                } else {
                    diffBody(for: selectedDiff)
                }
            } else {
                emptyHint("Select a changed file to see its diff.")
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private func row(_ file: DiffFile) -> some View {
        let isSelected = selectedDiffPath == file.path
        return HStack(spacing: 6) {
            Image(systemName: symbol(for: file))
                .font(.system(size: 11))
                .foregroundStyle(color(for: file))
                .frame(width: 13)
            VStack(alignment: .leading, spacing: 0) {
                Text(file.path)
                    .lineLimit(1)
                    .foregroundStyle(Chrome.primaryText)
                HStack(spacing: 8) {
                    Text("+\(file.additions)")
                        .foregroundStyle(Color.green)
                    Text("−\(file.deletions)")
                        .foregroundStyle(Color.red)
                }
                .font(.system(size: 10, design: .monospaced))
            }
            Spacer(minLength: 0)
        }
        .padding(.vertical, 4)
        .padding(.horizontal, 6)
        .background {
            if isSelected {
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(Chrome.accent.opacity(0.14))
            }
        }
        .contentShape(Rectangle())
        .onTapGesture {
            selectedDiffPath = file.path
        }
        .accessibilityLabel("\(file.path), plus \(file.additions) lines, minus \(file.deletions) lines")
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private func diffBody(for file: DiffFile) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(file.hunks) { hunk in
                    Text(hunk.header)
                        .foregroundStyle(Chrome.secondaryText)
                        .padding(.vertical, 2)
                    ForEach(hunk.lines) { line in
                        diffLine(line)
                    }
                }
            }
            .padding(8)
            .font(.system(size: 12, design: .monospaced))
            .foregroundStyle(Chrome.primaryText)
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func diffLine(_ line: DiffLine) -> some View {
        HStack(spacing: 6) {
            Text(line.kind == .addition ? "+" : (line.kind == .deletion ? "−" : " "))
                .foregroundStyle(
                    line.kind == .addition ? Color.green :
                    (line.kind == .deletion ? Color.red : Color.secondary)
                )
                .fontWeight(.bold)
                .frame(width: 10, alignment: .center)
            Text(line.text.isEmpty ? " " : line.text)
            Spacer(minLength: 0)
        }
        .padding(.vertical, 1)
        .padding(.horizontal, 4)
        .background(
            RoundedRectangle(cornerRadius: 2, style: .continuous)
                .fill(
                    line.kind == .addition ? Color.green.opacity(0.12) :
                    (line.kind == .deletion ? Color.red.opacity(0.12) : Color.clear)
                )
        )
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func symbol(for file: DiffFile) -> String {
        switch file.change {
        case .added: "plus.circle.fill"
        case .deleted: "minus.circle.fill"
        case .renamed: "arrow.right.circle.fill"
        case .modified: "pencil.circle.fill"
        }
    }

    private func color(for file: DiffFile) -> Color {
        switch file.change {
        case .added: .green
        case .deleted: .red
        case .renamed: .blue
        case .modified: .orange
        }
    }

    private func emptyHint(_ text: String) -> some View {
        VStack {
            Spacer()
            Text(text)
                .font(.system(size: 12))
                .foregroundStyle(Chrome.secondaryText)
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// One poll: the patch answers the hunks, the numstat answers the counts a
    /// truncated patch would leave off, and the status-only paths (untracked
    /// files) come in so the list matches what the working tree shows.
    private func poll() async {
        // A thread switch cancels the poll loop but not this in-flight work, so capture the
        // directory this poll started with and re-check it before committing below.
        let startedIn = directory
        let git = Git(directory)
        let changes = await git.workingChanges()
        var parsed = DiffParser.parse(changes.patch)

        let numstatText = (try? await git.output([
            "diff", "HEAD", "--numstat", "-z", "--no-renames", "--no-ext-diff",
        ])) ?? ""
        // The numstat answers the counts a truncated patch would leave off; the
        // helper that already parses `--numstat -z` is reused rather than re-built.
        let counts: [String: RevertPreview.File]
        if let summary = try? RevertPreview(numstat: numstatText) {
            counts = Dictionary(summary.files.map { ($0.path, $0) }, uniquingKeysWith: { _, new in new })
        } else {
            counts = [:]
        }
        if !counts.isEmpty {
            parsed = parsed.map { file in
                var file = file
                if let count = counts[file.path] {
                    file.reportedAdditions = count.additions
                    file.reportedDeletions = count.deletions
                    file.isBinary = count.isBinary
                }
                return file
            }
        }

        let listed = Set(parsed.map(\.path))
        let untracked = changes.summary
            .split(separator: "\n")
            .compactMap { $0.hasPrefix("?? ") ? String($0.dropFirst(3)) : nil }
        parsed += untracked
            .filter { !listed.contains($0) }
            .map { DiffFile(path: $0, change: .added, isBinary: false, hunks: []) }

        // A stale poll from the previous thread's directory must not write onto the new one.
        guard startedIn == currentDirectory else { return }
        if let selectedDiffPath, !parsed.contains(where: { $0.path == selectedDiffPath }) {
            self.selectedDiffPath = nil
        }
        files = parsed
        hasLoaded = true
    }
}
