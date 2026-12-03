/**
 * [INPUT]: Uses enabled MCP servers, provider config values, and proxy capabilities.
 * [OUTPUT]: Supplies authorized remote definitions and private temporary provider configs.
 * [POS]: Keeps capabilities tied to a provider or in-app client's lifetime.
 * [PROTOCOL]: Update this header on change, then check AGENTS.md
 */
import Darwin
import Foundation
import Synchronization

nonisolated final class MCPSessionAccess: Sendable {
    private struct State {
        var routes: Set<String> = []
        var token = ""
        var directory: URL?
    }

    private let id = UUID()
    private let state = Mutex(State())

    deinit { close() }

    func servers(_ servers: [MCPResolvedServer]) -> [MCPResolvedServer] {
        let proxied = Set(servers.compactMap { server in
            Self.upstream(server) == nil ? nil : server.id
        })
        let token = state.withLock { state in
            if state.routes != proxied || state.token.isEmpty {
                state.routes = proxied
                state.token = MCPProxy.shared.issue(session: id, routes: proxied)
            }
            return state.token
        }
        return servers.compactMap { server in
            if proxied.contains(server.id) {
                guard !token.isEmpty else { return nil }
                var scoped = server
                scoped.url = MCPProxy.url(for: server.id)
                scoped.headers = [MCPProxy.sessionHeader: token]
                return scoped
            }
            if server.oauthUpstream != nil || (server.isRemote && !server.headers.isEmpty) { return nil }
            return server
        }
    }

    static func upstream(_ server: MCPResolvedServer) -> String? {
        guard let upstream = server.oauthUpstream ?? server.url, let url = URL(string: upstream),
              MCPProxyPolicy.validatesUpstream(url) else { return nil }
        return upstream
    }

    func config(_ value: JSONValue, name: String) throws -> String {
        try state.withLock { state in
            let directory: URL
            if let existing = state.directory {
                directory = existing
            } else {
                directory = FileManager.default.temporaryDirectory.appending(path: "Ensembyte-MCP-" + id.uuidString, directoryHint: .isDirectory)
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
                state.directory = directory
            }
            let file = directory.appending(path: name)
            let bytes = value.data(pretty: true)
            let descriptor = Darwin.open(file.path, O_WRONLY | O_CREAT | O_TRUNC | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
            defer { try? handle.close() }
            try handle.write(contentsOf: bytes)
            return file.path
        }
    }

    func close() {
        state.withLock { state in
            MCPProxy.shared.revoke(session: id)
            if let directory = state.directory { try? FileManager.default.removeItem(at: directory) }
            state = State()
        }
    }
}
