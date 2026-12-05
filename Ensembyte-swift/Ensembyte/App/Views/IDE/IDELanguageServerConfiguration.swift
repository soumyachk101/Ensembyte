/**
 * [INPUT]: Uses UserDefaults, workspace directory identity, and LanguageServerSession executable inspection.
 * [OUTPUT]: Provides a project-scoped approval store and a native review pane with host-supplied session actions.
 * [POS]: Records the user's executable and arguments before the IDE can request a language server session.
 * [PROTOCOL]: Update this header on change, then check AGENTS.md
 */
import AppKit
import Darwin
import Foundation
import Observation
import SwiftUI

@MainActor
@Observable
final class IDELanguageServerConfigurationStore {
    typealias Executable = LanguageServerSession.ExecutableIdentity

    enum Status: Equatable {
        case unconfigured
        case approved(Executable)
        case disabled(Executable)
        case workspaceChanged
        case executableChanged(Executable)
    }

    nonisolated enum Failure: LocalizedError, Equatable {
        case invalidArguments
        case invalidExecutable
        case workspaceUnavailable
        case workspaceChanged
        case approvalChanged
        case storageLimit

        var errorDescription: String? {
            switch self {
            case .invalidArguments: "Use at most 64 arguments, 4,096 bytes per argument, and 32,768 bytes total. Arguments cannot contain NUL."
            case .invalidExecutable: "Choose a readable executable file. If it changed, review it again."
            case .workspaceUnavailable: "The workspace directory is unavailable."
            case .workspaceChanged: "The workspace directory changed. Review the executable again."
            case .approvalChanged: "The saved approval changed. Review the executable again."
            case .storageLimit: "The language server approval storage limit has been reached. Revoke an approval before saving another."
            }
        }
    }

    nonisolated struct Approval: Sendable {
        fileprivate let record: Record
        fileprivate let previous: Record?

        var executable: Executable { record.selection.executable }
    }

    fileprivate nonisolated struct FileIdentity: Codable, Equatable, Sendable {
        let device: dev_t
        let inode: ino_t
        let birth: Timestamp

        init(_ info: stat) {
            device = info.st_dev
            inode = info.st_ino
            birth = Timestamp(info.st_birthtimespec)
        }
    }

    fileprivate nonisolated struct Timestamp: Codable, Equatable, Sendable {
        let seconds: Int
        let nanoseconds: Int

        init(_ time: timespec) {
            seconds = time.tv_sec
            nanoseconds = time.tv_nsec
        }
    }

    fileprivate nonisolated struct Workspace: Codable, Equatable, Sendable {
        let path: String
        let identity: FileIdentity

        init(_ selectedPath: String) throws {
            guard IDELanguageServerConfigurationStore.isAbsolutePath(selectedPath),
                  let directory = try? WorkspaceDirectory(selectedRoot: selectedPath),
                  let identity = try? directory.withDirectory([], { descriptor in
                      FileIdentity(try WorkspaceDirectory.metadata(descriptor))
                  }) else { throw Failure.workspaceUnavailable }
            path = directory.path
            self.identity = identity
        }
    }

    fileprivate nonisolated struct ExecutableStamp: Codable, Equatable, Sendable {
        let identity: FileIdentity
        let size: off_t
        let modified: Timestamp
        let changed: Timestamp

        init?(_ path: String) {
            let descriptor = Darwin.open(path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW_ANY | O_NONBLOCK)
            guard descriptor >= 0 else { return nil }
            defer { Darwin.close(descriptor) }
            guard let info = try? WorkspaceDirectory.metadata(descriptor),
                  (info.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG),
                  (1...536_870_912).contains(info.st_size), Darwin.access(path, X_OK) == 0 else { return nil }
            identity = FileIdentity(info)
            size = info.st_size
            modified = Timestamp(info.st_mtimespec)
            changed = Timestamp(info.st_ctimespec)
        }
    }

    fileprivate nonisolated struct Selection: Codable, Equatable, Sendable {
        let executable: Executable
        let stamp: ExecutableStamp

        var isCurrent: Bool { ExecutableStamp(executable.path) == stamp }

        func matches(_ other: Executable) -> Bool {
            IDELanguageServerConfigurationStore.sameInvocation(executable, other)
        }

        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.stamp == rhs.stamp && lhs.matches(rhs.executable)
        }
    }

    private struct Scope: Hashable {
        let projectID: UUID
        let path: String
    }

    fileprivate nonisolated struct Record: Codable, Equatable, Sendable {
        let projectID: UUID
        let workspace: Workspace
        let selection: Selection
    }

    static let defaultsKey = "ide.languageServer.approvals.v1"
    private static let maxStorageBytes = 1_048_576
    private static let maxRecordBytes = 262_144
    private static let maxRecords = 128

    private let defaults: UserDefaults
    @ObservationIgnored private var disabled: Set<Scope> = []
    @ObservationIgnored private var cachedData: Data?
    @ObservationIgnored private var cachedRecords: [Scope: Record] = [:]
    private(set) var revision = 0

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    func prepareApproval(projectID: UUID, workspacePath: String, executableURL: URL, arguments: [String]) async throws -> Approval {
        guard Self.validArguments(arguments) else { throw Failure.invalidArguments }
        let workspace = try Workspace(workspacePath)
        let key = Scope(projectID: projectID, path: workspace.path)
        let previous = records()[key]
        let selection = try await Self.inspect(executableURL, arguments: arguments)
        try Task.checkCancellation()
        guard try Workspace(workspacePath) == workspace else { throw Failure.workspaceChanged }
        guard records()[key] == previous else { throw Failure.approvalChanged }
        return Approval(record: Record(projectID: projectID, workspace: workspace, selection: selection), previous: previous)
    }

    func confirm(_ approval: Approval, projectID: UUID, workspacePath: String) throws {
        let workspace = try Workspace(workspacePath)
        let record = approval.record
        guard record.projectID == projectID, record.workspace == workspace else { throw Failure.workspaceChanged }
        let key = Scope(projectID: projectID, path: workspace.path)
        var records = records()
        guard records[key] == approval.previous else { throw Failure.approvalChanged }
        guard record.selection.isCurrent else { throw Failure.invalidExecutable }
        records[key] = record
        try save(records)
        disabled.remove(key)
    }

    func status(projectID: UUID, workspacePath: String) async throws -> Status {
        let workspace = try Workspace(workspacePath)
        let key = Scope(projectID: projectID, path: workspace.path)
        guard let record = records()[key] else { return .unconfigured }
        guard record.workspace == workspace else { return .workspaceChanged }
        let executable = record.selection.executable
        let current = try? await Self.inspect(URL(fileURLWithPath: executable.path), arguments: executable.arguments)
        try Task.checkCancellation()
        guard try Workspace(workspacePath) == workspace else { return .workspaceChanged }
        guard let latest = records()[key] else { return .unconfigured }
        guard latest == record else { throw Failure.approvalChanged }
        guard current == record.selection, record.selection.isCurrent else { return .executableChanged(executable) }
        return disabled.contains(key) ? .disabled(executable) : .approved(executable)
    }

    /// The session also verifies the executable digest independently before launch.
    func isApproved(_ executable: Executable, projectID: UUID, workspacePath: String) -> Bool {
        guard let workspace = try? Workspace(workspacePath) else { return false }
        let key = Scope(projectID: projectID, path: workspace.path)
        guard !disabled.contains(key), let record = records()[key], record.workspace == workspace else { return false }
        return record.selection.matches(executable) && record.selection.isCurrent
    }

    func setEnabled(_ enabled: Bool, projectID: UUID, workspacePath: String) throws {
        let workspace = try Workspace(workspacePath)
        let key = Scope(projectID: projectID, path: workspace.path)
        guard let record = records()[key] else { throw Failure.approvalChanged }
        guard record.workspace == workspace else { throw Failure.workspaceChanged }
        if enabled {
            guard record.selection.isCurrent else { throw Failure.invalidExecutable }
            guard disabled.remove(key) != nil else { return }
        } else {
            guard disabled.insert(key).inserted else { return }
        }
        revision &+= 1
    }

    func remove(projectID: UUID, workspacePath: String) throws {
        let workspace = try Workspace(workspacePath)
        let key = Scope(projectID: projectID, path: workspace.path)
        var records = records()
        guard records.removeValue(forKey: key) != nil else { return }
        try save(records)
        disabled.remove(key)
    }

    private func records() -> [Scope: Record] {
        let data = defaults.data(forKey: Self.defaultsKey)
        guard data != cachedData else { return cachedRecords }
        cachedData = data
        cachedRecords = [:]
        guard let data, data.count <= Self.maxStorageBytes,
              let encoded = try? PropertyListDecoder().decode([Data].self, from: data),
              encoded.count <= Self.maxRecords else { return [:] }
        let decoder = PropertyListDecoder()
        var seen: Set<Scope> = []
        for bytes in encoded where bytes.count <= Self.maxRecordBytes {
            guard let record = try? decoder.decode(Record.self, from: bytes),
                  Self.isAbsolutePath(record.workspace.path), Self.validExecutable(record.selection.executable) else { continue }
            let key = Scope(projectID: record.projectID, path: record.workspace.path)
            if seen.insert(key).inserted {
                cachedRecords[key] = record
            } else {
                cachedRecords.removeValue(forKey: key)
            }
        }
        return cachedRecords
    }

    private func save(_ records: [Scope: Record]) throws {
        guard records.count <= Self.maxRecords else { throw Failure.storageLimit }
        if records.isEmpty {
            defaults.removeObject(forKey: Self.defaultsKey)
            cachedData = nil
        } else {
            let encoder = PropertyListEncoder()
            encoder.outputFormat = .binary
            let encoded = try records.values.map { try encoder.encode($0) }
            guard encoded.allSatisfy({ $0.count <= Self.maxRecordBytes }) else { throw Failure.storageLimit }
            let data = try encoder.encode(encoded)
            guard data.count <= Self.maxStorageBytes else { throw Failure.storageLimit }
            defaults.set(data, forKey: Self.defaultsKey)
            cachedData = data
        }
        cachedRecords = records
        revision &+= 1
    }

    private nonisolated static func isAbsolutePath(_ path: String) -> Bool {
        path.hasPrefix("/") && path.utf8.count <= Int(PATH_MAX) && !path.utf8.contains(0)
    }

    private nonisolated static func validArguments(_ arguments: [String]) -> Bool {
        arguments.count <= 64 && arguments.allSatisfy { $0.utf8.count <= 4_096 && !$0.utf8.contains(0) }
            && arguments.reduce(0) { $0 + $1.utf8.count } <= 32_768
    }

    fileprivate nonisolated static func sameInvocation(_ lhs: Executable, _ rhs: Executable) -> Bool {
        lhs.sha256 == rhs.sha256 && lhs.path.utf8.elementsEqual(rhs.path.utf8)
            && lhs.arguments.elementsEqual(rhs.arguments) { $0.utf8.elementsEqual($1.utf8) }
    }

    private static func validExecutable(_ executable: Executable) -> Bool {
        isAbsolutePath(executable.path) && validArguments(executable.arguments)
            && executable.sha256.utf8.count == 64
            && executable.sha256.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    @concurrent
    private nonisolated static func inspect(_ url: URL, arguments: [String]) async throws -> Selection {
        guard url.isFileURL, url.host?.isEmpty != false, isAbsolutePath(url.path),
              let resolved = url.path.withCString({ realpath($0, nil) }) else { throw Failure.invalidExecutable }
        defer { free(resolved) }
        let path = String(cString: resolved)
        guard let before = ExecutableStamp(path) else { throw Failure.invalidExecutable }
        let executable: Executable
        do {
            executable = try Executable.inspect(at: url, arguments: arguments)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw Failure.invalidExecutable
        }
        guard executable.path.utf8.elementsEqual(path.utf8), ExecutableStamp(path) == before else {
            throw Failure.invalidExecutable
        }
        return Selection(executable: executable, stamp: before)
    }
}

struct IDELanguageServerConfigurationPane: View {
    let store: IDELanguageServerConfigurationStore
    let projectID: UUID
    let workspacePath: String
    let isRunning: Bool
    let onStart: @MainActor (IDELanguageServerConfigurationStore.Executable) async throws -> Void
    let onStop: @MainActor () async -> Void

    var body: some View {
        LanguageServerApprovalForm(
            store: store, projectID: projectID, workspacePath: workspacePath,
            isRunning: isRunning, onStart: onStart, onStop: onStop
        )
        .id(Scope(projectID: projectID, workspacePath: workspacePath))
    }

    private struct Scope: Hashable {
        let projectID: UUID
        let workspacePath: String
    }
}

private struct LanguageServerApprovalForm: View {
    typealias Store = IDELanguageServerConfigurationStore

    let store: Store
    let projectID: UUID
    let workspacePath: String
    let isRunning: Bool
    let onStart: @MainActor (Store.Executable) async throws -> Void
    let onStop: @MainActor () async -> Void

    @State private var status: Store.Status?
    @State private var selectedURL: URL?
    @State private var arguments: [String] = []
    @State private var review: Store.Approval?
    @State private var request: Request?
    @State private var statusError: String?
    @State private var actionError: String?

    private struct Request {
        enum Action {
            case review(URL, [String])
            case start(Store.Executable)
            case stop
            case revoke
        }

        let id = UUID()
        let action: Action
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                Text("Language Server").font(.headline)
                statusView
                if let error = actionError ?? statusError {
                    Text(verbatim: error).foregroundStyle(.red)
                }
                if let review {
                    Text("Review the executable and arguments before saving approval.")
                    invocation(review.executable)
                    HStack {
                        Button("Back to Arguments") { self.review = nil }
                        Button("Save Approval") { confirm(review) }
                            .buttonStyle(.borderedProminent)
                    }
                    .disabled(request != nil || isRunning)
                } else if let selectedURL {
                    argumentEditor(for: selectedURL)
                        .disabled(request != nil || isRunning)
                } else {
                    Button("Choose Executable…", action: chooseExecutable)
                        .disabled(request != nil || isRunning)
                }
                ViewThatFits(in: .horizontal) {
                    HStack { sessionActions }
                    VStack(alignment: .leading) { sessionActions }
                }
                .disabled(request != nil)
                if request != nil {
                    ProgressView().controlSize(.small).accessibilityLabel("Language server action in progress")
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding()
        }
        .task(id: store.revision) { await refreshStatus() }
        .task(id: request?.id) {
            if let request { await perform(request) }
        }
    }

    @ViewBuilder
    private var statusView: some View {
        if let status {
            switch status {
            case .unconfigured:
                Text("Choose an executable to configure a language server for this workspace.")
            case .approved(let executable), .disabled(let executable):
                if selectedURL == nil { invocation(executable) }
                if isRunning {
                    Text("Running")
                } else {
                    Text("Starting gives the server access to this workspace.")
                }
            case .workspaceChanged:
                Text("The workspace directory changed. Review the executable again to start it here.")
            case .executableChanged:
                Text("The approved executable changed or is unavailable. Choose and review it again.")
            }
        } else if statusError == nil {
            ProgressView().controlSize(.small).accessibilityLabel("Checking saved approval")
        }
    }

    private func invocation(_ executable: Store.Executable) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Executable").font(.subheadline)
            Text(verbatim: String(reflecting: executable.path))
                .font(.system(.body, design: .monospaced))
                .textSelection(.enabled)
            if executable.arguments.isEmpty {
                Text("No arguments").foregroundStyle(.secondary)
            } else {
                Text("Arguments").font(.subheadline)
                ForEach(executable.arguments.indices, id: \.self) { index in
                    Text(verbatim: String(reflecting: executable.arguments[index]))
                        .font(.system(.body, design: .monospaced))
                        .textSelection(.enabled)
                        .accessibilityLabel("Argument \(index + 1), \(String(reflecting: executable.arguments[index]))")
                }
            }
        }
    }

    private func argumentEditor(for url: URL) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(verbatim: String(reflecting: url.path))
                .font(.system(.body, design: .monospaced))
                .textSelection(.enabled)
            ForEach(arguments.indices, id: \.self) { index in
                HStack {
                    TextField("Argument \(index + 1)", text: $arguments[index])
                        .textFieldStyle(.roundedBorder)
                    Button {
                        arguments.remove(at: index)
                    } label: {
                        Image(systemName: "minus.circle")
                    }
                    .accessibilityLabel("Remove argument \(index + 1)")
                }
            }
            Button("Add Argument") { arguments.append("") }
                .disabled(arguments.count >= 64)
            ViewThatFits(in: .horizontal) {
                HStack { draftActions(for: url) }
                VStack(alignment: .leading) { draftActions(for: url) }
            }
        }
    }

    @ViewBuilder
    private func draftActions(for url: URL) -> some View {
        Button("Choose Executable…", action: chooseExecutable)
        Button("Review Approval") { enqueue(.review(url, arguments)) }
        Button("Cancel", action: clearDraft)
    }

    @ViewBuilder
    private var sessionActions: some View {
        Button("Start") {
            if let startCandidate { enqueue(.start(startCandidate)) }
        }
        .disabled(isRunning || startCandidate == nil || selectedURL != nil)
        Button("Stop") { enqueue(.stop) }
            .disabled(!isRunning)
        if let status, status != .unconfigured {
            Button("Revoke Approval", role: .destructive) { enqueue(.revoke) }
        }
    }

    private var startCandidate: Store.Executable? {
        switch status {
        case .approved(let executable), .disabled(let executable): executable
        default: nil
        }
    }

    private func chooseExecutable() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.prompt = "Choose Executable"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        selectedURL = url
        review = nil
        actionError = nil
    }

    private func clearDraft() {
        selectedURL = nil
        arguments = []
        review = nil
        actionError = nil
    }

    private func confirm(_ approval: Store.Approval) {
        guard !isRunning else { return }
        do {
            try store.confirm(approval, projectID: projectID, workspacePath: workspacePath)
            clearDraft()
        } catch {
            review = nil
            actionError = error.localizedDescription
        }
    }

    private func enqueue(_ action: Request.Action) {
        actionError = nil
        request = Request(action: action)
    }

    private func perform(_ request: Request) async {
        defer { if self.request?.id == request.id { self.request = nil } }
        do {
            try Task.checkCancellation()
            switch request.action {
            case .review(let url, let arguments):
                let approval = try await store.prepareApproval(projectID: projectID, workspacePath: workspacePath,
                                                               executableURL: url, arguments: arguments)
                try Task.checkCancellation()
                review = approval
            case .start(let displayed):
                try await start(displayed)
            case .stop:
                await onStop()
            case .revoke:
                try store.remove(projectID: projectID, workspacePath: workspacePath)
                clearDraft()
                if isRunning { await onStop() }
            }
        } catch is CancellationError {
            return
        } catch {
            guard !Task.isCancelled else { return }
            actionError = error.localizedDescription
        }
    }

    private func start(_ displayed: Store.Executable) async throws {
        let current = try await store.status(projectID: projectID, workspacePath: workspacePath)
        try Task.checkCancellation()
        status = current
        switch current {
        case .approved(let approved):
            guard Store.sameInvocation(displayed, approved) else { throw Store.Failure.approvalChanged }
        case .disabled(let approved):
            guard Store.sameInvocation(displayed, approved) else { throw Store.Failure.approvalChanged }
            try store.setEnabled(true, projectID: projectID, workspacePath: workspacePath)
        case .workspaceChanged: throw Store.Failure.workspaceChanged
        case .executableChanged: throw Store.Failure.invalidExecutable
        case .unconfigured: throw Store.Failure.approvalChanged
        }
        try await onStart(displayed)
    }

    private func refreshStatus() async {
        do {
            let current = try await store.status(projectID: projectID, workspacePath: workspacePath)
            guard !Task.isCancelled else { return }
            status = current
            statusError = nil
        } catch is CancellationError {
            return
        } catch {
            guard !Task.isCancelled else { return }
            status = nil
            statusError = error.localizedDescription
        }
    }
}
