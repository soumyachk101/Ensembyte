/**
 * [INPUT]: Uses StdioProcess and temporary fixture CLIs.
 * [OUTPUT]: Exercises framing errors, fingerprint classification, owned child shutdown, and descendant reaping.
 * [POS]: Tests the shared provider subprocess boundary using synthetic local processes.
 * [PROTOCOL]: Update this header on change, then check AGENTS.md
 */
import Foundation
import XCTest

@testable import Ensembyte

final class ProviderProcessLifecycleTests: XCTestCase {
    func testPersistedProcessEvidenceClassifiesStaleAndUnavailableIdentity() {
        let saved = StdioProcess.Fingerprint(pid: 123, seconds: 12, microseconds: 34)
        let reused = StdioProcess.Fingerprint(pid: 123, seconds: 12, microseconds: 35)
        XCTAssertEqual(StdioProcess.inspect(nil, lookup: { _ in
            XCTFail("Legacy data has no process to inspect.")
            return nil
        }), .notRecorded)
        XCTAssertEqual(StdioProcess.inspect(saved, lookup: { _ in nil }), .unavailable)
        XCTAssertEqual(StdioProcess.inspect(saved, lookup: { _ in reused }), .different)
        XCTAssertEqual(StdioProcess.inspect(saved, lookup: { pid in
            XCTAssertEqual(pid, saved.pid)
            return saved
        }), .matches)
    }

    func testContentLengthTransportRejectsMalformedJSON() async throws {
        let fixture = try TemporaryTestWorkspace()
        defer { fixture.cleanUp() }
        let cli = try fixture.writeCLI(
            """
            #!/bin/sh
            printf 'Content-Length: 3\\r\\n\\r\\nabc'
            """
        )
        let child = StdioProcess(
            executable: cli, arguments: [], directory: fixture.directory,
            environment: fixture.environment, framing: .contentLength
        )
        try child.start()
        defer { child.terminate() }
        for await _ in child.messages {
            XCTFail("Protocol errors must never become provider messages.")
        }
        XCTAssertEqual(child.failureReason, "The agent sent malformed JSON.")
    }

    func testLineTransportPreservesBannersAndFinalJSONWithoutNewline() async throws {
        let fixture = try TemporaryTestWorkspace()
        defer { fixture.cleanUp() }
        let cli = try fixture.writeCLI(
            """
            #!/bin/sh
            printf 'fixture banner\\n{"done":true}'
            """
        )
        let child = StdioProcess(
            executable: cli, arguments: [], directory: fixture.directory, environment: fixture.environment
        )
        try child.start()
        defer { child.terminate() }
        var messages: [JSONValue] = []
        for await message in child.messages { messages.append(message) }
        XCTAssertEqual(messages, [.object(["done": .bool(true)])])
        XCTAssertNil(child.failureReason)
    }

    func testRepeatedStopDrainsHungFixture() async throws {
        let fixture = try TemporaryTestWorkspace()
        defer { fixture.cleanUp() }
        let cli = try fixture.writeCLI(
            """
            #!/bin/sh
            exec /bin/sleep 20
            """
        )
        let child = StdioProcess(
            executable: cli, arguments: [], directory: fixture.directory, environment: fixture.environment
        )
        try child.start()
        child.terminate()
        await child.terminateAndWait(timeout: 5)
        XCTAssertFalse(child.isRunning)
    }
    func testBufferedOutputBudgetIsSharedAndReleased() async throws {
        let fixture = try TemporaryTestWorkspace()
        defer { fixture.cleanUp() }
        let cli = try fixture.writeCLI(
            """
            #!/bin/sh
            printf '{"value":"fixture"}\\n'
            """
        )
        let budget = StdioProcess.OutputBudget(bytes: 30, messages: 10)
        func makeChild() -> StdioProcess {
            StdioProcess(executable: cli, arguments: [], directory: fixture.directory,
                         environment: fixture.environment, aggregateOutput: budget)
        }
        let first = makeChild()
        try first.start()
        _ = await first.waitForExit()
        let deadline = ContinuousClock.now + .seconds(2)
        while budget.bufferedMessages == 0, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertGreaterThan(budget.bufferedBytes, 0)

        let second = makeChild()
        try second.start()
        for await _ in second.messages { XCTFail("Shared output capacity should be exhausted.") }
        XCTAssertEqual(second.failureReason, "The agent output backlog exceeded the shared limit.")

        var consumed = 0
        for await _ in first.messages { consumed += 1 }
        XCTAssertEqual(consumed, 1)
        XCTAssertEqual(budget.bufferedBytes, 0)

        let third = makeChild()
        try third.start()
        for await _ in third.messages { consumed += 1 }
        XCTAssertEqual(consumed, 2)
        XCTAssertNil(third.failureReason)
    }

    func testRPCRejectsInvalidNumericIdentifiersWithoutRounding() {
        XCTAssertNil(RPCID(.double(Double.greatestFiniteMagnitude)))
        XCTAssertNil(RPCID(.double(1.5)))
        XCTAssertEqual(RPCID(.double(1)), .int(1))
    }

    @MainActor
    func testRPCDeadlineAndCancellationDrainAHungConnection() async throws {
        let fixture = try TemporaryTestWorkspace()
        defer { fixture.cleanUp() }
        let shell = try fixture.writeCLI("#!/bin/sh\nexec /bin/sleep 20\n")
        let process = StdioProcess(executable: shell, arguments: [], directory: fixture.directory,
                                   environment: fixture.environment)
        let rpc = JSONRPCConnection(process: process, sendsVersion: true)
        try rpc.start()
        defer { rpc.close() }

        do {
            _ = try await rpc.request("fixture/timeout", timeout: .milliseconds(25))
            XCTFail("The RPC deadline must resolve the waiting caller.")
        } catch let failure as RPCError {
            XCTAssertEqual(failure.code, -32001)
        }

        let pending = Task { try await rpc.request("fixture/cancel", timeout: .seconds(10)) }
        pending.cancel()
        do {
            _ = try await pending.value
            XCTFail("A cancelled RPC must not wait for the process.")
        } catch is CancellationError {}
        await rpc.closeAndWait(timeout: 5)
        XCTAssertFalse(process.isRunning)
    }

    @MainActor
    func testOptInRPCDeadlineNotifiesTheServerOfCancellation() async throws {
        let fixture = try TemporaryTestWorkspace()
        defer { fixture.cleanUp() }
        let shell = try fixture.writeCLI("""
            #!/bin/sh
            read -r request
            read -r cancellation
            printf '%s' "$cancellation" > cancellation.json
            """)
        let process = StdioProcess(executable: shell, arguments: [], directory: fixture.directory,
                                   environment: fixture.environment)
        let rpc = JSONRPCConnection(process: process, sendsVersion: true, sendsCancellation: true)
        try rpc.start()
        defer { rpc.close() }
        do {
            _ = try await rpc.request("fixture/request", timeout: .milliseconds(50))
            XCTFail("Expected the request to expire.")
        } catch let failure as RPCError {
            XCTAssertEqual(failure.code, -32001)
        }
        await rpc.waitForProcessExit(timeout: 3)
        let marker = fixture.directory.appending(path: "cancellation.json")
        let message = try XCTUnwrap(JSONValue.parse(Data(contentsOf: marker)))
        XCTAssertEqual(message["method"]?.string, "$/cancelRequest")
        XCTAssertEqual(message["params"]?["id"], .int(1))
    }

    @MainActor
    func testRPCRejectsUnsupportedVersionAndClosesBeforeDelivery() async throws {
        let fixture = try TemporaryTestWorkspace()
        defer { fixture.cleanUp() }
        let shell = try fixture.writeCLI("""
            #!/bin/sh
            read -r request
            printf '{"jsonrpc":"1.0","id":1,"result":true}\\n'
            """)
        let process = StdioProcess(executable: shell, arguments: [], directory: fixture.directory,
                                   environment: fixture.environment)
        let rpc = JSONRPCConnection(process: process, sendsVersion: true)
        try rpc.start()
        defer { rpc.close() }
        do {
            _ = try await rpc.request("fixture/start", timeout: .seconds(2))
            XCTFail("The unsupported version must not deliver a response.")
        } catch let failure as RPCError {
            XCTAssertEqual(failure.message, "The agent used an unsupported JSON-RPC version.")
        }
        XCTAssertTrue(rpc.isClosed)
    }

    @MainActor
    func testGracefulShutdownSendsTheRequestBeforeClosing() async throws {
        let fixture = try TemporaryTestWorkspace()
        defer { fixture.cleanUp() }
        let shell = try fixture.writeCLI("""
            #!/bin/sh
            read -r request
            case "$request" in
                *runtime.shutdown*) printf 'received' > shutdown-marker ;;
            esac
            printf '{"jsonrpc":"2.0","id":1,"result":true}\\n'
            """)
        let process = StdioProcess(executable: shell, arguments: [], directory: fixture.directory,
                                   environment: fixture.environment)
        let rpc = JSONRPCConnection(process: process, sendsVersion: true)
        try rpc.start()
        defer { rpc.close() }

        await rpc.closeGracefully(method: "runtime.shutdown", timeout: .seconds(1))
        await rpc.waitForProcessExit(timeout: 3)

        let marker = fixture.directory.appending(path: "shutdown-marker")
        XCTAssertEqual(try String(contentsOf: marker, encoding: .utf8), "received")
        XCTAssertTrue(rpc.isClosed)
        XCTAssertFalse(process.isRunning)
    }

    nonisolated func testTwoThousandConcurrentReservationsRestoreAllOutputCapacity() async {
        let budget = StdioProcess.OutputBudget(bytes: 2_000, messages: 2_000)
        let reserved = await withTaskGroup(of: Bool.self, returning: Int.self) { group in
            for _ in 0..<2_000 {
                group.addTask { budget.acquire(1) }
            }
            var count = 0
            for await accepted in group { if accepted { count += 1 } }
            return count
        }
        XCTAssertEqual(reserved, 2_000)
        XCTAssertFalse(budget.acquire(1))
        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<reserved { group.addTask { budget.release(1) } }
        }
        XCTAssertEqual(budget.bufferedBytes, 0)
    }

    func testContentLengthTransportReportsAnIncompleteFinalFrame() async throws {
        let fixture = try TemporaryTestWorkspace()
        defer { fixture.cleanUp() }
        let cli = try fixture.writeCLI("""
            #!/bin/sh
            printf 'Content-Length: 10\\r\\n\\r\\n{}'
            """)
        let child = StdioProcess(executable: cli, arguments: [], directory: fixture.directory,
                                 environment: fixture.environment, framing: .contentLength)
        try child.start()
        defer { child.terminate() }
        for await _ in child.messages { XCTFail("An incomplete frame must never be delivered.") }
        XCTAssertEqual(child.failureReason, "The agent closed an incomplete message.")
    }

    func testBoundedTeardownStopsAChildThatIgnoresTermination() async throws {
        let fixture = try TemporaryTestWorkspace()
        defer { fixture.cleanUp() }
        let cli = try fixture.writeCLI("""
            #!/bin/sh
            trap '' TERM
            printf '{"ready":true}\\n'
            exec /bin/sleep 20
            """)
        let child = StdioProcess(executable: cli, arguments: [], directory: fixture.directory,
                                 environment: fixture.environment)
        try child.start()
        defer { child.terminate() }
        var messages = child.messages.makeAsyncIterator()
        let ready = await messages.next()
        XCTAssertEqual(ready?["ready"]?.bool, true)
        await child.terminateAndWait(timeout: 1)
        XCTAssertFalse(child.isRunning)
    }

    func testImmediateTeardownStopsAChildThatIgnoresTerminationWithoutWaiting() async throws {
        let fixture = try TemporaryTestWorkspace()
        defer { fixture.cleanUp() }
        let unrelated = Process()
        unrelated.executableURL = URL(fileURLWithPath: "/bin/sleep")
        unrelated.arguments = ["30"]
        try unrelated.run()
        defer { if unrelated.isRunning { unrelated.terminate() } }
        let cli = try fixture.writeCLI("""
            #!/bin/sh
            trap '' TERM
            printf '{"ready":true}\\n'
            exec /bin/sleep 20
            """)
        let child = StdioProcess(executable: cli, arguments: [], directory: fixture.directory,
                                 environment: fixture.environment)
        try child.start()
        var messages = child.messages.makeAsyncIterator()
        let ready = await messages.next()
        XCTAssertEqual(ready?["ready"]?.bool, true)
        child.terminateImmediately()
        let deadline = Date().addingTimeInterval(2)
        while child.isRunning, Date() < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertFalse(child.isRunning)
        XCTAssertTrue(unrelated.isRunning)
    }

    func testShellTimeoutReapsTheDescendantItStarted() async throws {
        let fixture = try TemporaryTestWorkspace()
        defer { fixture.cleanUp() }
        let unrelated = Process()
        unrelated.executableURL = URL(fileURLWithPath: "/bin/sleep")
        unrelated.arguments = ["30"]
        try unrelated.run()
        defer { if unrelated.isRunning { unrelated.terminate() } }
        let pidFile = fixture.directory.appending(path: "child.pid")
        let cli = try fixture.writeCLI("""
            #!/bin/sh
            /bin/sleep 30 &
            echo $! > '\(pidFile.path)'
            exec /bin/sleep 30
            """)
        let result = try await Shell.run(cli, [], timeout: 1)
        let recorded = try String(decoding: Data(contentsOf: pidFile), as: UTF8.self)
        let child = try XCTUnwrap(Int32(recorded.trimmingCharacters(in: .whitespacesAndNewlines)))
        XCTAssertNotEqual(kill(child, 0), 0)
        XCTAssertTrue(unrelated.isRunning)
        XCTAssertNotEqual(result.status, 0)
    }

    func testSSELineBufferStopsAtTheFrameLimitAndKeepsAShortLine() throws {
        var buffer: [UInt8] = []
        XCTAssertNil(try SSELineBuffer.consume(UInt8(ascii: "a"), into: &buffer, limit: 2))
        XCTAssertNil(try SSELineBuffer.consume(UInt8(ascii: "b"), into: &buffer, limit: 2))
        XCTAssertThrowsError(try SSELineBuffer.consume(UInt8(ascii: "c"), into: &buffer, limit: 2))
        XCTAssertEqual(try SSELineBuffer.consume(10, into: &buffer, limit: 2), "ab")
        XCTAssertTrue(buffer.isEmpty)
    }

    func testACPHandshakeUsesOnlyAdvertisedCapabilitiesAndRejectsOtherVersions() throws {
        let compatible = try ACPPeerCapabilities(response: [
            "protocolVersion": 1,
            "agentCapabilities": ["loadSession": true, "mcpCapabilities": ["http": true]],
        ])
        XCTAssertTrue(compatible.loadSession)
        XCTAssertTrue(compatible.httpMCP)
        let legacy = try ACPPeerCapabilities(response: [:])
        XCTAssertFalse(legacy.loadSession)
        XCTAssertFalse(legacy.httpMCP)
        XCTAssertThrowsError(try ACPPeerCapabilities(response: ["protocolVersion": 2]))
    }

}
