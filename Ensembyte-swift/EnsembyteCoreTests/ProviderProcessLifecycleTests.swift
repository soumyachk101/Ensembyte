/**
 * [INPUT]: Uses StdioProcess and temporary fixture CLIs.
 * [OUTPUT]: Exercises protocol framing errors, trailing line compatibility, and stopping a child.
 * [POS]: Tests the shared provider subprocess boundary using synthetic local processes.
 * [PROTOCOL]: Update this header on change, then check AGENTS.md
 */
import Foundation
import XCTest

@testable import Ensembyte

final class ProviderProcessLifecycleTests: XCTestCase {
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
        while budget.bufferedBytes == 0, ContinuousClock.now < deadline {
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

}
