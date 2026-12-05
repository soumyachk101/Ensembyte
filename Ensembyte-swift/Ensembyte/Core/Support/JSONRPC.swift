/**
 * [INPUT]: Uses JSONValue and the bounded StdioProcess transport.
 * [OUTPUT]: Exchanges RPC requests with deadlines, optional cancellation notifications, and terminal errors.
 * [POS]: Owns pending request lifetimes for providers that speak JSON-RPC.
 * [PROTOCOL]: Update this header on change, then check AGENTS.md
 */
import Foundation

enum RPCID: Hashable, Sendable {
    case int(Int)
    case string(String)

    init?(_ value: JSONValue) {
        switch value {
        case .int(let id): self = .int(id)
        case .double(let number):
            guard let id = Int(exactly: number) else { return nil }
            self = .int(id)
        case .string(let id): self = .string(id)
        default: return nil
        }
    }

    var json: JSONValue {
        switch self {
        case .int(let id): .int(id)
        case .string(let id): .string(id)
        }
    }

    var key: String {
        switch self {
        case .int(let id): String(id)
        case .string(let id): id
        }
    }
}

struct RPCError: LocalizedError, Sendable {
    var code: Int
    var message: String
    var data: JSONValue?

    var errorDescription: String? { message }
}

/// JSON-RPC 2.0 over a stdio process. Codex omits the `jsonrpc` member, ACP agents require it.
@MainActor
final class JSONRPCConnection {
    var onNotification: ((String, JSONValue) -> Void)?
    var onRequest: ((RPCID, String, JSONValue) -> Void)?
    var onClose: ((String) -> Void)?

    private(set) var isClosed = false
    private let process: StdioProcess
    private let sendsVersion: Bool
    private let sendsCancellation: Bool
    private var nextID = 1
    private struct Pending {
        let continuation: CheckedContinuation<JSONValue, Error>
        let timer: Task<Void, Never>?
    }

    private var pending: [RPCID: Pending] = [:]
    private var readTask: Task<Void, Never>?

    init(process: StdioProcess, sendsVersion: Bool, sendsCancellation: Bool = false) {
        self.process = process
        self.sendsVersion = sendsVersion
        self.sendsCancellation = sendsCancellation
    }

    func start() throws {
        try process.start()
        let messages = process.messages
        readTask = Task { [weak self] in
            for await message in messages {
                guard let self else { return }
                if self.process.failureReason != nil { break }
                self.handle(message)
            }
            self?.didClose()
        }
    }

    func request(_ method: String, _ params: JSONValue = .null, timeout: Duration? = .seconds(90)) async throws -> JSONValue {
        guard !isClosed else { throw RPCError(code: -32000, message: "The agent process is not running.") }
        guard pending.count < 128 else { throw RPCError(code: -32002, message: "Too many agent requests are waiting.") }
        let id = RPCID.int(nextID)
        nextID += 1
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                let timer = timeout.map { duration in
                    Task { [weak self] in
                        do {
                            try await Task.sleep(for: duration)
                            self?.cancel(id, error: RPCError(code: -32001, message: "The agent request timed out."))
                        } catch is CancellationError {
                        } catch {
                            self?.complete(id, with: .failure(error))
                        }
                    }
                }
                pending[id] = Pending(continuation: continuation, timer: timer)
                write(["id": id.json, "method": .string(method), "params": params])
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.cancel(id, error: CancellationError())
            }
        }
    }

    private func cancel(_ id: RPCID, error: Error) {
        guard pending[id] != nil else { return }
        if sendsCancellation { notify("$/cancelRequest", ["id": id.json]) }
        complete(id, with: .failure(error))
    }

    private func complete(_ id: RPCID, with result: Result<JSONValue, Error>) {
        guard let request = pending.removeValue(forKey: id) else { return }
        request.timer?.cancel()
        request.continuation.resume(with: result)
    }

    func notify(_ method: String, _ params: JSONValue = .null) {
        write(["method": .string(method), "params": params])
    }

    func respond(to id: RPCID, result: JSONValue, completion: (@MainActor (Bool) -> Void)? = nil) {
        write(["id": id.json, "result": result], completion: completion)
    }

    func respond(to id: RPCID, errorCode code: Int, message: String, completion: (@MainActor (Bool) -> Void)? = nil) {
        write(["id": id.json, "error": ["code": .int(code), "message": .string(message)]], completion: completion)
    }

    func close(reason: String? = nil) {
        process.terminate()
        didClose(reason: reason)
    }

    func closeAndWait(timeout: TimeInterval) async {
        close()
        await process.terminateAndWait(timeout: timeout)
    }

    func closeGracefully(method: String, timeout: Duration) async {
        defer { close() }
        guard !isClosed else { return }
        _ = try? await request(method, timeout: timeout)
    }

    func waitForProcessExit(timeout: TimeInterval) async {
        await process.waitUntilExit(timeout: timeout)
    }

    private func write(_ message: [String: JSONValue], completion: (@MainActor (Bool) -> Void)? = nil) {
        guard !isClosed else { completion?(false); return }
        var message = message
        if message["params"] == .null { message.removeValue(forKey: "params") }
        if sendsVersion { message["jsonrpc"] = "2.0" }
        process.send(.object(message)) { [weak self] succeeded in
            Task { @MainActor [weak self] in
                if !succeeded { self?.close() }
                completion?(succeeded)
            }
        }
    }

    private func handle(_ message: JSONValue) {
        guard !isClosed, let object = message.object else { return }
        // Some peers omit the version marker. An explicit marker must identify JSON-RPC 2.0.
        let version = object["jsonrpc"]
        guard version == nil || version == .string("2.0") else {
            process.terminate()
            didClose(reason: "The agent used an unsupported JSON-RPC version.")
            return
        }
        if let method = object["method"]?.string {
            let params = object["params"] ?? .null
            if let rawID = object["id"], let id = RPCID(rawID) {
                if let onRequest {
                    onRequest(id, method, params)
                } else {
                    respond(to: id, errorCode: -32601, message: "Method not found")
                }
            } else {
                onNotification?(method, params)
            }
            return
        }
        guard let rawID = object["id"], let id = RPCID(rawID), pending[id] != nil else { return }
        if let error = object["error"], !error.isNull {
            complete(id, with: .failure(RPCError(
                code: Self.errorCode(error["code"]),
                message: error["message"]?.string ?? "The agent returned an error.",
                data: error["data"]
            )))
        } else if let result = object["result"] {
            complete(id, with: .success(result))
        } else {
            complete(id, with: .failure(RPCError(code: -32603, message: "The agent response has no result.")))
        }
    }

    private static func errorCode(_ raw: JSONValue?) -> Int {
        switch raw {
        case .int(let code): return code
        case .double(let code): return Int(exactly: code) ?? -32603
        default: return -32603
        }
    }

    private func didClose(reason: String? = nil) {
        guard !isClosed else { return }
        isClosed = true
        let tail = reason ?? process.failureReason ?? process.errorTail.trimmed
        let failure = RPCError(code: -32000, message: tail.isEmpty ? "The agent process exited." : tail)
        for id in Array(pending.keys) { complete(id, with: .failure(failure)) }
        onClose?(tail)
    }

}

extension RPCError {
    init(code: Int, message: String) {
        self.init(code: code, message: message, data: nil)
    }
}
