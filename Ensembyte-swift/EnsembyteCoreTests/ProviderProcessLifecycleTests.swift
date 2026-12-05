/**
 * [INPUT]: Uses StdioProcess, Shell, SSELineBuffer, OpenAICompatibleSession, and temporary fixture CLIs.
 * [OUTPUT]: Exercises framing errors, fingerprint classification, launch-bound descendant reaping, and bounded HTTP/SSE stream limits.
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
        let script = fixture.directory.appending(path: "spawn.sh")
        try Data("""
            /bin/sleep 30 &
            echo $! > '\(pidFile.path)'
            exec /bin/sleep 30
            """.utf8).write(to: script)
        let result = try await Shell.run(URL(fileURLWithPath: "/bin/sh"), [script.path], timeout: 0.5)
        let recorded = try String(decoding: Data(contentsOf: pidFile), as: UTF8.self)
        let child = try XCTUnwrap(Int32(recorded.trimmingCharacters(in: .whitespacesAndNewlines)))
        defer { kill(child, SIGKILL) }
        let deadline = Date().addingTimeInterval(2)
        while kill(child, 0) == 0, Date() < deadline {
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertNotEqual(kill(child, 0), 0)
        XCTAssertTrue(unrelated.isRunning)
        XCTAssertNotEqual(result.status, 0)
    }

    func testShellTimeoutReapsDescendantIgnoringTermAndPreservesUnrelated() async throws {
        let fixture = try TemporaryTestWorkspace()
        defer { fixture.cleanUp() }
        let unrelated = Process()
        unrelated.executableURL = URL(fileURLWithPath: "/bin/sleep")
        unrelated.arguments = ["30"]
        try unrelated.run()
        defer { if unrelated.isRunning { unrelated.terminate() } }
        let pidFile = fixture.directory.appending(path: "stubborn-child.pid")
        let script = fixture.directory.appending(path: "spawn-stubborn.sh")
        try Data("""
            (trap '' TERM; exec /bin/sleep 30) &
            echo $! > '\(pidFile.path)'
            exec /bin/sleep 30
            """.utf8).write(to: script)
        let result = try await Shell.run(URL(fileURLWithPath: "/bin/sh"), [script.path], timeout: 0.4)
        let recorded = try String(decoding: Data(contentsOf: pidFile), as: UTF8.self)
        let child = try XCTUnwrap(Int32(recorded.trimmingCharacters(in: .whitespacesAndNewlines)))
        defer { kill(child, SIGKILL) }
        let deadline = Date().addingTimeInterval(3)
        while kill(child, 0) == 0, Date() < deadline {
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertNotEqual(kill(child, 0), 0)
        XCTAssertTrue(unrelated.isRunning)
        XCTAssertNotEqual(result.status, 0)
    }

    func testProcessTreeRejectsRecycledParentIdentityAndMismatchedParents() {
        let rootFP = StdioProcess.Fingerprint(pid: 100, seconds: 10, microseconds: 1)
        let rootIdentity = StdioProcess.ProcessIdentity(fingerprint: rootFP, parent: 1)
        let validChildFP = StdioProcess.Fingerprint(pid: 101, seconds: 10, microseconds: 2)
        let validChild = StdioProcess.ProcessIdentity(fingerprint: validChildFP, parent: 100)
        let hijackedChildFP = StdioProcess.Fingerprint(pid: 102, seconds: 20, microseconds: 9)
        let hijackedChild = StdioProcess.ProcessIdentity(fingerprint: hijackedChildFP, parent: 999)

        // Simulate PID 100 being recycled during child enumeration.
        var rootLookupCount = 0
        let recycledResult = StdioProcess.processTree(
            rootIdentity: rootIdentity,
            lookup: { pid in
                switch pid {
                case 100:
                    rootLookupCount += 1
                    let sec: UInt64 = rootLookupCount <= 1 ? 10 : 99
                    return StdioProcess.ProcessIdentity(
                        fingerprint: .init(pid: 100, seconds: sec, microseconds: 1),
                        parent: 1
                    )
                case 101: return validChild
                case 102: return hijackedChild
                default: return nil
                }
            },
            listChildren: { pid, buf, bytes in
                guard pid == 100, let buf else { return 0 }
                let cap = Int(bytes) / MemoryLayout<pid_t>.stride
                if cap >= 2 {
                    buf[0] = 101
                    buf[1] = 102
                    return 2
                }
                return 2
            }
        )
        XCTAssertTrue(recycledResult.nodes.isEmpty, "Recycled root during enumeration must abort without collecting children.")

        // Valid root should keep only validChild (parent == 100) and skip hijackedChild (parent == 999).
        let filteredResult = StdioProcess.processTree(
            rootIdentity: rootIdentity,
            lookup: { pid in
                switch pid {
                case 100: return rootIdentity
                case 101: return validChild
                case 102: return hijackedChild
                default: return nil
                }
            },
            listChildren: { pid, buf, bytes in
                guard pid == 100, let buf else { return 0 }
                let cap = Int(bytes) / MemoryLayout<pid_t>.stride
                guard cap >= 2 else { return 0 }
                buf[0] = 101
                buf[1] = 102
                return 2
            }
        )
        XCTAssertEqual(filteredResult.nodes, [validChild, rootIdentity])
        XCTAssertFalse(filteredResult.truncated)
    }

    func testProcessTreeGrowsBufferAndCapsTraversalAtMaxNodes() {
        let rootIdentity = StdioProcess.ProcessIdentity(
            fingerprint: .init(pid: 200, seconds: 50, microseconds: 1),
            parent: 1
        )
        var identities: [pid_t: StdioProcess.ProcessIdentity] = [200: rootIdentity]
        var allChildren: [pid_t] = []
        for offset in 1...80 {
            let pid = pid_t(200 + offset)
            identities[pid] = StdioProcess.ProcessIdentity(
                fingerprint: .init(pid: pid, seconds: 50, microseconds: UInt64(offset + 1)),
                parent: 200
            )
            allChildren.append(pid)
        }
        let grown = StdioProcess.processTree(
            rootIdentity: rootIdentity,
            maxChildBuffer: 256,
            maxNodes: 100,
            lookup: { identities[$0] },
            listChildren: { pid, buf, bytes in
                guard pid == 200, let buf else { return 0 }
                let cap = Int(bytes) / MemoryLayout<pid_t>.stride
                let written = min(cap, allChildren.count)
                for i in 0..<written { buf[i] = allChildren[i] }
                // If cap <= 32, returns cap so tree walker must double capacity.
                return Int32(written)
            }
        )
        XCTAssertEqual(grown.nodes.count, 81)
        XCTAssertEqual(grown.nodes.last, rootIdentity)
        XCTAssertFalse(grown.truncated)

        // When exceeding maxChildBuffer and maxNodes, it must still return bounded nodes and mark truncated instead of dropping all.
        let capped = StdioProcess.processTree(
            rootIdentity: rootIdentity,
            maxChildBuffer: 16,
            maxNodes: 10,
            lookup: { identities[$0] },
            listChildren: { pid, buf, bytes in
                guard pid == 200, let buf else { return 0 }
                let cap = Int(bytes) / MemoryLayout<pid_t>.stride
                let written = min(cap, allChildren.count)
                for i in 0..<written { buf[i] = allChildren[i] }
                return Int32(written)
            }
        )
        XCTAssertEqual(capped.nodes.count, 10)
        XCTAssertTrue(capped.truncated)
    }

    func testParentExitWithPendingDescendantsAndReleasedReferenceStillReapsOnImmediateCleanup() async throws {
        let fixture = try TemporaryTestWorkspace()
        defer { fixture.cleanUp() }
        let unrelated = Process()
        unrelated.executableURL = URL(fileURLWithPath: "/bin/sleep")
        unrelated.arguments = ["30"]
        try unrelated.run()
        defer { if unrelated.isRunning { unrelated.terminate() } }

        let childPIDFile = fixture.directory.appending(path: "descendant.pid")
        let cli = try fixture.writeCLI("""
            #!/bin/sh
            (trap '' TERM; exec /bin/sleep 30) &
            echo $! > '\(childPIDFile.path)'
            printf '{"ready":true}\\n'
            exec /bin/sleep 20
            """)

        var optionalChild: StdioProcess? = StdioProcess(
            executable: cli, arguments: [], directory: fixture.directory, environment: fixture.environment
        )
        try optionalChild!.start()
        var messages = optionalChild!.messages.makeAsyncIterator()
        let ready = await messages.next()
        XCTAssertEqual(ready?["ready"]?.bool, true)

        let childPID = try XCTUnwrap(
            Int32(String(decoding: Data(contentsOf: childPIDFile), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))
        )
        defer { kill(childPID, SIGKILL) }

        // Start graceful termination (parent dies immediately on SIGTERM, descendant ignores SIGTERM).
        optionalChild!.terminate()
        let exited = await optionalChild!.waitForExit()
        XCTAssertNotEqual(exited, 0)
        // Drop strong Swift reference to StdioProcess while descendant is still pending delayed SIGKILL.
        optionalChild = nil

        // Descendant should still be alive right after parent exits (ignoring SIGTERM),
        // and terminateRunningImmediately() must reap it even though parent exited and Swift object is nil.
        XCTAssertEqual(kill(childPID, 0), 0)
        StdioProcess.terminateRunningImmediately()

        let deadline = Date().addingTimeInterval(2)
        while kill(childPID, 0) == 0, Date() < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertNotEqual(kill(childPID, 0), 0)
        XCTAssertTrue(unrelated.isRunning)
    }

    func testConcurrentGracefulAndImmediateShutdownReapsStubbornDescendant() async throws {
        let fixture = try TemporaryTestWorkspace()
        defer { fixture.cleanUp() }
        let unrelated = Process()
        unrelated.executableURL = URL(fileURLWithPath: "/bin/sleep")
        unrelated.arguments = ["30"]
        try unrelated.run()
        defer { if unrelated.isRunning { unrelated.terminate() } }

        let childPIDFile = fixture.directory.appending(path: "concurrent-child.pid")
        let cli = try fixture.writeCLI("""
            #!/bin/sh
            (trap '' TERM; exec /bin/sleep 30) &
            echo $! > '\(childPIDFile.path)'
            trap '' TERM
            printf '{"ready":true}\\n'
            exec /bin/sleep 20
            """)
        let child = StdioProcess(
            executable: cli, arguments: [], directory: fixture.directory, environment: fixture.environment
        )
        try child.start()
        var messages = child.messages.makeAsyncIterator()
        let ready = await messages.next()
        XCTAssertEqual(ready?["ready"]?.bool, true)
        let descPID = try XCTUnwrap(
            Int32(String(decoding: Data(contentsOf: childPIDFile), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))
        )
        defer { kill(descPID, SIGKILL) }

        await withTaskGroup(of: Void.self) { group in
            group.addTask { child.terminate() }
            group.addTask { child.terminateImmediately() }
        }

        let deadline = Date().addingTimeInterval(2)
        while (child.isRunning || kill(descPID, 0) == 0), Date() < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertFalse(child.isRunning)
        XCTAssertNotEqual(kill(descPID, 0), 0)
        XCTAssertTrue(unrelated.isRunning)
    }

    func testShutdownKillsDescendantSpawnedDuringGracePeriod() async throws {
        let fixture = try TemporaryTestWorkspace()
        defer { fixture.cleanUp() }
        let lateChildFile = fixture.directory.appending(path: "late-child.pid")
        let spawnedFlag = fixture.directory.appending(path: "spawned")
        let cli = try fixture.writeCLI("""
            #!/bin/sh
            spawn_late() {
                (trap '' TERM; exec /bin/sleep 30) &
                echo $! > '\(lateChildFile.path)'
                touch '\(spawnedFlag.path)'
            }
            trap spawn_late TERM
            printf '{"ready":true}\\n'
            while true; do /bin/sleep 1; done
            """)
        let child = StdioProcess(
            executable: cli, arguments: [], directory: fixture.directory, environment: fixture.environment
        )
        try child.start()
        var messages = child.messages.makeAsyncIterator()
        let ready = await messages.next()
        XCTAssertEqual(ready?["ready"]?.bool, true)

        child.terminate()
        let spawnDeadline = Date().addingTimeInterval(2)
        while !FileManager.default.fileExists(atPath: spawnedFlag.path), Date() < spawnDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: spawnedFlag.path))
        let latePID = try XCTUnwrap(
            Int32(String(decoding: Data(contentsOf: lateChildFile), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))
        )
        defer { kill(latePID, SIGKILL) }

        await child.terminateAndWait(timeout: 1)
        let deadline = Date().addingTimeInterval(2)
        while (child.isRunning || kill(latePID, 0) == 0), Date() < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertFalse(child.isRunning)
        XCTAssertNotEqual(kill(latePID, 0), 0)
    }

    func testSSELineBufferHandlesCRLFBareCRUTF8EOFLimitAndErrorDescription() throws {
        var buffer = SSELineBuffer(limit: 8)
        let input = Array("ab\r\ncd\r😀\nxy".utf8)
        var lines: [String] = []
        for byte in input {
            if let line = try buffer.consume(byte) { lines.append(line) }
        }
        if let tail = buffer.finish() { lines.append(tail) }
        XCTAssertEqual(lines, ["ab", "cd", "😀", "xy"])

        var bounded = SSELineBuffer(limit: 2)
        XCTAssertNil(try bounded.consume(UInt8(ascii: "a")))
        XCTAssertNil(try bounded.consume(UInt8(ascii: "b")))
        do {
            _ = try bounded.consume(UInt8(ascii: "c"))
            XCTFail("Expected SSELineBuffer.TooLong")
        } catch let error as SSELineBuffer.TooLong {
            XCTAssertFalse((error.errorDescription ?? "").isEmpty)
        }
        // Empty line after error resets state and still works.
        XCTAssertEqual(try bounded.consume(10), "")
    }

    func testOpenAIBoundedErrorBodyStopsAtLimitWithoutNewlines() async throws {
        let payload = Array(repeating: UInt8(ascii: "x"), count: 10_000)
        let stream = AsyncStream<UInt8> { continuation in
            for byte in payload { continuation.yield(byte) }
            continuation.finish()
        }
        let body = try await OpenAICompatibleSession.readBoundedErrorBody(from: stream, limit: 128)
        XCTAssertEqual(body.utf8.count, 128)
    }

    func testOpenAIStreamAccumulatorEnforcesToolCountAggregateBytesAndTextLimits() throws {
        let limits = OpenAICompatibleSession.StreamResourceLimits(
            errorBodyBytes: 64,
            sseLineBytes: 128,
            contentBytes: 10,
            reasoningBytes: 8,
            maxToolCalls: 2,
            aggregateToolCallBytes: 20
        )
        var acc = OpenAICompatibleSession.StreamAccumulatorState()
        try acc.appendContent("12345", limits: limits)
        XCTAssertThrowsError(try acc.appendContent("678901", limits: limits))

        try acc.appendReasoning("1234", limits: limits)
        XCTAssertThrowsError(try acc.appendReasoning("56789", limits: limits))

        try acc.appendToolCall(index: 0, id: "id0", name: "read", arguments: "{\"a\":1}", limits: limits)
        try acc.appendToolCall(index: 1, id: "i1", name: "ls", arguments: "{}", limits: limits)
        // Exceeding maxToolCalls
        XCTAssertThrowsError(try acc.appendToolCall(index: 2, id: "i2", name: "x", arguments: "", limits: limits))
        // Exceeding aggregateToolCallBytes across existing accumulators (currently 14 + 4 = 18; +5 -> 23 > 20)
        XCTAssertThrowsError(try acc.appendToolCall(index: 1, id: "", name: "", arguments: "12345", limits: limits))
    }

    func testOpenAIStreamDrainStopsOnDonePropagatesLimitErrorAndCancels() async throws {
        // 1. [DONE] without trailing newline stops cleanly and preserves preceding text.
        let doneBytes = AsyncStream<UInt8> { continuation in
            let text = "data: {\"choices\":[{\"delta\":{\"content\":\"ok\"}}]}\r\ndata: [DONE]"
            for b in text.utf8 { continuation.yield(b) }
            continuation.finish()
        }
        var collectedText = ""
        let doneStream = AsyncStream<OpenAICompatibleSession.StreamChunk> { continuation in
            let coalescer = OpenAICompatibleSession.StreamCoalescer(continuation: continuation)
            Task {
                do {
                    try await OpenAICompatibleSession.drainSSEBytes(
                        bytes: doneBytes, into: coalescer, contextWindow: 8_192, lineLimit: 256
                    )
                } catch {
                    await coalescer.fail(chunkError: error)
                }
            }
        }
        for await chunk in doneStream {
            if case .text(let s) = chunk { collectedText += s }
            if case .transportError(let err) = chunk { XCTFail("Unexpected error: \(err)") }
        }
        XCTAssertEqual(collectedText, "ok")

        // 2. Oversized line propagates SSELineBuffer.TooLong without retrying as transient transport error.
        let longBytes = AsyncStream<UInt8> { continuation in
            for b in "data: 1234567890\n".utf8 { continuation.yield(b) }
            continuation.finish()
        }
        var receivedTooLong = false
        let errorStream = AsyncStream<OpenAICompatibleSession.StreamChunk> { continuation in
            let coalescer = OpenAICompatibleSession.StreamCoalescer(continuation: continuation)
            Task {
                do {
                    try await OpenAICompatibleSession.drainSSEBytes(
                        bytes: longBytes, into: coalescer, contextWindow: 8_192, lineLimit: 8
                    )
                } catch {
                    await coalescer.fail(chunkError: error)
                }
            }
        }
        for await chunk in errorStream {
            if case .transportError(let err) = chunk {
                XCTAssertTrue(err is SSELineBuffer.TooLong)
                receivedTooLong = true
            }
        }
        XCTAssertTrue(receivedTooLong)

        // 3. Task cancellation during infinite stream terminates drain promptly.
        let infiniteBytes = AsyncStream<UInt8> { continuation in
            let task = Task {
                while !Task.isCancelled {
                    continuation.yield(UInt8(ascii: ":"))
                    try? await Task.sleep(for: .milliseconds(5))
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
        let drainTask = Task {
            let stream = AsyncStream<OpenAICompatibleSession.StreamChunk> { continuation in
                let coalescer = OpenAICompatibleSession.StreamCoalescer(continuation: continuation)
                let worker = Task.detached {
                    try await OpenAICompatibleSession.drainSSEBytes(
                        bytes: infiniteBytes, into: coalescer, contextWindow: 8_192, lineLimit: 256
                    )
                }
                continuation.onTermination = { _ in worker.cancel() }
            }
            for await _ in stream {}
        }
        try await Task.sleep(for: .milliseconds(30))
        drainTask.cancel()
        await drainTask.value
    }

    func testMCPWireRejectsOversizedNonSSEAndSSEPayloads() async throws {
        let oversizedJSON = AsyncStream<UInt8> { continuation in
            for b in "{\"ok\":true}".utf8 { continuation.yield(b) }
            continuation.finish()
        }
        do {
            _ = try await MCPWire.readBoundedJSONBody(from: oversizedJSON, status: 200, limit: 5)
            XCTFail("Expected oversized MCP non-SSE JSON body to fail.")
        } catch is MCPHTTPError {}

        let oversizedSSE = AsyncStream<UInt8> { continuation in
            for b in "data: {\"id\":1}\n".utf8 { continuation.yield(b) }
            continuation.finish()
        }
        do {
            _ = try await MCPWire.readBoundedSSEMessage(from: oversizedSSE, id: 1, limit: 8)
            XCTFail("Expected oversized MCP SSE line to fail.")
        } catch is SSELineBuffer.TooLong {}

        let validEOF = AsyncStream<UInt8> { continuation in
            for b in "data: {\"id\":7,\"result\":true}".utf8 { continuation.yield(b) }
            continuation.finish()
        }
        let parsed = try await MCPWire.readBoundedSSEMessage(from: validEOF, id: 7, limit: 256)
        XCTAssertEqual(parsed?["result"]?.bool, true)
    }

    func testShellFastExitDoesNotLeakOwnershipAndCancellationReapsDescendants() async throws {
        let baseline = StdioProcess.trackedOwnershipCount
        for _ in 0..<20 {
            let result = try await Shell.run(URL(fileURLWithPath: "/usr/bin/true"), [], timeout: 5)
            XCTAssertTrue(result.succeeded)
        }
        XCTAssertLessThanOrEqual(StdioProcess.trackedOwnershipCount, baseline)

        let fixture = try TemporaryTestWorkspace()
        defer { fixture.cleanUp() }
        let unrelated = Process()
        unrelated.executableURL = URL(fileURLWithPath: "/bin/sleep")
        unrelated.arguments = ["30"]
        try unrelated.run()
        defer { if unrelated.isRunning { unrelated.terminate() } }

        let pidFile = fixture.directory.appending(path: "cancelled-child.pid")
        let script = fixture.directory.appending(path: "cancel-spawn.sh")
        try Data("""
            (trap '' TERM; exec /bin/sleep 30) &
            echo $! > '\(pidFile.path)'
            exec /bin/sleep 30
            """.utf8).write(to: script)

        let task = Task {
            try await Shell.run(URL(fileURLWithPath: "/bin/sh"), [script.path], timeout: 30)
        }
        let waitPIDDeadline = Date().addingTimeInterval(3)
        while !FileManager.default.fileExists(atPath: pidFile.path), Date() < waitPIDDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        let recorded = try String(decoding: Data(contentsOf: pidFile), as: UTF8.self)
        let child = try XCTUnwrap(Int32(recorded.trimmingCharacters(in: .whitespacesAndNewlines)))
        defer { kill(child, SIGKILL) }

        task.cancel()
        do {
            _ = try await task.value
            XCTFail("Expected CancellationError")
        } catch is CancellationError {}

        let deadline = Date().addingTimeInterval(3)
        while kill(child, 0) == 0, Date() < deadline {
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertNotEqual(kill(child, 0), 0)
        XCTAssertTrue(unrelated.isRunning)
    }

    func testOpenAIInfiniteErrorBodyStopsAtLimitAndSSECapsUTF8SplitAndPostDone() async throws {
        let infiniteError = AsyncStream<UInt8> { continuation in
            let producer = Task {
                while !Task.isCancelled {
                    continuation.yield(UInt8(ascii: "e"))
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in producer.cancel() }
        }
        let boundedError = try await OpenAICompatibleSession.readBoundedErrorBody(from: infiniteError, limit: 64)
        XCTAssertEqual(boundedError.utf8.count, 64)

        let ssePayload =
            "data: {\"choices\":[{\"delta\":{\"content\":\"hi \"}}]}\r\n" +
            "data: {\"choices\":[{\"delta\":{\"content\":\"😀\"}}]}\r" +
            "data: [DONE]\r\n" +
            "data: {\"choices\":[{\"delta\":{\"content\":\"ignored\"}}]}\n"
        let sseBytes = AsyncStream<UInt8> { continuation in
            for b in ssePayload.utf8 { continuation.yield(b) }
            continuation.finish()
        }
        var collected = ""
        let stream = AsyncStream<OpenAICompatibleSession.StreamChunk> { continuation in
            let coalescer = OpenAICompatibleSession.StreamCoalescer(continuation: continuation)
            Task {
                try await OpenAICompatibleSession.drainSSEBytes(
                    bytes: sseBytes, into: coalescer, contextWindow: 8_192, lineLimit: 256
                )
            }
        }
        for await chunk in stream {
            if case .text(let s) = chunk { collected += s }
            if case .transportError(let err) = chunk { XCTFail("Unexpected error: \(err)") }
        }
        XCTAssertEqual(collected, "hi 😀")

        var acc = OpenAICompatibleSession.StreamAccumulatorState()
        XCTAssertThrowsError(try acc.appendToolCall(index: -1, id: "i", name: "n", arguments: "{}"))
    }
}
