/**
 * [INPUT]: Uses authorized project metadata, selected transcripts, and a versioned JSON format.
 * [OUTPUT]: Exports redacted text histories and decodes them into new local thread identities.
 * [POS]: The portable storage boundary used by the app's explicit import and export actions.
 * [PROTOCOL]: Update this header on change, then check AGENTS.md
 */
import Darwin
import Foundation

nonisolated enum WorkspaceArchive {
    static let maximumBytes = 32 * 1_024 * 1_024
    static let maximumThreads = 500
    private static let maximumMessages = 15_000
    private static let maximumMessageBytes = 128 * 1_024

    struct ImportedThread: Sendable {
        let thread: ChatThread
        let document: ThreadDocument
    }

    private struct Archive: Codable {
        let schemaVersion: Int
        let title: String
        let threads: [Transcript]
    }

    private struct Transcript: Codable {
        let title: String
        let messages: [Message]
    }

    private struct Message: Codable {
        enum Role: String, Codable { case user, assistant }
        let role: Role
        let date: Date
        let text: String
    }

    enum Invalid: LocalizedError {
        case unsupportedSchema
        case tooLarge
        case unreadable
        case incompleteHistory

        var errorDescription: String? {
            switch self {
            case .unsupportedSchema: "This workspace archive version is unsupported."
            case .tooLarge: "The workspace archive exceeds its supported size."
            case .unreadable: "The workspace archive could not be read."
            case .incompleteHistory: "A selected conversation could not be read. Recover its history before exporting."
            }
        }
    }

    static func encode(project: Project, threads: [(ChatThread, ThreadDocument)]) throws -> Data {
        guard threads.count <= maximumThreads else { throw Invalid.tooLarge }
        let transcripts = threads.compactMap { thread, document -> Transcript? in
            guard thread.projectID == project.id, thread.id == document.threadID else { return nil }
            let roots = [project.path, thread.worktreePath].compactMap { $0 }
            let messages = document.items.compactMap { item -> Message? in
                let role: Message.Role
                let text: String
                switch item.content {
                case .user(let message) where !message.isFromHydra && !message.isHydraBrief:
                    role = .user
                    text = message.text
                case .assistant(let message):
                    role = .assistant
                    text = message.text
                default:
                    return nil
                }
                return Message(role: role, date: item.date, text: redacted(text, roots: roots))
            }
            return Transcript(title: redacted(thread.title, roots: roots), messages: messages)
        }
        guard transcripts.count == threads.count else { throw Invalid.incompleteHistory }
        let archive = Archive(schemaVersion: 1, title: redacted(project.name, roots: [project.path]), threads: transcripts)
        try validate(archive)
        let data = try JSONEncoder.storage.encode(archive)
        guard data.count <= maximumBytes else { throw Invalid.tooLarge }
        return data
    }

    static func decode(_ data: Data, into project: Project) throws -> [ImportedThread] {
        guard data.count <= maximumBytes else { throw Invalid.tooLarge }
        let archive: Archive
        do {
            archive = try JSONDecoder.storage.decode(Archive.self, from: data)
        } catch {
            throw Invalid.unreadable
        }
        try validate(archive)
        return archive.threads.map { imported in
            var thread = ChatThread(projectID: project.id, provider: .codex, model: nil, effort: nil, runtimeMode: .supervised)
            thread.title = imported.title
            thread.hasCustomTitle = true
            var document = ThreadDocument(threadID: thread.id)
            document.items = imported.messages.map { message in
                let content: TimelineItem.Content = switch message.role {
                case .user: .user(UserMessage(text: message.text))
                case .assistant: .assistant(AssistantMessage(text: message.text))
                }
                return TimelineItem(turnID: nil, date: message.date, content: content)
            }
            return ImportedThread(thread: thread, document: document)
        }
    }

    static func read(_ url: URL) throws -> Data {
        let descriptor = url.path.withCString { Darwin.open($0, O_RDONLY | O_CLOEXEC | O_NONBLOCK | O_NOFOLLOW_ANY) }
        guard descriptor >= 0 else { throw Invalid.unreadable }
        let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? file.close() }
        var info = stat()
        guard fstat(descriptor, &info) == 0, (info.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG) else {
            throw Invalid.unreadable
        }
        guard info.st_size <= maximumBytes else { throw Invalid.tooLarge }
        var data = Data()
        while data.count <= maximumBytes {
            let chunk = try file.read(upToCount: min(65_536, maximumBytes + 1 - data.count)) ?? Data()
            if chunk.isEmpty { return data }
            data.append(chunk)
        }
        throw Invalid.tooLarge
    }

    private static func validate(_ archive: Archive) throws {
        guard archive.schemaVersion == 1 else { throw Invalid.unsupportedSchema }
        guard archive.title.utf8.count <= 1_024, archive.threads.count <= maximumThreads else { throw Invalid.tooLarge }
        var count = 0
        for thread in archive.threads {
            count += thread.messages.count
            guard thread.title.utf8.count <= 1_024, count <= maximumMessages,
                  thread.messages.allSatisfy({ $0.text.utf8.count <= maximumMessageBytes })
            else { throw Invalid.tooLarge }
        }
    }

    private static func redacted(_ text: String, roots: [String]) -> String {
        var result = text
        for root in roots.sorted(by: { $0.count > $1.count }) where root.count > 1 {
            result = result.replacingOccurrences(of: root, with: "[workspace path]")
        }
        let patterns = [
            #"(?s)-----BEGIN [A-Z ]*PRIVATE KEY-----.*?(?:-----END [A-Z ]*PRIVATE KEY-----|$)"#,
            #"\b(?:gh[pousr]_|github_pat_|sk-[A-Za-z0-9_]*|xox[baprs]-)[A-Za-z0-9_-]{10,}\b"#,
            #"(?i)\b(?:bearer|token|api[_-]?key|password|secret)\s*(?:[:=]\s*|\s+)[A-Za-z0-9_./+@%=-]{8,}"#,
        ]
        for pattern in patterns {
            result = result.replacingOccurrences(of: pattern, with: "[credential redacted]", options: .regularExpression)
        }
        return result
    }
}
