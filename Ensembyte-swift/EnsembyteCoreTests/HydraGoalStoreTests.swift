/**
 * [INPUT]: Uses HydraGoalStore, Core checkpoint transitions, and temporary directories.
 * [OUTPUT]: Checks durable claims, stale revisions, and fail-closed recovery.
 * [POS]: Exercises the journal across independent store instances without provider or Git side effects.
 * [PROTOCOL]: Update this header on change, then check AGENTS.md
 */
import Foundation
import XCTest
@testable import Ensembyte

final class HydraGoalStoreTests: XCTestCase {
    func testLeadInventoryFailsClosedForUnknownJournalNames() async throws {
        let fixture = try TemporaryTestWorkspace()
        defer { fixture.cleanUp() }
        let store = HydraGoalStore(root: fixture.directory)
        let missing = try await store.leadThreadIDs()
        XCTAssertTrue(missing.isEmpty)
        let goal = try Self.goal()
        let created = try await store.compareAndWrite(goal, replacing: nil)
        XCTAssertTrue(created)
        let discovered = try await store.leadThreadIDs()
        XCTAssertEqual(discovered, [goal.leadThreadID])
        let directory = store.journalURL(leadThreadID: goal.leadThreadID).deletingLastPathComponent()
        try Data().write(to: directory.appendingPathComponent("unrecognized.json"))
        do {
            _ = try await store.leadThreadIDs()
            XCTFail("An unidentified journal must prevent unattended reconciliation.")
        } catch {
            XCTAssertEqual(error as? HydraGoalStore.Failure, .damagedJournal)
        }
    }

    func testMissingJournalCanBeCreatedAndReadByAnotherStore() async throws {
        let fixture = try TemporaryTestWorkspace()
        defer { fixture.cleanUp() }
        let pending = try Self.goal()
        let first = HydraGoalStore(root: fixture.directory)
        let second = HydraGoalStore(root: fixture.directory)

        let missing = try await first.load(leadThreadID: pending.leadThreadID)
        XCTAssertNil(missing)
        let created = try await first.compareAndWrite(pending, replacing: nil)
        let persisted = try await second.load(leadThreadID: pending.leadThreadID)
        XCTAssertTrue(created)
        XCTAssertEqual(persisted, pending)
    }

    func testConcurrentDispatchClaimsHaveOneWinnerAfterRestart() async throws {
        let fixture = try TemporaryTestWorkspace()
        defer { fixture.cleanUp() }
        let root = fixture.directory
        let store = HydraGoalStore(root: root)
        let pending = try Self.goal()
        let seeded = try await store.compareAndWrite(pending, replacing: nil)
        XCTAssertTrue(seeded)
        let claims = (0..<2_048).map { _ in
            var candidate = pending
            let changed = candidate.beginTask("prepare", attemptID: UUID(), operationID: UUID(), at: Self.time)
            XCTAssertTrue(changed)
            return candidate
        }
        let writers = (0..<4).map { _ in HydraGoalStore(root: root, diskWriter: DiskWriter()) }
        let winners = try await withThrowingTaskGroup(of: HydraGoalCheckpoint?.self) { group in
            for (index, claim) in claims.enumerated() {
                let writer = writers[index % writers.count]
                group.addTask {
                    return try await writer.compareAndWrite(claim, replacing: pending) ? claim : nil
                }
            }
            var committed: [HydraGoalCheckpoint] = []
            for try await result in group {
                if let result { committed.append(result) }
            }
            return committed
        }
        let restarted = HydraGoalStore(root: root)
        let recovered = try await restarted.load(leadThreadID: pending.leadThreadID)
        XCTAssertEqual(winners.count, 1)
        XCTAssertEqual(recovered, winners.first)
    }

    func testStaleClaimCannotReplaceCommittedClaim() async throws {
        let fixture = try TemporaryTestWorkspace()
        defer { fixture.cleanUp() }
        let store = HydraGoalStore(root: fixture.directory)
        let pending = try Self.goal()
        let seeded = try await store.compareAndWrite(pending, replacing: nil)
        XCTAssertTrue(seeded)
        var committed = pending
        var stale = pending
        XCTAssertTrue(committed.beginTask("prepare", attemptID: UUID(), operationID: UUID(), at: Self.time))
        XCTAssertTrue(stale.beginTask("prepare", attemptID: UUID(), operationID: UUID(), at: Self.time))
        let accepted = try await store.compareAndWrite(committed, replacing: pending)
        let rejected = try await store.compareAndWrite(stale, replacing: pending)
        let recovered = try await store.load(leadThreadID: pending.leadThreadID)
        XCTAssertTrue(accepted)
        XCTAssertFalse(rejected)
        XCTAssertEqual(recovered, committed)
    }

    func testFailedPublicationLeavesPriorCheckpointAndAllowsLaterClaim() async throws {
        let fixture = try TemporaryTestWorkspace()
        defer { fixture.cleanUp() }
        let root = fixture.directory
        let writer = HydraGoalStore(root: root)
        let pending = try Self.goal()
        let seeded = try await writer.compareAndWrite(pending, replacing: nil)
        XCTAssertTrue(seeded)
        var claim = pending
        XCTAssertTrue(claim.beginTask("prepare", attemptID: UUID(), operationID: UUID(), at: Self.time))
        let failing = HydraGoalStore(root: root, atomicWrite: { _, _ in throw CocoaError(.fileWriteOutOfSpace) })

        do {
            _ = try await failing.compareAndWrite(claim, replacing: pending)
            XCTFail("The claim must not succeed when publication fails.")
        } catch {
            XCTAssertEqual((error as? CocoaError)?.code, .fileWriteOutOfSpace)
        }
        let preserved = try await writer.load(leadThreadID: pending.leadThreadID)
        XCTAssertEqual(preserved, pending)
        let recovered = try await writer.compareAndWrite(claim, replacing: pending)
        XCTAssertTrue(recovered)
    }

    func testActiveCheckpointCannotBeReplacedByAnotherGoal() async throws {
        let fixture = try TemporaryTestWorkspace()
        defer { fixture.cleanUp() }
        let store = HydraGoalStore(root: fixture.directory)
        let pending = try Self.goal()
        let proposed = try Self.goal(leadThreadID: pending.leadThreadID)
        let seeded = try await store.compareAndWrite(pending, replacing: nil)
        let accepted = try await store.compareAndWrite(proposed, replacing: pending)
        let recovered = try await store.load(leadThreadID: pending.leadThreadID)
        XCTAssertTrue(seeded)
        XCTAssertFalse(accepted)
        XCTAssertEqual(recovered, pending)
    }

    func testTerminalCheckpointRemainsUntilExplicitReplacement() async throws {
        let fixture = try TemporaryTestWorkspace()
        defer { fixture.cleanUp() }
        let store = HydraGoalStore(root: fixture.directory)
        let pending = try Self.goal()
        let proposed = try Self.goal(leadThreadID: pending.leadThreadID)
        let seeded = try await store.compareAndWrite(pending, replacing: nil)
        XCTAssertTrue(seeded)
        var terminal = pending
        XCTAssertTrue(terminal.cancel(at: Self.time))
        XCTAssertTrue(terminal.isTerminal)
        let cancelled = try await store.compareAndWrite(terminal, replacing: pending)
        XCTAssertTrue(cancelled)

        let unexpectedCreation = try await store.compareAndWrite(proposed, replacing: nil)
        let retained = try await store.load(leadThreadID: pending.leadThreadID)
        let explicitReplacement = try await store.compareAndWrite(proposed, replacing: terminal)
        let recovered = try await store.load(leadThreadID: pending.leadThreadID)
        XCTAssertFalse(unexpectedCreation)
        XCTAssertEqual(retained, terminal)
        XCTAssertTrue(explicitReplacement)
        XCTAssertEqual(recovered, proposed)
    }

    func testUnchangedRevisionCannotBePublishedAsTransition() async throws {
        let fixture = try TemporaryTestWorkspace()
        defer { fixture.cleanUp() }
        let store = HydraGoalStore(root: fixture.directory)
        let pending = try Self.goal()
        let seeded = try await store.compareAndWrite(pending, replacing: nil)
        XCTAssertTrue(seeded)
        do {
            _ = try await store.compareAndWrite(pending, replacing: pending)
            XCTFail("A transition must advance the revision.")
        } catch {
            XCTAssertEqual(error as? HydraGoalStore.Failure, .invalidTransition)
        }
        let recovered = try await store.load(leadThreadID: pending.leadThreadID)
        XCTAssertEqual(recovered, pending)
    }

    func testCorruptAndUnsupportedJournalsRemainUnchanged() async throws {
        let fixture = try TemporaryTestWorkspace()
        defer { fixture.cleanUp() }
        let store = HydraGoalStore(root: fixture.directory)
        let pending = try Self.goal()
        let journal = store.journalURL(leadThreadID: pending.leadThreadID)
        try FileManager.default.createDirectory(at: journal.deletingLastPathComponent(), withIntermediateDirectories: true)
        let fixtures: [(Data, HydraGoalStore.Failure)] = [
            (Data("{invalid".utf8), .damagedJournal),
            (Data(#"{"version":1}"#.utf8), .damagedJournal),
            (Data(#"{"version":99}"#.utf8), .unsupportedVersion(99)),
        ]
        for (bytes, expected) in fixtures {
            try bytes.write(to: journal, options: .atomic)
            do {
                _ = try await store.load(leadThreadID: pending.leadThreadID)
                XCTFail("A damaged journal must require recovery.")
            } catch {
                XCTAssertEqual(error as? HydraGoalStore.Failure, expected)
            }
            do {
                _ = try await store.compareAndWrite(pending, replacing: nil)
                XCTFail("A damaged journal must block creation.")
            } catch {
                XCTAssertEqual(error as? HydraGoalStore.Failure, expected)
            }
            XCTAssertEqual(try Data(contentsOf: journal), bytes)
        }
    }

    func testMismatchedLeadIdentityCannotBeLoaded() async throws {
        let fixture = try TemporaryTestWorkspace()
        defer { fixture.cleanUp() }
        let store = HydraGoalStore(root: fixture.directory)
        let source = try Self.goal()
        let target = try Self.goal()
        let seeded = try await store.compareAndWrite(source, replacing: nil)
        XCTAssertTrue(seeded)
        let sourceFile = store.journalURL(leadThreadID: source.leadThreadID)
        let targetFile = store.journalURL(leadThreadID: target.leadThreadID)
        try FileManager.default.copyItem(at: sourceFile, to: targetFile)

        do {
            _ = try await store.load(leadThreadID: target.leadThreadID)
            XCTFail("The checkpoint belongs to a different lead thread.")
        } catch {
            XCTAssertEqual(error as? HydraGoalStore.Failure, .damagedJournal)
        }
        XCTAssertEqual(try Data(contentsOf: sourceFile), try Data(contentsOf: targetFile))
    }

    private static let time = Date(timeIntervalSinceReferenceDate: 5.125)

    private static func goal(leadThreadID: UUID = UUID()) throws -> HydraGoalCheckpoint {
        let delegation = HydraDelegation(task: "Prepare", prompt: "Read the fixture", id: "prepare")
        let task = try HydraGoalCheckpoint.Task(delegation: delegation, provider: .codex)
        return try HydraGoalCheckpoint(id: UUID(), leadThreadID: leadThreadID, sourceTurnID: UUID(),
                                       objective: "Prepare fixture", tasks: [task],
                                       limits: .init(heads: 1, cpuUnits: 1, memoryUnits: 1), createdAt: time)
    }
}
