/**
 * [INPUT]: Uses loopback HTTP, session capabilities and HTTPS upstream routes.
 * [OUTPUT]: Admits bounded MCP traffic and forwards credentials only to registered destinations.
 * [POS]: Brokers app-owned remote MCP transports before providers reach an upstream server.
 * [PROTOCOL]: Update this header on change, then check AGENTS.md
 */
import Foundation
import Network
import OSLog
import Synchronization

final class MCPProxy: @unchecked Sendable {
    private static let log = Logger(subsystem: "org.ensembyte.desktop", category: "mcp-proxy")
    static let shared = MCPProxy()

    /// The proxy's port, kept in the library so the provider configs written on one launch
    /// still point at it on the next. Re-picked when the saved port cannot be bound: the
    /// Dev build runs over a mirror of the release library, so both would otherwise ask for
    /// the same one, and the second to launch would answer nothing.
    static var port: UInt16 { portBox.withLock { $0 } }

    private static let portBox = Mutex<UInt16>(loadPort())
    private static let portFile = MCPPaths.directory.appendingPathComponent("proxy-port")

    private static func loadPort() -> UInt16 {
        if let text = try? String(contentsOf: portFile, encoding: .utf8),
           let saved = UInt16(text.trimmed), saved != 0 {
            return saved
        }
        let picked = pickFreePort()
        try? "\(picked)".write(to: portFile, atomically: true, encoding: .utf8)
        return picked
    }

    /// Moves to a fresh port after the saved one refused to bind, and remembers it.
    private static func repickPort() -> UInt16 {
        let picked = pickFreePort()
        portBox.withLock { $0 = picked }
        try? "\(picked)".write(to: portFile, atomically: true, encoding: .utf8)
        return picked
    }

    static func url(for serverID: String) -> String {
        "http://127.0.0.1:\(port)/mcp/\(serverID)"
    }

    private struct Route: Sendable, Equatable {
        var upstream: URL
        var headers: [String: String]
        var usesOAuth: Bool
    }

    private struct ConnectionBox: @unchecked Sendable {
        let connection: NWConnection
    }

    private enum MCPProxyError: Error {
        case responseTooLarge
    }

    private static let headLimit = 65_536
    static let sessionHeader = "X-Ensembyte-MCP-Session"
    private static let bodyLimit = 8 * 1_024 * 1_024
    private static let connectionLimit = 16

    typealias ToolConfirmation = @MainActor @Sendable (String, String, String?) async -> Bool
    private let upstreamProtocol: URLProtocol.Type?

    private var http: URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.timeoutIntervalForRequest = 60
        config.timeoutIntervalForResource = 300
        if let upstreamProtocol { config.protocolClasses = [upstreamProtocol] }
        return URLSession(configuration: config, delegate: MCPUpstreamRedirects(), delegateQueue: nil)
    }
    private static let divider = Data("\r\n\r\n".utf8)

    private let queue = DispatchQueue(label: "MCPProxy")

    private struct OpenConnection {
        let connection: NWConnection
        var deadline: Task<Void, Never>?
        var request: Task<Void, Never>?
        var route: String?
        var capability: String?
    }

    private struct State {
        var routes: [String: Route] = [:]
        var listener: NWListener?
        var listeningPort: UInt16?
        var connections: [ObjectIdentifier: OpenConnection] = [:]
        var policy = MCPProxyPolicy()
        var confirmation: ToolConfirmation?
        var running = false
    }

    private let state = Mutex(State())

    init(upstreamProtocol: URLProtocol.Type? = nil) {
        self.upstreamProtocol = upstreamProtocol
    }

    var listeningPort: UInt16? { state.withLock { $0.listeningPort } }

    func setToolConfirmation(_ confirmation: @escaping ToolConfirmation) {
        state.withLock { $0.confirmation = confirmation }
    }

    func issue(session: UUID, routes: Set<String>) -> String {
        state.withLock { state in
            state.policy.issue(session: session, routes: routes.intersection(state.routes.keys), now: .now)
        }
    }

    func revoke(session: UUID) {
        state.withLock { $0.policy.revoke(session: session) }
        cancelRevokedConnections()
    }

    func register(serverID: String, upstream: String, headers: [String: String], usesOAuth: Bool) {
        guard let url = URL(string: upstream), MCPProxyPolicy.validatesUpstream(url) else { return }
        let route = Route(upstream: url, headers: headers, usesOAuth: usesOAuth)
        state.withLock {
            if $0.routes[serverID] != route { $0.policy.revoke(routes: [serverID]) }
            $0.routes[serverID] = route
        }
        cancelRevokedConnections()
    }

    func unregister(serverID: String) {
        state.withLock {
            $0.routes[serverID] = nil
            $0.policy.revoke(routes: [serverID])
        }
        cancelRevokedConnections()
    }

    func replaceAll(_ routes: [(serverID: String, upstream: String, headers: [String: String], usesOAuth: Bool)]) {
        var validated: [String: Route] = [:]
        for route in routes {
            guard let url = URL(string: route.upstream), MCPProxyPolicy.validatesUpstream(url) else { continue }
            validated[route.serverID] = Route(upstream: url, headers: route.headers, usesOAuth: route.usesOAuth)
        }
        state.withLock { state in
            let changed = state.routes.keys.filter { state.routes[$0] != validated[$0] }
            state.policy.revoke(routes: Set(changed))
            state.routes = validated
        }
        cancelRevokedConnections()
    }

    private func cancelRevokedConnections() {
        let revoked = state.withLock { state in
            state.connections.values.compactMap { open -> NWConnection? in
                guard let route = open.route, let capability = open.capability,
                      !state.policy.authorizes(capability, route: route, now: .now) else { return nil }
                return open.connection
            }
        }
        for connection in revoked {
            forget(connection)
            connection.cancel()
        }
    }

    func start() {
        let alreadyRunning = state.withLock { state -> Bool in
            if state.running { return true }
            state.running = true
            return false
        }
        if alreadyRunning { return }
        listen(on: upstreamProtocol == nil ? Self.port : Self.pickFreePort(), canRepick: true)
    }

    /// Binds the loopback listener. The port rides in the required local endpoint alone:
    /// naming it a second time through `NWListener(using:on:)` is rejected outright
    /// (EINVAL), which left the proxy silent and every OAuth server unreachable. A port
    /// already taken (another copy of the app) fails only once the listener starts, so
    /// that case moves to a fresh port and tries again, once.
    private func listen(on port: UInt16, canRepick: Bool) {
        guard let endpointPort = NWEndpoint.Port(rawValue: port) else { return }
        let parameters = NWParameters.tcp
        parameters.requiredInterfaceType = .loopback
        parameters.allowLocalEndpointReuse = true
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: endpointPort)
        guard let listener = try? NWListener(using: parameters) else {
            Self.log.error("could not listen on \(port)")
            state.withLock { $0.running = false }
            return
        }
        state.withLock { $0.listener = listener }
        listener.stateUpdateHandler = { [weak self] newState in
            switch newState {
            case .ready:
                self?.state.withLock { $0.listeningPort = port }
                Self.log.info("listening on \(port)")
            case .failed(let error):
                Self.log.error("listener on \(port) failed: \(error)")
                guard let self else { return }
                listener.cancel()
                self.state.withLock { state in
                    if state.listener === listener {
                        state.listener = nil
                        state.listeningPort = nil
                    }
                }
                if canRepick {
                    let nextPort = self.upstreamProtocol == nil ? Self.repickPort() : Self.pickFreePort()
                    self.listen(on: nextPort, canRepick: false)
                } else {
                    self.state.withLock { $0.running = false }
                }
            default:
                break
            }
        }
        listener.newConnectionHandler = { [weak self] connection in
            self?.accept(connection)
        }
        listener.start(queue: queue)
    }

    func stop() {
        let (listener, open) = state.withLock { state in
            let listener = state.listener
            let open = Array(state.connections.values)
            state.listener = nil
            state.listeningPort = nil
            state.connections.removeAll()
            state.policy = MCPProxyPolicy()
            state.running = false
            return (listener, open)
        }
        listener?.cancel()
        for item in open {
            item.deadline?.cancel()
            item.request?.cancel()
            item.connection.cancel()
        }
    }

    /// A loopback port nobody holds, from the kernel: bind port 0, read back what it gave,
    /// let it go. A listener asked for an ephemeral port instead fails with EINVAL on
    /// current macOS, which is how every launch used to end up on the same fallback.
    private static func pickFreePort() -> UInt16 {
        let socket = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard socket >= 0 else { return 48123 }
        defer { close(socket) }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = 0
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let bound = withUnsafeMutablePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(socket, $0, length) == 0 && getsockname(socket, $0, &length) == 0 }
        }
        guard bound else { return 48123 }
        let picked = UInt16(bigEndian: address.sin_port)
        return picked == 0 ? 48123 : picked
    }

    private func accept(_ connection: NWConnection) {
        let accepted = state.withLock { state in
            guard state.running, state.connections.count < Self.connectionLimit else { return false }
            state.connections[ObjectIdentifier(connection)] = OpenConnection(connection: connection)
            return true
        }
        guard accepted else { connection.cancel(); return }
        connection.stateUpdateHandler = { [weak self] status in
            switch status {
            case .failed, .cancelled: self?.forget(connection)
            default: break
            }
        }
        connection.start(queue: queue)
        let deadline = connectionDeadline(connection, after: .seconds(15))
        state.withLock { $0.connections[ObjectIdentifier(connection)]?.deadline = deadline }
        readHead(connection, Data())
    }

    private func connectionDeadline(_ connection: NWConnection, after duration: Duration) -> Task<Void, Never> {
        let box = ConnectionBox(connection: connection)
        return Task { [weak self] in
            do {
                try await Task.sleep(for: duration)
                self?.forget(box.connection)
                box.connection.cancel()
            } catch {}
        }
    }

    private func forget(_ connection: NWConnection) {
        let item = state.withLock { $0.connections.removeValue(forKey: ObjectIdentifier(connection)) }
        item?.deadline?.cancel()
        item?.request?.cancel()
    }

    private func readHead(_ connection: NWConnection, _ prefix: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: Self.headLimit) { [weak self] data, _, isComplete, error in
            guard let self else {
                connection.cancel()
                return
            }
            var buffer = prefix
            if let data, !data.isEmpty {
                buffer.append(data)
            }
            if let divider = buffer.range(of: Self.divider) {
                guard divider.lowerBound - buffer.startIndex <= Self.headLimit else {
                    self.respond(connection: connection, status: 413, body: Self.jsonError("request head too large"))
                    return
                }
                let head = buffer[buffer.startIndex..<divider.lowerBound]
                let rest = buffer[divider.upperBound..<buffer.endIndex]
                self.handleExchange(connection: connection, head: Data(head), rest: Data(rest))
                return
            }
            if buffer.count > Self.headLimit {
                self.respond(connection: connection, status: 413, body: Self.jsonError("request head too large"))
                return
            }
            if isComplete || error != nil {
                connection.cancel()
                self.forget(connection)
                return
            }
            self.readHead(connection, buffer)
        }
    }

    private static func parseHead(_ head: Data) -> (method: String, path: String, headers: [String: String])? {
        guard let text = String(data: head, encoding: .isoLatin1) else { return nil }
        let lines = text.components(separatedBy: "\r\n")
        guard let requestLine = lines.first else { return nil }
        let parts = requestLine.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: true)
        guard parts.count == 3, parts[2] == "HTTP/1.1" || parts[2] == "HTTP/1.0" else { return nil }
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { return nil }
            let name = line[line.startIndex..<colon].lowercased()
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            guard !name.isEmpty, name.utf8.allSatisfy({ (97...122).contains($0) || (48...57).contains($0) || $0 == 45 }),
                  headers[name] == nil else { return nil }
            headers[name] = value
        }
        return (String(parts[0]), String(parts[1]), headers)
    }

    private func handleExchange(connection: NWConnection, head: Data, rest: Data) {
        guard let (method, path, clientHeaders) = Self.parseHead(head) else {
            respond(connection: connection, status: 400, body: Self.jsonError("bad request"))
            return
        }
        guard ["GET", "POST", "DELETE"].contains(method) else {
            respond(connection: connection, status: 405, body: Self.jsonError("method not allowed"))
            return
        }
        guard authorizedRoute(path: path, headers: clientHeaders) != nil else {
            respond(connection: connection, status: 403, body: Self.jsonError("MCP session is not authorized"))
            return
        }
        let lengthHeader = clientHeaders["content-length"]
        if let transferEncoding = clientHeaders["transfer-encoding"] {
            guard lengthHeader == nil, transferEncoding.lowercased() == "chunked" else {
                respond(connection: connection, status: 400, body: Self.jsonError("invalid framing"))
                return
            }
            readChunkedBody(connection: connection, method: method, path: path, clientHeaders: clientHeaders, buffer: rest, decoded: Data())
            return
        }
        let contentLength = lengthHeader.flatMap(Int.init) ?? (lengthHeader == nil ? 0 : -1)
        guard contentLength >= 0, lengthHeader?.utf8.allSatisfy({ (48...57).contains($0) }) != false else {
            respond(connection: connection, status: 400, body: Self.jsonError("invalid content length"))
            return
        }
        if contentLength > Self.bodyLimit {
            respond(connection: connection, status: 413, body: Self.jsonError("request body too large"))
            return
        }
        if rest.count >= contentLength {
            routeRequest(connection: connection, method: method, path: path, clientHeaders: clientHeaders, body: Data(rest.prefix(contentLength)))
        } else {
            readBody(connection: connection, method: method, path: path, clientHeaders: clientHeaders, buffer: rest, need: contentLength)
        }
    }

    private func readChunkedBody(
        connection: NWConnection,
        method: String,
        path: String,
        clientHeaders: [String: String],
        buffer: Data,
        decoded: Data
    ) {
        var currentBuffer = buffer
        var currentDecoded = decoded
        let crlf = Data("\r\n".utf8)

        while true {
            guard currentBuffer.count <= Self.bodyLimit + Self.headLimit else {
                respond(connection: connection, status: 413, body: Self.jsonError("request body too large"))
                return
            }
            guard let lineRange = currentBuffer.range(of: crlf) else {
                receiveMoreChunked(
                    connection: connection,
                    method: method,
                    path: path,
                    clientHeaders: clientHeaders,
                    buffer: currentBuffer,
                    decoded: currentDecoded
                )
                return
            }
            let sizeLine = currentBuffer[currentBuffer.startIndex..<lineRange.lowerBound]
            guard let sizeStr = String(data: sizeLine, encoding: .ascii)?.trimmingCharacters(in: .whitespaces) else {
                respond(connection: connection, status: 400, body: Self.jsonError("invalid chunk size"))
                return
            }
            let hexPart = String(sizeStr.prefix { $0 != ";" && $0 != " " })
            guard let chunkSize = Int(hexPart, radix: 16), chunkSize >= 0 else {
                respond(connection: connection, status: 400, body: Self.jsonError("invalid chunk size"))
                return
            }

            guard chunkSize <= Self.bodyLimit - currentDecoded.count else {
                respond(connection: connection, status: 413, body: Self.jsonError("request body too large"))
                return
            }
            if chunkSize == 0 {
                let remaining = currentBuffer[lineRange.upperBound...]
                if remaining.range(of: crlf) != nil {
                    var cleanHeaders = clientHeaders
                    cleanHeaders.removeValue(forKey: "transfer-encoding")
                    cleanHeaders["content-length"] = "\(currentDecoded.count)"
                    routeRequest(
                        connection: connection,
                        method: method,
                        path: path,
                        clientHeaders: cleanHeaders,
                        body: currentDecoded
                    )
                    return
                } else {
                    receiveMoreChunked(
                        connection: connection,
                        method: method,
                        path: path,
                        clientHeaders: clientHeaders,
                        buffer: currentBuffer,
                        decoded: currentDecoded
                    )
                    return
                }
            }

            let dataStart = lineRange.upperBound
            let expectedEnd = dataStart.advanced(by: chunkSize)
            let crlfEnd = expectedEnd.advanced(by: 2)

            guard currentBuffer.endIndex >= crlfEnd else {
                receiveMoreChunked(
                    connection: connection,
                    method: method,
                    path: path,
                    clientHeaders: clientHeaders,
                    buffer: currentBuffer,
                    decoded: currentDecoded
                )
                return
            }

            let chunkData = currentBuffer[dataStart..<expectedEnd]
            currentDecoded.append(chunkData)
            if currentDecoded.count > Self.bodyLimit {
                respond(connection: connection, status: 413, body: Self.jsonError("request body too large"))
                return
            }

            guard currentBuffer[expectedEnd..<crlfEnd] == crlf else {
                respond(connection: connection, status: 400, body: Self.jsonError("malformed chunk trailer"))
                return
            }

            currentBuffer = Data(currentBuffer[crlfEnd...])
        }
    }

    private func receiveMoreChunked(
        connection: NWConnection,
        method: String,
        path: String,
        clientHeaders: [String: String],
        buffer: Data,
        decoded: Data
    ) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: Self.headLimit) { [weak self] data, _, isComplete, error in
            guard let self else {
                connection.cancel()
                return
            }
            if let data, !data.isEmpty {
                var next = buffer
                next.append(data)
                self.readChunkedBody(
                    connection: connection,
                    method: method,
                    path: path,
                    clientHeaders: clientHeaders,
                    buffer: next,
                    decoded: decoded
                )
            } else if isComplete || error != nil {
                self.respond(connection: connection, status: 400, body: Self.jsonError("unexpected EOF in chunked body"))
            } else {
                self.readChunkedBody(
                    connection: connection,
                    method: method,
                    path: path,
                    clientHeaders: clientHeaders,
                    buffer: buffer,
                    decoded: decoded
                )
            }
        }
    }

    private func readBody(connection: NWConnection, method: String, path: String, clientHeaders: [String: String], buffer: Data, need: Int) {
        if buffer.count >= need {
            routeRequest(connection: connection, method: method, path: path, clientHeaders: clientHeaders, body: Data(buffer.prefix(need)))
            return
        }
        connection.receive(minimumIncompleteLength: 1, maximumLength: min(need - buffer.count, Self.headLimit)) { [weak self] data, _, isComplete, error in
            guard let self else {
                connection.cancel()
                return
            }
            var next = buffer
            if let data, !data.isEmpty {
                next.append(data)
            }
            if next.count >= need {
                self.routeRequest(connection: connection, method: method, path: path, clientHeaders: clientHeaders, body: Data(next.prefix(need)))
            } else if isComplete || error != nil {
                self.routeRequest(connection: connection, method: method, path: path, clientHeaders: clientHeaders, body: next)
            } else {
                self.readBody(connection: connection, method: method, path: path, clientHeaders: clientHeaders, buffer: next, need: need)
            }
        }
    }

    private func authorizedRoute(path: String, headers: [String: String]) -> (String, Route)? {
        guard let id = MCPProxyPolicy.routeID(path),
              let token = headers[Self.sessionHeader.lowercased()] else { return nil }
        return state.withLock {
            guard let port = $0.listeningPort,
                  headers["host"] == "127.0.0.1:\(port)",
                  headers["origin"] == nil || headers["origin"] == "http://127.0.0.1:\(port)",
                  let route = $0.routes[id], $0.policy.authorizes(token, route: id, upstreamSession: headers["mcp-session-id"], now: .now) else { return nil }
            return (id, route)
        }
    }

    private func routeRequest(connection: NWConnection, method: String, path: String, clientHeaders: [String: String], body: Data) {
        guard let (serverID, route) = authorizedRoute(path: path, headers: clientHeaders) else {
            respond(connection: connection, status: 403, body: Self.jsonError("MCP session is not authorized"))
            return
        }
        guard let request = MCPProxyPolicy.request(method: method, body: body) else {
            respond(connection: connection, status: 400, body: Self.jsonError("invalid MCP request"))
            return
        }
        let box = ConnectionBox(connection: connection)
        let requestTask = Task { [weak self] in
            guard let self else { box.connection.cancel(); return }
            if case .confirmation(let tool, let preview) = request {
                guard let confirm = self.state.withLock({ $0.confirmation }),
                      await confirm(serverID, tool, preview) else {
                    self.respond(connection: box.connection, status: 403, body: Self.jsonError("tool use was declined"))
                    return
                }
            }
            guard !Task.isCancelled,
                  self.authorizedRoute(path: path, headers: clientHeaders)?.1 == route else {
                self.respond(connection: box.connection, status: 403, body: Self.jsonError("MCP session is no longer authorized"))
                return
            }
            do {
                try await self.sendUpstream(box: box, serverID: serverID, route: route, method: method, clientHeaders: clientHeaders, body: body)
            } catch {
                self.respond(connection: box.connection, status: 502, body: Self.jsonError("upstream request failed"))
            }
        }
        let timer = connectionDeadline(connection, after: .seconds(300))
        let registered = state.withLock { state in
            let key = ObjectIdentifier(connection)
            guard var item = state.connections[key] else { return false }
            item.deadline?.cancel()
            item.deadline = timer
            item.request = requestTask
            item.route = serverID
            item.capability = clientHeaders[Self.sessionHeader.lowercased()]
            state.connections[key] = item
            return true
        }
        if !registered {
            requestTask.cancel()
            timer.cancel()
        }
    }

    private func sendUpstream(
        box: ConnectionBox,
        serverID: String,
        route: Route,
        method: String,
        clientHeaders: [String: String],
        body: Data
    ) async throws {
        var request = URLRequest(url: route.upstream)
        request.httpMethod = method
        request.timeoutInterval = 60
        let passthrough = [
            ("content-type", "Content-Type"),
            ("accept", "Accept"),
            ("mcp-session-id", "Mcp-Session-Id"),
            ("mcp-protocol-version", "MCP-Protocol-Version"),
            ("last-event-id", "Last-Event-ID"),
            ("user-agent", "User-Agent"),
        ]
        for (clientName, canonicalName) in passthrough {
            if let value = clientHeaders[clientName] {
                request.setValue(value, forHTTPHeaderField: canonicalName)
            }
        }
        let reserved = ["host", "content-length", "transfer-encoding", "connection", "proxy-authorization",
                        Self.sessionHeader.lowercased()]
        for (name, value) in route.headers where !reserved.contains(name.lowercased()) {
            guard !value.contains("\r"), !value.contains("\n") else { continue }
            request.setValue(value, forHTTPHeaderField: name)
        }
        var oauthToken: String?
        if route.usesOAuth {
            do {
                oauthToken = try await MCPOAuth.accessToken(serverID: serverID)
                request.setValue(oauthToken.map { "Bearer \($0)" }, forHTTPHeaderField: "Authorization")
            } catch {
                respond(connection: box.connection, status: 401, body: Self.jsonError("sign in to the MCP server again"))
                return
            }
        }
        if !body.isEmpty {
            request.httpBody = body
        }
        try Task.checkCancellation()
        let client = self.http
        defer { client.invalidateAndCancel() }
        var (stream, response) = try await client.bytes(for: request)
        var http = response as? HTTPURLResponse
        if let oauthToken, http?.statusCode == 401,
           let refreshed = try? await MCPOAuth.accessToken(serverID: serverID, rejectedToken: oauthToken) {
            request.setValue("Bearer \(refreshed)", forHTTPHeaderField: "Authorization")
            (stream, response) = try await client.bytes(for: request)
            http = response as? HTTPURLResponse
        }
        guard let http else {
            throw URLError(.badServerResponse)
        }
        if let upstreamSession = http.value(forHTTPHeaderField: "Mcp-Session-Id") {
            let authorized = state.withLock {
                guard let token = clientHeaders[Self.sessionHeader.lowercased()] else { return false }
                return $0.policy.bindUpstreamSession(upstreamSession, to: token, route: serverID, now: .now)
            }
            guard authorized else { throw URLError(.userAuthenticationRequired) }
        }
        try await writeBack(box: box, response: http, stream: stream)
    }

    private func writeBack(box: ConnectionBox, response: HTTPURLResponse, stream: URLSession.AsyncBytes) async throws {
        let contentType = response.value(forHTTPHeaderField: "Content-Type")
        var headers: [(String, String)] = []
        if let contentType {
            headers.append(("Content-Type", contentType))
        }
        if let sessionID = response.value(forHTTPHeaderField: "Mcp-Session-Id") {
            headers.append(("Mcp-Session-Id", sessionID))
        }
        if let cacheControl = response.value(forHTTPHeaderField: "Cache-Control") {
            headers.append(("Cache-Control", cacheControl))
        }
        if let wwwAuth = response.value(forHTTPHeaderField: "WWW-Authenticate") {
            headers.append(("WWW-Authenticate", wwwAuth))
        }
        let connection = box.connection
        if contentType?.lowercased().contains("text/event-stream") == true {
            headers.append(("Transfer-Encoding", "chunked"))
            headers.append(("Connection", "close"))
            await send(connection, Data(Self.statusHead(status: response.statusCode, headers: headers).utf8))
            do {
                var buffer = Data()
                for try await byte in stream {
                    buffer.append(byte)
                    if byte == UInt8(ascii: "\n") || buffer.count >= 16_384 {
                        await send(connection, Self.chunk(buffer))
                        buffer.removeAll(keepingCapacity: true)
                    }
                }
                if !buffer.isEmpty {
                    await send(connection, Self.chunk(buffer))
                }
            } catch {
            }
            await send(connection, Data("0\r\n\r\n".utf8))
            connection.cancel()
            forget(connection)
        } else {
            // The request is bounded by `bodyLimit`; bound the non-SSE response the same way
            // so a misbehaving upstream can't OOM the proxy by streaming without end.
            var payload = Data()
            if response.expectedContentLength > 0 {
                payload.reserveCapacity(min(Int(response.expectedContentLength), Self.bodyLimit))
            }
            do {
                for try await byte in stream {
                    payload.append(byte)
                    if payload.count > Self.bodyLimit {
                        throw MCPProxyError.responseTooLarge
                    }
                }
            } catch MCPProxyError.responseTooLarge {
                Self.log.error("upstream response exceeded \(Self.bodyLimit) bytes; dropping")
                respond(connection: box.connection, status: 502, body: Self.jsonError("The upstream response was too large."))
                return
            } catch {
                connection.cancel()
                forget(connection)
                return
            }

            headers.append(("Content-Length", "\(payload.count)"))
            headers.append(("Connection", "close"))
            var out = Data(Self.statusHead(status: response.statusCode, headers: headers).utf8)
            out.append(payload)
            await send(connection, out)
            connection.cancel()
            forget(connection)
        }
    }

    private static func chunk(_ payload: Data) -> Data {
        var frame = Data((String(payload.count, radix: 16) + "\r\n").utf8)
        frame.append(payload)
        frame.append(Data("\r\n".utf8))
        return frame
    }

    private func send(_ connection: NWConnection, _ data: Data) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            connection.send(content: data, completion: .contentProcessed { _ in
                continuation.resume()
            })
        }
    }

    private func respond(connection: NWConnection, status: Int, body: Data) {
        var out = Data(Self.statusHead(status: status, headers: [
            ("Content-Type", "application/json"),
            ("Content-Length", "\(body.count)"),
            ("Connection", "close"),
        ]).utf8)
        out.append(body)
        connection.send(content: out, completion: .contentProcessed { [weak self] _ in
            connection.cancel()
            self?.forget(connection)
        })
    }

    private static func statusHead(status: Int, headers: [(String, String)]) -> String {
        var head = "HTTP/1.1 \(status) \(reasonPhrase(for: status))\r\n"
        for (name, value) in headers {
            head += "\(name): \(value)\r\n"
        }
        head += "\r\n"
        return head
    }

    private static func reasonPhrase(for status: Int) -> String {
        switch status {
        case 200: "OK"
        case 201: "Created"
        case 202: "Accepted"
        case 204: "No Content"
        case 400: "Bad Request"
        case 401: "Unauthorized"
        case 403: "Forbidden"
        case 404: "Not Found"
        case 405: "Method Not Allowed"
        case 411: "Length Required"
        case 413: "Content Too Large"
        case 500: "Internal Server Error"
        case 502: "Bad Gateway"
        default:
            if (200..<300).contains(status) { "OK" } else { "Error" }
        }
    }

    private static func jsonError(_ message: String) -> Data {
        let escaped = message
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
        return Data("{\"error\":\"\(escaped)\"}".utf8)
    }
}

private final class MCPUpstreamRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        guard let source = task.originalRequest?.url, let destination = request.url,
              MCPProxyPolicy.allowsRedirect(from: source, to: destination) else {
            completionHandler(nil)
            return
        }
        completionHandler(request)
    }
}
