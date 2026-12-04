/**
 * [INPUT]: Uses the Debug app host, HydraGoalStore, and temporary XCTest workspaces.
 * [OUTPUT]: Checks and measures persisted Hydra reconciliation across three owned-child interruption boundaries.
 * [POS]: Exercises startup across process lifetimes and inspects the journal and local artifacts from XCTest.
 * [PROTOCOL]: Update this header on change, then check AGENTS.md
 */
#if DEBUG
import Darwin
import Foundation
import XCTest
@testable import Ensembyte

@MainActor
final class HydraProcessRestartTests: XCTestCase {
    private typealias Fixture = HydraProcessRestartFixture

    func testRestartBeforeDispatchKeepsMissingWorktreeInspectable() async throws {
        let workspace = try TemporaryTestWorkspace()
        defer { workspace.cleanUp() }
        let root = workspace.directory.resolvingSymlinksInPath()
        let worktree = root.appending(path: "owned-worktree")
        let checkpoint = try await interrupt(.beforeDispatch, in: root) { saved in
            let attempt = try XCTUnwrap(saved.tasks.first?.attempts.last)
            XCTAssertEqual(attempt.binding.worktreePath, worktree.path)
            XCTAssertFalse(FileManager.default.fileExists(atPath: worktree.path))

            let (whileOwned, startup) = try await self.recover(in: root)
            XCTAssertFalse(startup.allowsMaintenance)
            XCTAssertEqual(whileOwned, saved)
        }

        let (recovered, startup) = try await recover(in: root)
        try assertInterruptedTask(recovered, previous: checkpoint, kind: .dispatch)
        XCTAssertTrue(startup.allowsMaintenance)
        XCTAssertTrue(startup.fenced)
        XCTAssertEqual(startup.worktreeNames, ["owned-worktree"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: worktree.path))
    }

    func testRestartAfterWorktreeEffectPreservesDirtyFilesAcrossRepeatedRecovery() async throws {
        let workspace = try TemporaryTestWorkspace()
        defer { workspace.cleanUp() }
        let root = workspace.directory.resolvingSymlinksInPath()
        let worktree = root.appending(path: "owned-worktree")
        let source = root.appending(path: "repository")
        let checkpoint = try await interrupt(.dirtyWorktree, in: root) { saved in
            XCTAssertEqual(saved.tasks.first?.attempts.last?.binding.worktreePath, worktree.path)
            XCTAssertTrue(FileManager.default.fileExists(atPath: worktree.appending(path: ".git").path))
            XCTAssertEqual(try self.contents(in: worktree), "uncommitted fixture edit\n")
        }

        let (recovered, startup) = try await recover(in: root)
        try assertInterruptedTask(recovered, previous: checkpoint, kind: .dispatch)
        XCTAssertTrue(startup.allowsMaintenance)
        XCTAssertTrue(startup.fenced)
        XCTAssertEqual(startup.worktreeNames, ["owned-worktree"])

        let (repeated, repeatedStartup) = try await recover(in: root)
        XCTAssertEqual(repeated, recovered)
        XCTAssertEqual(repeatedStartup, startup)
        XCTAssertTrue(FileManager.default.fileExists(atPath: worktree.appending(path: ".git").path))
        XCTAssertEqual(try contents(in: worktree), "uncommitted fixture edit\n")
        XCTAssertEqual(try contents(in: source), "fixture baseline\n")
    }

    func testRestartAfterPublicationLaunchMarkerKeepsOutcomeUnknown() async throws {
        let workspace = try TemporaryTestWorkspace()
        defer { workspace.cleanUp() }
        let root = workspace.directory.resolvingSymlinksInPath()
        let checkpoint = try await interrupt(.publication, in: root) { saved in
            let publication = try XCTUnwrap(saved.publications.first)
            XCTAssertEqual(publication.outcome, .inProgress)
            XCTAssertEqual(publication.remoteWriteAuthorized, true)
            XCTAssertNil(publication.remote)
            XCTAssertNil(publication.requestURL)
            XCTAssertNil(publication.operation.finishedAt)
        }

        let (recovered, startup) = try await recover(in: root)
        let before = try XCTUnwrap(checkpoint.publications.first)
        let after = try XCTUnwrap(recovered.publications.first)
        XCTAssertEqual(recovered.id, checkpoint.id)
        XCTAssertEqual(recovered.revision, checkpoint.revision + 1)
        XCTAssertEqual(recovered.tasks, checkpoint.tasks)
        XCTAssertEqual(recovered.publications.count, 1)
        XCTAssertEqual(after.operation, before.operation)
        XCTAssertEqual(after.projectID, before.projectID)
        XCTAssertEqual(after.candidateCommit, before.candidateCommit)
        XCTAssertEqual(after.remoteWriteAuthorized, true)
        XCTAssertEqual(after.outcome, .recoveryRequired)
        XCTAssertTrue(recovered.isPaused)
        XCTAssertTrue(recovered.requiresRecovery)
        XCTAssertTrue(recovered.eligibleTaskIDs.isEmpty)
        XCTAssertTrue(startup.allowsMaintenance)
        XCTAssertTrue(startup.fenced)

        let (repeated, _) = try await recover(in: root)
        XCTAssertEqual(repeated, recovered)
    }

    func testApplicationRecoveryRestoresTranscriptApprovalAndDirtyEditorTogether() async throws {
        try await verifyApplicationRestart(messages: 1_000)
    }

    func testMeasureFullLocalApplicationRestart() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["ENSEMBYTE_NATIVE_BENCHMARK"] == "1",
                          "Use scripts/test_swift.sh --native-application-restart-benchmark.")
        for messages in [1_000, 10_000] {
            var samples: [Double] = []
            for _ in 0..<20 {
                samples.append(try await verifyApplicationRestart(messages: messages))
            }
            let metric = RestartMetric(measurement: "application-restart-\(messages)", samples: samples)
            let attachment = XCTAttachment(data: try JSONEncoder().encode(metric), uniformTypeIdentifier: "public.json")
            attachment.name = metric.measurement
            attachment.lifetime = .keepAlways
            add(attachment)
        }
    }

    @discardableResult
    private func verifyApplicationRestart(messages: Int) async throws -> Double {
        let workspace = try TemporaryTestWorkspace()
        defer { workspace.cleanUp() }
        let root = workspace.directory.resolvingSymlinksInPath()
        let interrupted = try await interrupt(.dirtyWorktree, in: root, applicationMessages: messages) { _ in }
        let result = try await observeRecovery(in: root, applicationMessages: messages)
        try assertInterruptedTask(result.checkpoint, previous: interrupted, kind: .dispatch)
        XCTAssertTrue(result.startup.fenced)
        XCTAssertEqual(result.startup.application, .init(messages: messages, pendingApprovals: 1,
                                                         providerProcessRetired: true, dirtyEditorRestored: true))
        XCTAssertEqual(try contents(in: root.appending(path: "owned-worktree")), "uncommitted fixture edit\n")
        return result.elapsed
    }

    func testMeasureRestartToReconciledCheckpoint() async throws {
        let environment = ProcessInfo.processInfo.environment
        try XCTSkipUnless(environment["ENSEMBYTE_NATIVE_BENCHMARK"] == "1" && EnsembyteApp.isUnitTestHost,
                          "Use scripts/test_swift.sh --native-hydra-restart-benchmark.")
        for scenario in Fixture.Scenario.allCases {
            var samples: [Double] = []
            for _ in 0..<20 {
                let workspace = try TemporaryTestWorkspace()
                defer { workspace.cleanUp() }
                let root = workspace.directory.resolvingSymlinksInPath()
                let interrupted = try await interrupt(scenario, in: root) { _ in }
                let result = try await observeRecovery(in: root)
                XCTAssertEqual(result.checkpoint.id, interrupted.id)
                XCTAssertEqual(result.checkpoint.revision, interrupted.revision + 1)
                XCTAssertTrue(result.checkpoint.isPaused)
                XCTAssertTrue(result.checkpoint.requiresRecovery)
                XCTAssertTrue(result.startup.fenced)
                XCTAssertTrue(result.startup.allowsMaintenance)
                samples.append(result.elapsed)
            }
            let metric = RestartMetric(measurement: "hydra-restart-\(scenario.rawValue)", samples: samples)
            let attachment = XCTAttachment(data: try JSONEncoder().encode(metric), uniformTypeIdentifier: "public.json")
            attachment.name = metric.measurement
            attachment.lifetime = .keepAlways
            add(attachment)
        }
    }

    private struct RestartMetric: Encodable {
        var schemaVersion = 1
        let measurement: String
        var unit = "seconds"
        let samples: [Double]
        let median: Double
        let p95: Double

        init(measurement: String, samples: [Double]) {
            self.measurement = measurement
            self.samples = samples
            let ordered = samples.sorted()
            let middle = ordered.count / 2
            median = (ordered[middle - 1] + ordered[middle]) / 2
            p95 = ordered[Int(ceil(Double(ordered.count) * 0.95)) - 1]
        }
    }

    func testFixtureRejectsUnmarkedTemporaryRoot() async throws {
        let workspace = try TemporaryTestWorkspace()
        defer { workspace.cleanUp() }
        let root = workspace.directory.resolvingSymlinksInPath()
        try FileManager.default.removeItem(at: root.appending(path: ".fixture-workspace"))
        let child = try Child(.hold(.beforeDispatch), in: root)
        defer { child.closeInput() }
        let reply = try await child.receive()
        guard case .failed(let explanation) = reply else {
            return XCTFail("The fixture accepted an unmarked root.")
        }
        XCTAssertEqual(explanation, "Invalid disposable fixture root.")
        try await child.waitForExit(reason: .exit, status: EXIT_FAILURE)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appending(path: "profile").path))
    }

    private func interrupt(
        _ scenario: Fixture.Scenario, in root: URL, applicationMessages: Int? = nil,
        inspect: @MainActor (HydraGoalCheckpoint) async throws -> Void
    ) async throws -> HydraGoalCheckpoint {
        let child = try Child(.hold(scenario), in: root, applicationMessages: applicationMessages)
        defer { child.closeInput() }
        let reply = try await child.receive()
        guard case .committed(let identity) = reply else { throw unexpected(reply) }

        let saved = try await load(identity, in: root)
        guard !saved.isPaused else { throw FixtureTestError(message: "The fixture checkpoint was already paused.") }
        if scenario != .publication {
            let task = try XCTUnwrap(saved.tasks.first)
            let operation = try XCTUnwrap(task.attempts.last?.currentOperation)
            guard task.state == .active, operation.kind == .dispatch, operation.finishedAt == nil else {
                throw FixtureTestError(message: "The fixture checkpoint was outside its dispatch boundary.")
            }
        }
        try await inspect(saved)
        try child.interrupt()
        try await child.waitForExit(reason: .uncaughtSignal, status: SIGKILL)
        return saved
    }

    private func recover(in root: URL) async throws -> (HydraGoalCheckpoint, Fixture.Startup) {
        let recovery = try await observeRecovery(in: root)
        return (recovery.checkpoint, recovery.startup)
    }

    private func observeRecovery(in root: URL, applicationMessages: Int? = nil) async throws -> (
        checkpoint: HydraGoalCheckpoint, startup: Fixture.Startup, elapsed: Double
    ) {
        let started = ProcessInfo.processInfo.systemUptime
        let child = try Child(.recover, in: root, applicationMessages: applicationMessages)
        defer { child.closeInput() }
        let reply = try await child.receive()
        guard case .recovered(let identity, let startup) = reply else { throw unexpected(reply) }
        let emitted = try XCTUnwrap(child.emittedUptime)
        guard emitted >= started, emitted <= ProcessInfo.processInfo.systemUptime else {
            throw FixtureTestError(message: "Fixture reply fell outside the child lifetime.")
        }
        try await child.waitForExit(reason: .exit, status: EXIT_SUCCESS)
        return (try await load(identity, in: root), startup, emitted - started)
    }

    private func load(_ identity: Fixture.Identity, in root: URL) async throws -> HydraGoalCheckpoint {
        let leadID = try XCTUnwrap(UUID(uuidString: root.lastPathComponent))
        let store = HydraGoalStore(root: root.appending(path: "profile"))
        let loaded = try await store.load(leadThreadID: leadID)
        let checkpoint = try XCTUnwrap(loaded)
        let operation = checkpoint.publications.last?.operation ?? checkpoint.tasks.first?.attempts.last?.currentOperation
        guard identity.leadThreadID == leadID, checkpoint.id == identity.goalID,
              checkpoint.revision == identity.revision, operation?.id == identity.operationID else {
            throw FixtureTestError(message: "Fixture reply did not match the committed checkpoint.")
        }
        return checkpoint
    }

    private func assertInterruptedTask(
        _ checkpoint: HydraGoalCheckpoint, previous: HydraGoalCheckpoint, kind: HydraGoalCheckpoint.Operation.Kind
    ) throws {
        let task = try XCTUnwrap(checkpoint.tasks.first)
        let attempt = try XCTUnwrap(task.attempts.last)
        let before = try XCTUnwrap(previous.tasks.first?.attempts.last)
        XCTAssertEqual(checkpoint.id, previous.id)
        XCTAssertEqual(checkpoint.revision, previous.revision + 1)
        XCTAssertEqual(task.state, .recoveryRequired(kind))
        XCTAssertEqual(task.attempts.count, 1)
        XCTAssertEqual(attempt.id, before.id)
        XCTAssertEqual(attempt.binding, before.binding)
        XCTAssertEqual(attempt.operations, before.operations)
        XCTAssertEqual(attempt.interruption, .crash)
        XCTAssertNil(attempt.result)
        XCTAssertTrue(checkpoint.isPaused)
        XCTAssertTrue(checkpoint.requiresRecovery)
        XCTAssertTrue(checkpoint.eligibleTaskIDs.isEmpty)
    }

    private func contents(in directory: URL) throws -> String {
        try String(contentsOf: directory.appending(path: "tracked.txt"), encoding: .utf8)
    }

    private func unexpected(_ reply: Fixture.Event) -> FixtureTestError {
        if case .failed(let explanation) = reply { return .init(message: explanation) }
        return .init(message: "Unexpected fixture reply.")
    }

    private struct FixtureTestError: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    private final class Child {
        private let process = Process()
        private let input = Pipe()
        private let output = Pipe()
        private let finished = XCTestExpectation(description: "Owned Hydra fixture child exited")
        private let request: Fixture.Request
        private(set) var emittedUptime: TimeInterval?

        init(_ mode: Fixture.Mode, in root: URL, applicationMessages: Int? = nil) throws {
            request = Fixture.Request(invocationID: UUID(), mode: mode, applicationMessages: applicationMessages)
            let encoded = try JSONEncoder().encode(request).base64EncodedString()
            process.executableURL = try XCTUnwrap(Bundle.main.executableURL)
            process.currentDirectoryURL = root
            process.environment = [
                "HOME": root.path,
                "CFFIXED_USER_HOME": root.path,
                "TMPDIR": root.path,
                "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
                "ENSEMBYTE_UNIT_TEST_HOST": "1",
                Fixture.requestVariable: encoded
            ]
            process.standardInput = input
            process.standardOutput = output
            process.standardError = FileHandle.nullDevice
            process.terminationHandler = { [finished] _ in finished.fulfill() }
            try process.run()
        }

        func receive() async throws -> Fixture.Event {
            let response = try await Self.readResponse(output.fileHandleForReading)
            guard response.pid == process.processIdentifier, response.invocationID == request.invocationID else {
                throw FixtureTestError(message: "Fixture reply did not belong to the launched child.")
            }
            emittedUptime = response.emittedUptime
            return response.event
        }

        func interrupt() throws {
            try input.fileHandleForWriting.write(contentsOf: Data([Fixture.interruptByte]))
        }

        func closeInput() {
            try? input.fileHandleForWriting.close()
        }

        func waitForExit(reason: Process.TerminationReason, status: Int32) async throws {
            guard await XCTWaiter.fulfillment(of: [finished], timeout: 10) == .completed else {
                throw FixtureTestError(message: "The owned fixture child did not exit.")
            }
            guard process.terminationReason == reason, process.terminationStatus == status else {
                throw FixtureTestError(message: "Fixture child exited with unexpected status \(process.terminationStatus).")
            }
        }

        @concurrent
        private static func readResponse(_ pipe: FileHandle) async throws -> Fixture.Response {
            let deadline = ProcessInfo.processInfo.systemUptime + 30
            var data = Data()
            var descriptor = pollfd(fd: pipe.fileDescriptor, events: Int16(POLLIN), revents: 0)
            var chunk = [UInt8](repeating: 0, count: 512)
            while data.count < Fixture.replyLimit {
                let remaining = deadline - ProcessInfo.processInfo.systemUptime
                guard remaining > 0 else { break }
                let ready = Darwin.poll(&descriptor, 1, Int32((remaining * 1_000).rounded(.up)))
                if ready == 0 { break }
                if ready < 0 && errno == EINTR { continue }
                guard ready > 0 else { throw FixtureTestError(message: "Could not read fixture reply.") }
                let bytes = chunk.withUnsafeMutableBytes { Darwin.read(descriptor.fd, $0.baseAddress, $0.count) }
                if bytes < 0 && errno == EINTR { continue }
                guard bytes > 0 else { throw FixtureTestError(message: "Fixture child closed its reply pipe.") }
                data.append(contentsOf: chunk.prefix(bytes))
                if let end = data.firstIndex(of: 0x0A), end < Fixture.replyLimit {
                    return try JSONDecoder().decode(Fixture.Response.self, from: data.prefix(upTo: end))
                }
            }
            throw FixtureTestError(message: "Fixture child did not send a bounded reply before its deadline.")
        }
    }
}
#endif
