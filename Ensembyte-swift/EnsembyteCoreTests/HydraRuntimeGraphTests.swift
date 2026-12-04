/**
 * [INPUT]: Uses the Hydra runtime graph, scheduler, and head landing records.
 * [OUTPUT]: Provides fixtures for dispatch ownership and prior work visibility.
 * [POS]: Tests the boundary between graph reservations and asynchronous head completion.
 * [PROTOCOL]: Update this header on change, then check AGENTS.md
 */

import Foundation
import XCTest
@testable import Ensembyte

final class HydraRuntimeGraphTests: XCTestCase {
    private let now = Date(timeIntervalSinceReferenceDate: 63)

    func testSuccessRequiresTheOwnedHeadToStartAndLand() throws {
        var graph = try makeGraph()
        let first = try XCTUnwrap(graph.scheduler.reserveReady(at: now).first)
        let head = UUID()
        graph.attach(head, to: first.attemptID)
        XCTAssertFalse(graph.start(UUID()))
        XCTAssertTrue(graph.scheduler.reserveReady(at: now).isEmpty)
        XCTAssertTrue(graph.start(head))
        XCTAssertTrue(graph.finish(head, status: .completed, landing: HydraLanding(), measurements: .init(elapsed: 2), retryAt: nil))
        XCTAssertEqual(graph.scheduler.reserveReady(at: now).map(\.task.id), ["dependent"])
        XCTAssertEqual(graph.scheduler.state(of: "prepare"), .succeeded(measurements: .init(elapsed: 2)))
        XCTAssertFalse(graph.finish(head, status: .failed, landing: nil, measurements: nil, retryAt: nil))
    }

    func testFailedLandingBlocksDescendants() throws {
        var graph = try makeGraph()
        let first = try XCTUnwrap(graph.scheduler.reserveReady(at: now).first)
        let head = UUID()
        graph.attach(head, to: first.attemptID)
        XCTAssertTrue(graph.start(head))
        var landing = HydraLanding()
        landing.conflicts = ["file.swift"]
        XCTAssertTrue(graph.finish(head, status: .completed, landing: landing, measurements: nil, retryAt: nil))
        XCTAssertEqual(graph.scheduler.state(of: "dependent"), .blocked(prerequisite: "prepare"))
        XCTAssertTrue(graph.scheduler.reserveReady(at: now).isEmpty)
    }

    func testRetryStaysBoundToNewHeadAndNeedsNoPriorProviderWork() throws {
        var graph = try makeGraph(retries: 2)
        let first = try XCTUnwrap(graph.scheduler.reserveReady(at: now).first)
        let priorHead = UUID()
        graph.attach(priorHead, to: first.attemptID)
        let nextDate = now.addingTimeInterval(5)
        XCTAssertTrue(graph.finish(priorHead, status: .failed, landing: nil, measurements: nil, retryAt: nextDate))
        XCTAssertTrue(graph.scheduler.reserveReady(at: now).isEmpty)
        let retry = try XCTUnwrap(graph.scheduler.reserveReady(at: nextDate).first)
        let nextHead = UUID()
        graph.attach(nextHead, to: retry.attemptID)
        XCTAssertFalse(graph.start(priorHead))
        XCTAssertTrue(graph.start(nextHead))
        XCTAssertTrue(graph.finish(nextHead, status: .failed, landing: nil, measurements: nil, retryAt: nil))
        XCTAssertEqual(graph.scheduler.state(of: "dependent"), .blocked(prerequisite: "prepare"))
        XCTAssertFalse(graph.scheduler.hasPendingTasks)
    }

    func testStoppedHeadBlocksDependentsAndRejectsLateCompletion() throws {
        var graph = try makeGraph(retries: 2)
        let first = try XCTUnwrap(graph.scheduler.reserveReady(at: now).first)
        let head = UUID()
        graph.attach(head, to: first.attemptID)
        XCTAssertTrue(graph.finish(head, status: .stopped, landing: nil, measurements: nil, retryAt: nil))
        XCTAssertFalse(graph.start(head))
        XCTAssertFalse(graph.finish(head, status: .completed, landing: HydraLanding(), measurements: nil, retryAt: nil))
        XCTAssertEqual(graph.scheduler.state(of: "prepare"), .cancelled)
        XCTAssertEqual(graph.scheduler.state(of: "dependent"), .blocked(prerequisite: "prepare"))
    }

    func testSuccessfulTimeoutReportCannotCompletePrerequisite() throws {
        var lifecycle = HydraGraphHeadLifecycle()
        var graph = try makeGraph()
        let first = try XCTUnwrap(graph.scheduler.reserveReady(at: now).first)
        let head = UUID()
        graph.attach(head, to: first.attemptID)
        XCTAssertTrue(graph.start(head))

        lifecycle.recordBudgetInterruption()
        let outcome = lifecycle.workOutcome(reportStatus: .completed)

        XCTAssertEqual(outcome, .interrupted)
        let status: HydraHeadInfo.Status = outcome == .interrupted ? .stopped : .completed
        XCTAssertTrue(graph.finish(head, status: status, landing: HydraLanding(), measurements: nil, retryAt: nil))
        XCTAssertEqual(graph.scheduler.state(of: "dependent"), .blocked(prerequisite: "prepare"))
        XCTAssertTrue(graph.scheduler.reserveReady(at: now).isEmpty)
    }

    func testLandingKeepsStopUnavailableUntilTerminalSettlement() {
        var lifecycle = HydraGraphHeadLifecycle()
        XCTAssertTrue(lifecycle.canStop)
        XCTAssertTrue(lifecycle.beginLanding())
        XCTAssertFalse(lifecycle.canStop)
        XCTAssertFalse(lifecycle.beginLanding())
        lifecycle.settle()
        XCTAssertTrue(lifecycle.canStop)
    }

    func testFailedPreparationOnlyRemovesEmptyOwnedDirectory() throws {
        let workspace = try TemporaryTestWorkspace()
        defer { workspace.cleanUp() }
        let copy = workspace.directory.appending(path: "owned")
        try FileManager.default.createDirectory(at: copy, withIntermediateDirectories: false)
        let file = copy.appending(path: "recover.txt")
        try Data("preserve".utf8).write(to: file)

        HydraGraphHeadLifecycle.discardEmptyWorktreeReservation(at: copy)
        XCTAssertEqual(try Data(contentsOf: file), Data("preserve".utf8))

        try FileManager.default.removeItem(at: file)
        HydraGraphHeadLifecycle.discardEmptyWorktreeReservation(at: copy)
        XCTAssertFalse(FileManager.default.fileExists(atPath: copy.path))
    }

    func testOneFourAndEightHeadSlotsKeepMockProviderWritesInTheirOwnedCopies() async throws {
        let workspace = try TemporaryTestWorkspace()
        defer { workspace.cleanUp() }
        let checkout = workspace.directory.appending(path: "repo")
        try FileManager.default.createDirectory(at: checkout, withIntermediateDirectories: false)
        let git = Git(checkout.path)
        try await run(git, ["init", "--initial-branch=main"])
        try await run(git, ["config", "user.name", "Graph Fixture"])
        try await run(git, ["config", "user.email", "graph@example.invalid"])
        try Data("original".utf8).write(to: checkout.appending(path: "tracked.txt"))
        try await run(git, ["add", "--", "tracked.txt"])
        try await run(git, ["commit", "-m", "fixture"])
        let commit = try await git.commitHash()
        let cli = try workspace.writeCLI("""
        #!/bin/sh
        printf '%s' "$1" > tracked.txt
        """)

        for slots in [1, 4, 8] {
            let jobs: [HydraTaskScheduler.TaskSpec] = (0..<slots).map {
                .init(id: "job-\($0)", provider: .codex, cpuUnits: 1, memoryUnits: 1)
            }
            let dependent = HydraTaskScheduler.TaskSpec(
                id: "after", dependencies: jobs.map(\.id), provider: .codex, cpuUnits: 1, memoryUnits: 1
            )
            var graph = try HydraRuntimeGraph(
                tasks: jobs + [dependent], limits: .init(heads: slots, cpuUnits: slots, memoryUnits: slots)
            )
            let ready = graph.scheduler.reserveReady(at: now)
            XCTAssertEqual(ready.map(\.task.id), jobs.map(\.id))
            var runs: [(head: UUID, copy: URL, task: String)] = []
            for reservation in ready {
                let head = UUID()
                let copy = workspace.directory.appending(path: head.uuidString)
                try await git.addDetachedWorktree(at: copy.path, commit: commit)
                graph.attach(head, to: reservation.attemptID)
                XCTAssertTrue(graph.start(head))
                runs.append((head, copy, reservation.task.id))
            }
            try await withThrowingTaskGroup(of: Void.self) { group in
                for run in runs {
                    group.addTask {
                        let result = try await Shell.run(cli, [run.task], in: run.copy, environment: workspace.environment)
                        guard result.succeeded else { throw ShellError(result.failureMessage) }
                    }
                }
                try await group.waitForAll()
            }
            XCTAssertTrue(graph.scheduler.reserveReady(at: now).isEmpty)
            for run in runs {
                XCTAssertEqual(try String(contentsOf: run.copy.appending(path: "tracked.txt"), encoding: .utf8), run.task)
            }
            XCTAssertEqual(try String(contentsOf: checkout.appending(path: "tracked.txt"), encoding: .utf8), "original")

            let failed = try XCTUnwrap(runs.first)
            XCTAssertTrue(graph.finish(failed.head, status: .stopped, landing: nil, measurements: nil, retryAt: nil))
            do {
                try await git.removeWorktree(at: failed.copy.path)
                XCTFail("The stopped head's worktree still contains its edits.")
            } catch GitError.dirtyWorktree {}
            XCTAssertTrue(FileManager.default.fileExists(atPath: failed.copy.path))
            XCTAssertEqual(graph.scheduler.state(of: "after"), .blocked(prerequisite: failed.task))
        }
    }

    private func run(_ git: Git, _ arguments: [String]) async throws {
        let result = try await git.run(arguments)
        guard result.succeeded else { throw ShellError(result.failureMessage) }
    }

    private func makeGraph(retries: Int = 0) throws -> HydraRuntimeGraph {
        try HydraRuntimeGraph(tasks: [
            .init(id: "prepare", provider: .codex, cpuUnits: 1, memoryUnits: 1, retryLimit: retries),
            .init(id: "dependent", dependencies: ["prepare"], provider: .codex, cpuUnits: 1, memoryUnits: 1)
        ], limits: .init(heads: 2, cpuUnits: 2, memoryUnits: 2))
    }
}
