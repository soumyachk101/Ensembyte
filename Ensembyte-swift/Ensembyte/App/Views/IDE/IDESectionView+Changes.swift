/**
 * [INPUT]: Uses Git working changes, persisted tool edits, IDEEditorStore, and IDEHunkReview.
 * [OUTPUT]: Previews workspace diffs and offers decisions for exact AI hunks.
 * [POS]: Binds the Changes tab's displayed file revision to the active workspace and thread.
 * [PROTOCOL]: Update this header on change, then check AGENTS.md
 */
import Foundation
import SwiftUI

nonisolated enum IDEAccessibility {
    static func directoryValue(isExpanded: Bool) -> String {
        isExpanded ? "Expanded" : "Collapsed"
    }

    static func fileValue(isDirty: Bool) -> String {
        isDirty ? "Unsaved changes" : ""
    }

    static func diffLineLabel(_ line: DiffLine) -> String {
        let body = line.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "blank" : line.text
        switch line.kind {
        case .addition: return "Added: \(body)"
        case .deletion: return "Removed: \(body)"
        case .context, .note: return body
        }
    }
}

/// The Changes tab: the working tree's diff, polled every two seconds while
/// on screen. The changed files list with their +/- counts; a tapped file
/// shows its hunks inline, added lines green-tinted, removed red.
struct IDEChangesColumn: View {
    let directory: String
    let store: IDEEditorStore

    @Environment(AppModel.self) private var model
    @State private var files: [DiffFile] = []
    @State private var selectedDiffPath: String?
    @State private var hasLoaded = false
    @State private var reviews: [Int: IDEHunkReview.Review] = [:]
    @State private var accepted: [Int: IDEHunkReview.Review] = [:]
    @State private var decisionTask: Task<Void, Never>?
    @State private var reviewMessage: String?

    private struct Scope: Equatable {
        let directory: String
        let threadID: UUID?
    }

    private var scope: Scope { Scope(directory: directory, threadID: model.selectedThreadID) }

    private func isCurrent(_ scope: Scope) -> Bool {
        !Task.isCancelled && model.workingDirectory == scope.directory && model.selectedThreadID == scope.threadID
    }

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
        .task(id: scope) {
            let scope = self.scope
            decisionTask?.cancel()
            files = []
            selectedDiffPath = nil
            hasLoaded = false
            reviews = [:]
            accepted = [:]
            reviewMessage = nil
            await store.loadState()
            while !Task.isCancelled {
                await poll(scope)
                try? await Task.sleep(for: .seconds(2))
            }
        }
        .onDisappear { decisionTask?.cancel() }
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
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(files.count) files, plus \(totalAdd) lines, minus \(totalDel) lines")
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
            selectDiffFile(file)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(file.path), plus \(file.additions) lines, minus \(file.deletions) lines")
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
        .accessibilityAction {
            selectDiffFile(file)
        }
    }

    private func selectDiffFile(_ file: DiffFile) {
        guard selectedDiffPath != file.path else { return }
        selectedDiffPath = file.path
        reviews = [:]
        accepted = [:]
        reviewMessage = nil
    }

    private func diffBody(for file: DiffFile) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                if let reviewMessage {
                    Text(reviewMessage)
                        .foregroundStyle(Chrome.secondaryText)
                        .padding(.bottom, 6)
                }
                ForEach(file.hunks) { hunk in
                    HStack {
                        Text(hunk.header)
                            .foregroundStyle(Chrome.secondaryText)
                        if let review = reviews[hunk.id], review.workspace == directory,
                           review.proposal.threadID == model.selectedThreadID {
                            Spacer()
                            if accepted[hunk.id] == review {
                                Text("Accepted").foregroundStyle(Chrome.secondaryText)
                            } else {
                                Button("Accept") { decide(.apply, review: review, hunkID: hunk.id, file: file) }
                                    .accessibilityHint(Text(hunk.header))
                                Button("Reject") { decide(.reject, review: review, hunkID: hunk.id, file: file) }
                                    .accessibilityHint(Text(hunk.header))
                            }
                        }
                    }
                    .disabled(decisionTask != nil)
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
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: IDEAccessibility.diffLineLabel(line)))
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
    private func poll(_ scope: Scope) async {
        let selectedPath = selectedDiffPath
        let git = Git(scope.directory)
        var reviewInput: (root: String, disk: IDEFileIO.OpenedFile)?
        if let selectedPath, !store.recoveryBlocked,
           let root = try? await git.repositoryRoot().path,
           let path = IDEHunkReview.targetPath(selectedPath, repositoryRoot: root),
           let disk = await IDEFileIO.loadTextFile(path, workspace: scope.directory) {
            reviewInput = (root, disk)
        }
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

        var prepared: [Int: IDEHunkReview.Review] = [:]
        if let reviewInput, let file = parsed.first(where: { $0.path == selectedPath }),
           isCurrent(scope), let proposals = proposals(in: scope), !proposals.isEmpty,
           await hasUnstagedReviewPath(file.path, git: git) {
            prepared = (try? await IDEHunkReview.prepareDisplayed(
                file, repositoryRoot: reviewInput.root, workspace: scope.directory, proposals: proposals,
                matching: reviewInput.disk
            )) ?? [:]
        }

        guard isCurrent(scope) else { return }
        if let selectedDiffPath, !parsed.contains(where: { $0.path == selectedDiffPath }) {
            self.selectedDiffPath = nil
        }
        reviews = selectedPath == selectedDiffPath ? prepared : [:]
        accepted = accepted.filter { reviews[$0.key] == $0.value }
        files = parsed
        hasLoaded = true
    }

    private func proposals(in scope: Scope) -> [IDEHunkReview.Proposal]? {
        guard let threadID = scope.threadID, isCurrent(scope),
              let thread = model.thread(threadID), !thread.isArchived else { return nil }
        let runtime = model.runtime(for: threadID)
        guard !runtime.isLoadingHistory, !runtime.isRunning, !runtime.hasWorkingHeads, !runtime.isReverting else { return nil }
        return runtime.entries.flatMap { entry -> [IDEHunkReview.Proposal] in
            guard let turnID = entry.turnID, case .tool(let tool) = entry.item.content else { return [] }
            return tool.edits.enumerated().map { index, edit in
                var evidence = edit
                if tool.status != .completed { evidence.diff = nil }
                return IDEHunkReview.Proposal(
                    threadID: threadID, turnID: turnID, itemID: entry.id, editIndex: index, edit: evidence
                )
            }
        }
    }

    private func hasUnstagedReviewPath(_ path: String, git: Git) async -> Bool {
        guard let staged = try? await git.output([
            "diff", "--cached", "--name-only", "-z", "--no-renames", "--no-ext-diff",
        ]) else { return false }
        return !staged.split(separator: "\0").contains { String($0).caseInsensitiveCompare(path) == .orderedSame }
    }

    private func decide(_ decision: IDEHunkReview.Decision, review: IDEHunkReview.Review, hunkID: Int, file: DiffFile) {
        guard decisionTask == nil else { return }
        let scope = self.scope
        reviewMessage = nil
        decisionTask = Task { @MainActor in
            defer { decisionTask = nil }
            let git = Git(scope.directory)
            let root = try? await git.repositoryRoot().path
            let changes = await git.workingChanges()
            let current = DiffParser.parse(changes.patch).first { $0.path == file.path }
            let unstaged = await hasUnstagedReviewPath(file.path, git: git)
            guard isCurrent(scope), selectedDiffPath == file.path else { return }
            guard let root, IDEHunkReview.targetPath(file.path, repositoryRoot: root) == review.path,
                  unstaged, let current, current.change == file.change, current.oldPath == file.oldPath,
                  current.isBinary == file.isBinary, current.hunks == file.hunks,
                  reviews[hunkID] == review, let proposals = proposals(in: scope) else {
                reviewMessage = "The hunk changed. Review the latest diff."
                return
            }
            guard !store.recoveryBlocked, !hasDirtyBuffer(for: review) else {
                reviewMessage = "Resolve the file’s editor draft before reviewing this hunk."
                return
            }
            do {
                try IDEHunkReview.decide(decision, review: review, workspace: scope.directory, proposals: proposals)
                switch decision {
                case .apply:
                    accepted[hunkID] = review
                case .reject:
                    reviews = [:]
                    await poll(scope)
                }
            } catch {
                reviewMessage = error.localizedDescription
            }
        }
    }

    private func hasDirtyBuffer(for review: IDEHunkReview.Review) -> Bool {
        let access = WorkspaceFileAccess(root: review.workspace)
        guard let target = try? access.authorize(review.path, operation: .read) else { return true }
        return store.openFiles.contains { buffer in
            guard buffer.isDirty else { return false }
            if buffer.path.caseInsensitiveCompare(review.path) == .orderedSame { return true }
            guard let url = try? access.authorize(buffer.path, operation: .read) else { return false }
            return url.path.caseInsensitiveCompare(target.path) == .orderedSame
        }
    }
}
