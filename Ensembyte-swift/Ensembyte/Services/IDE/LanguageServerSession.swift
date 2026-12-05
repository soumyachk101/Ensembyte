/**
 * [INPUT]: Uses an approved executable identity, current workspace authorization, and bounded JSON-RPC stdio.
 * [OUTPUT]: Provides workspace-scoped LSP capabilities, versioned document operations, diagnostics, and editor previews.
 * [POS]: Owns the local language server process and checks the editor boundary for every document and definition.
 * [PROTOCOL]: Update this header on change, then check AGENTS.md
 */
import CryptoKit
import Darwin
import Foundation

@MainActor
protocol LanguageServerTransport: AnyObject {
    var onNotification: ((String, JSONValue) -> Void)? { get set }
    var onRequest: ((RPCID, String, JSONValue) -> Void)? { get set }
    var onClose: ((String) -> Void)? { get set }

    func start() throws
    func request(_ method: String, _ params: JSONValue, timeout: Duration?) async throws -> JSONValue
    func notify(_ method: String, _ params: JSONValue)
    func reject(_ id: RPCID)
    func waitForProcessExit(timeout: TimeInterval) async
    func close(reason: String?)
}

extension JSONRPCConnection: LanguageServerTransport {
    func reject(_ id: RPCID) {
        respond(to: id, errorCode: -32601, message: "Method not supported by this client")
    }
}

@MainActor
final class LanguageServerSession {
    nonisolated struct ExecutableIdentity: Codable, Equatable, Sendable {
        let path: String
        let arguments: [String]
        let sha256: String

        /// Capture this value when the user selects an executable. Persist it only after approval.
        static func inspect(at url: URL, arguments: [String] = []) throws -> Self {
            try snapshot(at: url, arguments: arguments).identity
        }

        private static func snapshot(
            at url: URL, arguments: [String]
        ) throws -> (identity: Self, revision: WorkspaceFileAccess.Revision) {
            guard url.isFileURL, url.host?.isEmpty != false,
                  url.path.hasPrefix("/"), !url.path.utf8.contains(0), url.path.utf8.count <= Int(PATH_MAX),
                  arguments.count <= 64,
                  arguments.allSatisfy({ $0.utf8.count <= 4096 && !$0.utf8.contains(0) }),
                  arguments.reduce(0, { $0 + $1.utf8.count }) <= 32_768 else { throw Failure.invalidExecutable }
            guard let canonical = url.path.withCString({ realpath($0, nil) }) else { throw Failure.invalidExecutable }
            defer { free(canonical) }
            let path = String(cString: canonical)
            let descriptor = try openExecutable(path)
            let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
            defer { try? file.close() }
            let metadata = try WorkspaceDirectory.metadata(descriptor)
            guard (metadata.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG),
                  (1...536_870_912).contains(metadata.st_size) else { throw Failure.invalidExecutable }

            let size = Int(metadata.st_size)
            var hash = SHA256()
            var total = 0
            while let chunk = try file.read(upToCount: 256 * 1024), !chunk.isEmpty {
                try Task.checkCancellation()
                total += chunk.count
                guard total <= size else { throw Failure.invalidExecutable }
                hash.update(data: chunk)
            }
            let revision = WorkspaceFileAccess.Revision(metadata)
            var current = stat()
            guard total == size,
                  revision == WorkspaceFileAccess.Revision(try WorkspaceDirectory.metadata(descriptor)),
                  lstat(path, &current) == 0, revision == WorkspaceFileAccess.Revision(current)
            else { throw Failure.invalidExecutable }
            let digest = hash.finalize().map { String(format: "%02x", $0) }.joined()
            return (Self(path: path, arguments: arguments, sha256: digest), revision)
        }

        private static func openExecutable(_ path: String) throws -> Int32 {
            guard Darwin.access(path, X_OK) == 0 else { throw Failure.invalidExecutable }
            let descriptor = Darwin.open(path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW_ANY | O_NONBLOCK)
            guard descriptor >= 0 else { throw Failure.invalidExecutable }
            return descriptor
        }

        fileprivate struct CheckedExecutable: Sendable {
            let url: URL
            let revision: WorkspaceFileAccess.Revision

            func validateBeforeLaunch() throws {
                let descriptor = try ExecutableIdentity.openExecutable(url.path)
                defer { Darwin.close(descriptor) }
                guard let metadata = try? WorkspaceDirectory.metadata(descriptor),
                      WorkspaceFileAccess.Revision(metadata) == revision else { throw Failure.invalidExecutable }
            }
        }

        @concurrent
        fileprivate func validate() async throws -> CheckedExecutable {
            guard path.hasPrefix("/"), !path.utf8.contains(0), path.utf8.count <= Int(PATH_MAX) else {
                throw Failure.invalidExecutable
            }
            let url = URL(fileURLWithPath: path)
            do {
                let current = try Self.snapshot(at: url, arguments: arguments)
                guard current.identity == self else { throw Failure.invalidExecutable }
                return CheckedExecutable(url: url, revision: current.revision)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                throw Failure.invalidExecutable
            }
        }
    }

    struct Capabilities: Equatable, Sendable {
        enum Change: Int, Sendable {
            case none, full, incremental
        }

        let openClose: Bool
        let change: Change
        let hover: Bool
        let definition: Bool
        let completion: Bool

        fileprivate init(_ raw: JSONValue?) throws {
            guard let raw, raw.object != nil else { throw Failure.invalidResponse }
            if let encoding = raw["positionEncoding"], encoding != .string("utf-16") {
                throw Failure.unsupportedPositionEncoding
            }
            let sync = raw["textDocumentSync"]
            if case .int(let kind) = sync {
                change = Change(rawValue: kind) ?? .none
                openClose = change != .none
            } else {
                change = Change(rawValue: sync?["change"]?.lspInteger ?? 0) ?? .none
                openClose = sync?["openClose"]?.bool == true
            }
            hover = Self.supports(raw["hoverProvider"])
            definition = Self.supports(raw["definitionProvider"])
            completion = Self.supports(raw["completionProvider"])
        }

        private static func supports(_ raw: JSONValue?) -> Bool {
            raw?.bool == true || raw?.object != nil
        }
    }

    /// LSP positions are zero-based and count UTF-16 code units within each line.
    struct Position: Equatable, Sendable {
        let line: Int
        let character: Int

        init(line: Int, character: Int) {
            self.line = line
            self.character = character
        }

        fileprivate init?(_ raw: JSONValue?) {
            guard let line = raw?["line"]?.lspInteger,
                  let character = raw?["character"]?.lspInteger else { return nil }
            self.init(line: line, character: character)
        }

        fileprivate var isValid: Bool {
            (0...Int(Int32.max)).contains(line) && (0...Int(Int32.max)).contains(character)
        }

        fileprivate var json: JSONValue { ["line": .int(line), "character": .int(character)] }

        fileprivate static func end(of text: String) -> Self {
            var line = 0
            var character = 0
            var afterCR = false
            for unit in text.utf16 {
                if unit == 13 || unit == 10 {
                    if unit == 13 || !afterCR { line += 1 }
                    character = 0
                } else {
                    character += 1
                }
                afterCR = unit == 13
            }
            return Self(line: line, character: character)
        }
    }

    struct TextRange: Equatable, Sendable {
        let start: Position
        let end: Position

        init(start: Position, end: Position) {
            self.start = start
            self.end = end
        }

        fileprivate init?(_ raw: JSONValue?) {
            guard let start = Position(raw?["start"]), let end = Position(raw?["end"]),
                  start.line < end.line || (start.line == end.line && start.character <= end.character)
            else { return nil }
            self.init(start: start, end: end)
        }
    }

    /// Keep the latest token for each editor buffer. An edit returns a replacement token.
    struct Document: Hashable, Sendable {
        let url: URL
        let version: Int
        fileprivate let generation: UUID

        fileprivate var identifier: JSONValue { ["uri": .string(url.absoluteString)] }
        fileprivate var versionedIdentifier: JSONValue {
            ["uri": .string(url.absoluteString), "version": .int(version)]
        }
    }

    struct Diagnostic: Equatable, Sendable {
        let range: TextRange
        let message: String
        let severity: Int?
        let source: String?
    }

    struct DiagnosticUpdate: Equatable, Sendable {
        let document: Document
        let diagnostics: [Diagnostic]
    }

    struct Hover: Equatable, Sendable {
        let contents: [String]
        let range: TextRange?
    }

    struct Definition: Equatable, Sendable {
        let url: URL
        let range: TextRange
    }

    struct TextEditPreview: Equatable, Sendable {
        let range: TextRange
        let newText: String
    }

    struct CompletionItem: Equatable, Sendable {
        let label: String
        let detail: String?
        let documentation: String?
        let insertText: String
        let replacement: TextEditPreview?
        let additionalEdits: [TextEditPreview]
    }

    struct Completion: Equatable, Sendable {
        let isIncomplete: Bool
        let items: [CompletionItem]
    }

    nonisolated enum Failure: LocalizedError, Equatable, Sendable {
        case invalidExecutable, unauthorizedWorkspace, alreadyRunning, notRunning, invalidDocument
        case staleDocument, unsupportedFeature, unsupportedPositionEncoding, invalidResponse
        case transportFailure, timedOut, requestFailed(code: Int)

        var errorDescription: String? {
            switch self {
            case .invalidExecutable: "The approved language server executable is unavailable or has changed."
            case .unauthorizedWorkspace: "The active workspace is no longer authorized."
            case .alreadyRunning: "A language server session is already active."
            case .notRunning: "The language server session has closed."
            case .invalidDocument: "The document is unavailable or exceeds the language server limits."
            case .staleDocument: "The editor document changed before the language server replied."
            case .unsupportedFeature: "The language server does not support this editor operation."
            case .unsupportedPositionEncoding: "The language server did not negotiate UTF-16 positions."
            case .invalidResponse: "The language server returned an invalid response."
            case .transportFailure: "The language server connection failed."
            case .timedOut: "The language server request timed out."
            case .requestFailed(let code): "The language server rejected the request (\(code))."
            }
        }
    }

    typealias TransportFactory = @MainActor (URL, URL, [String], [String: String]) -> any LanguageServerTransport

    var onDiagnostics: ((DiagnosticUpdate) -> Void)?
    var onClose: ((Failure) -> Void)?

    var capabilities: Capabilities? {
        guard let connection, case .running(let capabilities) = connection.phase else { return nil }
        return capabilities
    }

    @MainActor
    private struct Workspace {
        let selectedPath: String
        let root: URL
        let files: WorkspaceFileAccess
        let isAuthorized: @MainActor (String) -> Bool

        init(path: String, isAuthorized: @escaping @MainActor (String) -> Bool) throws {
            guard isAuthorized(path) else { throw Failure.unauthorizedWorkspace }
            let files = WorkspaceFileAccess(root: path)
            guard let root = try? files.authorize(".", operation: .list) else { throw Failure.unauthorizedWorkspace }
            self.root = URL(fileURLWithPath: root.path, isDirectory: true)
            selectedPath = path
            self.files = files
            self.isAuthorized = isAuthorized
        }

        func validate() throws {
            guard isAuthorized(selectedPath),
                  (try? WorkspaceDirectory(selectedRoot: selectedPath).path) == root.path,
                  let current = try? files.authorize(".", operation: .list),
                  current.path == root.path else { throw Failure.unauthorizedWorkspace }
        }

        func documentURL(path: String) throws -> URL {
            guard path == path.trimmingCharacters(in: .whitespacesAndNewlines),
                  let url = try? files.authorize(path, operation: .read) else { throw Failure.invalidDocument }
            return url
        }

        func localTarget(_ uri: String) -> URL? {
            guard uri.utf8.count <= Int(PATH_MAX) * 3,
                  let parts = URLComponents(string: uri), parts.scheme?.lowercased() == "file",
                  parts.host?.isEmpty != false, parts.user == nil, parts.password == nil, parts.port == nil,
                  parts.query == nil, parts.fragment == nil, parts.path.hasPrefix("/") else { return nil }
            return try? documentURL(path: parts.path)
        }
    }

    private enum Phase {
        case initializing, running(Capabilities), shuttingDown
    }

    private struct OpenDocument {
        let token: Document
        let end: Position
        let synchronized: Bool
    }

    @MainActor
    private final class Connection {
        let generation: UUID
        let workspace: Workspace
        let transport: any LanguageServerTransport
        let home: URL
        var phase = Phase.initializing
        var documents: [URL: OpenDocument] = [:]
        var requests: [URL: [UUID: Task<JSONValue, Error>]] = [:]
        var nextVersion = 1

        init(generation: UUID, workspace: Workspace, transport: any LanguageServerTransport, home: URL) {
            self.generation = generation
            self.workspace = workspace
            self.transport = transport
            self.home = home
        }

        func openToken(for url: URL) throws -> Document {
            guard nextVersion <= Int(Int32.max) else { throw Failure.invalidDocument }
            defer { nextVersion += 1 }
            return Document(url: url, version: nextVersion, generation: generation)
        }

        func close() {
            cancelRequests()
            transport.onClose = nil
            transport.onRequest = nil
            transport.onNotification = nil
            transport.close(reason: nil)
            try? FileManager.default.removeItem(at: home)
        }

        func cancelRequests(for url: URL) {
            requests.removeValue(forKey: url)?.values.forEach { $0.cancel() }
        }

        func cancelRequests() {
            for tasks in requests.values { tasks.values.forEach { $0.cancel() } }
            requests.removeAll()
        }
    }

    private static let outputBudget = StdioProcess.OutputBudget(bytes: 32 * 1024 * 1024, messages: 256)
    private static let documentBytes = 8 * 1024 * 1024
    private static let initializeDeadline: Duration = .seconds(10)
    private static let editorDeadline: Duration = .seconds(5)
    private static let shutdownDeadline: Duration = .seconds(2)
    private var launching: UUID?
    private var connection: Connection?

    isolated deinit { connection?.close() }

    @discardableResult
    func start(
        approvedExecutable: ExecutableIdentity, workspace: String,
        isAuthorized: @escaping @MainActor (String) -> Bool,
        makeTransport: TransportFactory = LanguageServerSession.stdioTransport
    ) async throws -> Capabilities {
        guard launching == nil, connection == nil else { throw Failure.alreadyRunning }
        let scope = try Workspace(path: workspace, isAuthorized: isAuthorized)
        let generation = UUID()
        launching = generation
        defer { if launching == generation { launching = nil } }

        let executable = try await approvedExecutable.validate()
        try Task.checkCancellation()
        try scope.validate()
        guard launching == generation else { throw Failure.notRunning }

        let home = FileManager.default.temporaryDirectory.appendingPathComponent(
            "ensembyte-lsp-\(generation.uuidString)", isDirectory: true
        )
        do {
            try FileManager.default.createDirectory(
                at: home, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700]
            )
        } catch {
            throw Failure.transportFailure
        }
        let transport = makeTransport(executable.url, scope.root, approvedExecutable.arguments, [
            "HOME": home.path, "TMPDIR": home.path, "PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "LANG": "en_US.UTF-8",
        ])
        let owner = Connection(generation: generation, workspace: scope, transport: transport, home: home)
        connection = owner
        launching = nil
        transport.onNotification = { [weak self] method, params in
            self?.notification(method, params: params, generation: generation)
        }
        transport.onRequest = { [weak self] id, _, _ in
            guard let self, let current = self.connection, current.generation == generation else { return }
            guard self.workspaceIsCurrent(current) else { return }
            current.transport.reject(id)
        }
        transport.onClose = { [weak self] _ in
            guard let self, let current = self.connection, current.generation == generation else { return }
            if case .shuttingDown = current.phase { self.retire(current) }
            else { self.retire(current, failure: .notRunning) }
        }

        do {
            try scope.validate()
            try executable.validateBeforeLaunch()
            try transport.start()
            let answer = try await request(
                "initialize", params: Self.initializeParameters(root: scope.root), through: owner,
                timeout: Self.initializeDeadline
            )
            guard connection === owner, workspaceIsCurrent(owner) else { throw Failure.unauthorizedWorkspace }
            let capabilities = try Capabilities(answer["capabilities"])
            owner.phase = .running(capabilities)
            transport.notify("initialized", [:])
            return capabilities
        } catch {
            retire(owner)
            if let failure = error as? Failure { throw failure }
            if error is CancellationError { throw CancellationError() }
            throw Failure.transportFailure
        }
    }

    func stop() {
        launching = nil
        if let connection { retire(connection) }
    }

    func shutdown() async {
        launching = nil
        guard let owner = connection else { return }
        switch owner.phase {
        case .initializing: retire(owner); return
        case .shuttingDown: return
        case .running: owner.phase = .shuttingDown
        }
        owner.cancelRequests()
        defer { retire(owner) }
        guard workspaceIsCurrent(owner) else { return }
        do {
            _ = try await request("shutdown", params: .null, through: owner, timeout: Self.shutdownDeadline)
            guard connection === owner, workspaceIsCurrent(owner) else { return }
            owner.transport.notify("exit", .null)
            await owner.transport.waitForProcessExit(timeout: 0.5)
        } catch {
            // Closing the owned transport also terminates a server that missed shutdown.
        }
    }

    func openDocument(path: String, languageID: String, text: String) throws -> Document {
        let (owner, capabilities) = try running()
        let url = try owner.workspace.documentURL(path: path)
        guard owner.documents[url] == nil, !languageID.isEmpty, languageID.utf8.count <= 128,
              !languageID.utf8.contains(0), text.utf8.count <= Self.documentBytes
        else { throw Failure.invalidDocument }
        let token = try owner.openToken(for: url)
        let params: JSONValue = ["textDocument": [
            "uri": .string(url.absoluteString), "version": .int(token.version),
            "languageId": .string(languageID), "text": .string(text),
        ]]
        if capabilities.openClose { try Self.checkDocumentPayload(params) }
        owner.documents[url] = OpenDocument(
            token: token, end: Position.end(of: text), synchronized: capabilities.openClose
        )
        if capabilities.openClose { owner.transport.notify("textDocument/didOpen", params) }
        return token
    }

    func changeDocument(_ document: Document, text: String) throws -> Document {
        let (owner, capabilities) = try running()
        let previous = try currentDocument(document, in: owner)
        guard text.utf8.count <= Self.documentBytes else { throw Failure.invalidDocument }
        let token = try owner.openToken(for: document.url)
        var change: [String: JSONValue] = ["text": .string(text)]
        if capabilities.change == .incremental, previous.synchronized {
            change["range"] = ["start": ["line": 0, "character": 0], "end": previous.end.json]
        }
        let synchronize = capabilities.change == .full || change["range"] != nil
        let params: JSONValue = [
            "textDocument": token.versionedIdentifier, "contentChanges": [.object(change)],
        ]
        if synchronize { try Self.checkDocumentPayload(params) }
        owner.cancelRequests(for: document.url)
        owner.documents[document.url] = OpenDocument(
            token: token, end: Position.end(of: text), synchronized: synchronize
        )
        if synchronize { owner.transport.notify("textDocument/didChange", params) }
        onDiagnostics?(DiagnosticUpdate(document: document, diagnostics: []))
        return token
    }

    func closeDocument(_ document: Document) throws {
        let (owner, capabilities) = try running()
        guard owner.documents[document.url]?.token == document else { throw Failure.staleDocument }
        owner.cancelRequests(for: document.url)
        owner.documents.removeValue(forKey: document.url)
        if capabilities.openClose { owner.transport.notify("textDocument/didClose", ["textDocument": document.identifier]) }
        onDiagnostics?(DiagnosticUpdate(document: document, diagnostics: []))
    }

    func isCurrent(_ document: Document) -> Bool {
        guard let (owner, _) = try? running() else { return false }
        return (try? currentDocument(document, in: owner)) != nil
    }

    func hover(for document: Document, at position: Position) async throws -> Hover? {
        try await query("textDocument/hover", for: document, at: position, capability: \.hover) { value, _ in
            guard !value.isNull else { return nil }
            guard let contents = value["contents"] else { throw Failure.invalidResponse }
            let entries = contents.array ?? [contents]
            return Hover(contents: entries.compactMap(Self.plainText), range: TextRange(value["range"]))
        }
    }

    func definition(for document: Document, at position: Position) async throws -> [Definition] {
        try await query("textDocument/definition", for: document, at: position, capability: \.definition) { value, workspace in
            guard !value.isNull else { return [] }
            return (value.array ?? [value]).prefix(500).compactMap { location in
                let uri = location["targetUri"]?.string ?? location["uri"]?.string
                guard let uri, let url = workspace.localTarget(uri),
                      let range = TextRange(location["targetSelectionRange"] ?? location["range"]) else { return nil }
                return Definition(url: url, range: range)
            }
        }
    }

    func completion(for document: Document, at position: Position) async throws -> Completion {
        try await query("textDocument/completion", for: document, at: position, capability: \.completion) { value, _ in
            guard !value.isNull else { return Completion(isIncomplete: false, items: []) }
            guard let entries = value.array ?? value["items"]?.array else { throw Failure.invalidResponse }
            return Completion(
                isIncomplete: value["isIncomplete"]?.bool == true,
                items: entries.prefix(500).compactMap(Self.completionItem)
            )
        }
    }

    private func running() throws -> (Connection, Capabilities) {
        guard let owner = connection, case .running(let capabilities) = owner.phase else { throw Failure.notRunning }
        guard workspaceIsCurrent(owner) else { throw Failure.unauthorizedWorkspace }
        return (owner, capabilities)
    }

    private func currentDocument(_ document: Document, in owner: Connection) throws -> OpenDocument {
        guard let current = owner.documents[document.url], current.token == document else { throw Failure.staleDocument }
        _ = try owner.workspace.documentURL(path: document.url.path)
        return current
    }

    private func workspaceIsCurrent(_ owner: Connection) -> Bool {
        do {
            try owner.workspace.validate()
            return connection === owner
        } catch {
            retire(owner, failure: .unauthorizedWorkspace)
            return false
        }
    }

    private func query<Result>(
        _ method: String, for document: Document, at position: Position, capability: KeyPath<Capabilities, Bool>,
        decode: (JSONValue, Workspace) throws -> Result
    ) async throws -> Result {
        let (owner, capabilities) = try running()
        let current = try currentDocument(document, in: owner)
        guard position.isValid else { throw Failure.invalidDocument }
        guard capabilities[keyPath: capability], current.synchronized else { throw Failure.unsupportedFeature }
        let params: JSONValue = ["textDocument": document.identifier, "position": position.json]
        let requestID = UUID()
        let task = Task {
            try await request(method, params: params, through: owner, timeout: Self.editorDeadline)
        }
        owner.requests[document.url, default: [:]][requestID] = task
        defer {
            owner.requests[document.url]?.removeValue(forKey: requestID)
            if owner.requests[document.url]?.isEmpty == true { owner.requests[document.url] = nil }
        }
        let result: JSONValue
        do {
            result = try await withTaskCancellationHandler(operation: { try await task.value }, onCancel: { task.cancel() })
        } catch {
            try Task.checkCancellation()
            try validateReply(for: document, from: owner)
            throw error
        }
        try Task.checkCancellation()
        try validateReply(for: document, from: owner)
        return try decode(result, owner.workspace)
    }

    private func validateReply(for document: Document, from owner: Connection) throws {
        guard connection === owner else { throw Failure.notRunning }
        _ = try running()
        _ = try currentDocument(document, in: owner)
    }

    private func request(
        _ method: String, params: JSONValue, through owner: Connection, timeout: Duration
    ) async throws -> JSONValue {
        do {
            let reply = try await owner.transport.request(method, params, timeout: timeout)
            try Task.checkCancellation()
            guard connection === owner else { throw Failure.notRunning }
            return reply
        } catch let error as RPCError {
            switch error.code {
            case -32000: throw Failure.notRunning
            case -32001: throw Failure.timedOut
            default: throw Failure.requestFailed(code: error.code)
            }
        }
    }

    private func retire(_ owner: Connection, failure: Failure? = nil) {
        guard connection === owner else { return }
        connection = nil
        let documents = owner.documents.values.map(\.token)
        owner.documents.removeAll()
        owner.close()
        for document in documents {
            onDiagnostics?(DiagnosticUpdate(document: document, diagnostics: []))
        }
        if let failure { onClose?(failure) }
    }

    private func notification(_ method: String, params: JSONValue, generation: UUID) {
        guard method == "textDocument/publishDiagnostics",
              let owner = connection, owner.generation == generation, case .running = owner.phase,
              workspaceIsCurrent(owner), let uri = params["uri"]?.string,
              let url = owner.workspace.localTarget(uri), let document = owner.documents[url],
              document.synchronized, params["version"]?.lspInteger == document.token.version,
              let entries = params["diagnostics"]?.array else { return }

        let diagnostics: [Diagnostic] = entries.prefix(2000).compactMap { entry in
            guard let range = TextRange(entry["range"]), let message = entry["message"]?.string else { return nil }
            return Diagnostic(
                range: range, message: message, severity: entry["severity"]?.lspInteger, source: entry["source"]?.string
            )
        }
        onDiagnostics?(DiagnosticUpdate(document: document.token, diagnostics: diagnostics))
    }

    private static func checkDocumentPayload(_ params: JSONValue) throws {
        guard params.data().count <= StdioFramer.sizeLimit - 1024 else { throw Failure.invalidDocument }
    }

    private static func plainText(_ raw: JSONValue) -> String? { raw.string ?? raw["value"]?.string }

    private static func completionItem(_ entry: JSONValue) -> CompletionItem? {
        guard let label = entry["label"]?.string, entry["insertTextFormat"]?.lspInteger != 2 else { return nil }
        let replacement = entry["textEdit"].flatMap(textEdit)
        let additional = entry["additionalTextEdits"]?.array ?? []
        guard entry["textEdit"] == nil || replacement != nil, additional.count <= 100 else { return nil }
        let previews = additional.compactMap(textEdit)
        guard previews.count == additional.count else { return nil }
        return CompletionItem(
            label: label, detail: entry["detail"]?.string, documentation: entry["documentation"].flatMap(plainText),
            insertText: replacement?.newText ?? entry["insertText"]?.string ?? label,
            replacement: replacement, additionalEdits: previews
        )
    }

    private static func textEdit(_ raw: JSONValue) -> TextEditPreview? {
        guard let range = TextRange(raw["range"]), let newText = raw["newText"]?.string else { return nil }
        return TextEditPreview(range: range, newText: newText)
    }

    private static func initializeParameters(root: URL) -> JSONValue {
        [
            "processId": .int(Int(ProcessInfo.processInfo.processIdentifier)),
            "rootUri": .string(root.absoluteString),
            "workspaceFolders": [["uri": .string(root.absoluteString), "name": .string(root.lastPathComponent)]],
            "capabilities": [
                "general": ["positionEncodings": ["utf-16"]],
                "workspace": ["applyEdit": false],
                "textDocument": [
                    "publishDiagnostics": ["versionSupport": true],
                    "hover": ["contentFormat": ["plaintext"]],
                    "definition": ["linkSupport": true],
                    "completion": ["completionItem": [
                        "snippetSupport": false, "insertReplaceSupport": false, "documentationFormat": ["plaintext"],
                    ]],
                ],
            ],
        ]
    }

    static func stdioTransport(
        executable: URL, directory: URL, arguments: [String], environment: [String: String]
    ) -> any LanguageServerTransport {
        let process = StdioProcess(
            executable: executable, arguments: arguments, directory: directory, environment: environment,
            framing: .contentLength, aggregateOutput: outputBudget
        )
        return JSONRPCConnection(process: process, sendsVersion: true, sendsCancellation: true)
    }
}

private extension JSONValue {
    var lspInteger: Int? {
        guard case .int(let value) = self, (0...Int(Int32.max)).contains(value) else { return nil }
        return value
    }
}
