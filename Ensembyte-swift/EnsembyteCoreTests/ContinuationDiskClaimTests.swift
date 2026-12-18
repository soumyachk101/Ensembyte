/**
 * [INPUT]: Uses DiskWriter, continuation checkpoints, and isolated thread storage.
 * [OUTPUT]: Checks competing transitions, persistent manual-send decisions, single-use drafts and committed revisions.
 * [POS]: Exercises the continuation write boundary with independent writer queues.
 * [PROTOCOL]: Update this header on change, then check AGENTS.md
 */
import Foundation
import XCTest

@testable import Ensembyte

final class ContinuationDiskClaimTests: XCTestCase {
    func testNewChatHandoffCommitsItsFirstTurnOnceAndPreservesDraftOnConflict() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let writer = DiskWriter(threadsDirectory: fixture.directory)
        let intent = try fixture.newChatIntent()
        let prepared = await writer.prepareHandoffDestination(intent)
        XCTAssertTrue(prepared)
        let draft = try fixture.readHead()
        XCTAssertFalse(writer.claimHandoffTurn(ThreadSave(head: draft, dirtyTurns: [:]), consuming: intent))
        let proposed = fixture.firstMessage(intent.draftText, head: draft)
        for i in 0..<5 {
            var changed = draft
            switch i {
            case 0: changed.turns = [TurnRecord(index: 0)]
            case 1: changed.turnIndex = [ThreadTurnReference(id: UUID(), revision: 1)]
            case 2: changed.continuationCheckpoint = fixture.waiting
            case 3: changed.followUps = [FollowUpPrompt(text: "Keep this", attachments: [])]
            default: changed.handoffDraft = nil
            }
            let existing = try JSONEncoder.storage.encode(changed)
            try existing.write(to: fixture.headURL)
            XCTAssertFalse(writer.claimHandoffTurn(proposed, consuming: intent))
            XCTAssertEqual(try Data(contentsOf: fixture.headURL), existing)
        }
        try JSONEncoder.storage.encode(draft).write(to: fixture.headURL)
        let writers = (0..<4).map { _ in DiskWriter(threadsDirectory: fixture.directory) }
        let candidate = proposed
        let wins = await withTaskGroup(of: Bool.self) { group in
            for i in 0..<2_000 {
                group.addTask { writers[i % writers.count].claimHandoffTurn(candidate, consuming: intent) }
            }
            var count = 0
            for await committed in group where committed { count += 1 }
            return count
        }
        XCTAssertEqual(wins, 1)
        XCTAssertFalse(writer.claimHandoffTurn(proposed, consuming: intent))
        let committed = try fixture.readHead()
        XCTAssertNil(committed.handoffDraft)
        XCTAssertEqual(committed.turns.map(\.id), proposed.head.turns.map(\.id))
        XCTAssertEqual(committed.items.map(\.id), proposed.head.items.map(\.id))
    }

    func testEditedHandoffStaysManualAcrossNormalSavesAndCompetingClaims() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let writer = DiskWriter(threadsDirectory: fixture.directory)
        let intent = try fixture.newChatIntent(review: true)
        let prepared = await writer.prepareHandoffDestination(intent)
        XCTAssertTrue(prepared)
        let oldHead = try fixture.readHead()
        let original = fixture.firstMessage(intent.draftText, head: oldHead)
        let manual = fixture.firstMessage("I changed the request", head: oldHead)
        XCTAssertFalse(writer.claimHandoffTurn(original, consuming: intent))
        XCTAssertFalse(writer.claimHandoffTurn(manual, consuming: intent))
        XCTAssertTrue(writer.requireManualHandoffSend(intent))
        XCTAssertTrue(writer.requireManualHandoffSend(intent))

        let other = DiskWriter(threadsDirectory: fixture.directory)
        var stale = ThreadSave(head: oldHead, dirtyTurns: [:])
        stale.head.handoffDraft = nil
        stale.head.usage = ContextUsage(usedTokens: 17, windowTokens: 100)
        XCTAssertTrue(other.writeThreadSynchronously(stale))
        let reopened = try fixture.readHead()
        XCTAssertEqual(reopened.handoffDraft, intent)
        XCTAssertEqual(reopened.handoffRequiresManualSend, true)
        XCTAssertEqual(reopened.usage, stale.head.usage)
        XCTAssertFalse(other.claimHandoffTurn(original, consuming: intent))
        XCTAssertEqual(try fixture.readHead(), reopened)

        let winners = await withTaskGroup(of: Bool.self) { group in
            for i in 0..<24 {
                let disk = i.isMultiple(of: 2) ? writer : other
                group.addTask {
                    disk.claimHandoffTurn(manual, consuming: intent, automatic: false)
                }
            }
            var count = 0
            for await won in group where won { count += 1 }
            return count
        }
        XCTAssertEqual(winners, 1)
        let committed = try fixture.readHead()
        XCTAssertNil(committed.handoffDraft)
        XCTAssertNil(committed.handoffRequiresManualSend)
        XCTAssertEqual(committed.items.map(\.id), manual.head.items.map(\.id))
        guard case .user(let message) = committed.items.first?.content else {
            return XCTFail("The committed turn must contain the edited prompt.")
        }
        XCTAssertEqual(message.text, "I changed the request")
        XCTAssertFalse(writer.requireManualHandoffSend(intent))
    }

    func testManualHoldOnlyMatchesTheStoredDraftAndDiscardPreventsResurrection() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let writer = DiskWriter(threadsDirectory: fixture.directory)
        let intent = try fixture.newChatIntent()
        let wrong = try fixture.newChatIntent()
        XCTAssertFalse(writer.requireManualHandoffSend(intent))
        let prepared = await writer.prepareHandoffDestination(intent)
        XCTAssertTrue(prepared)
        let before = try fixture.readHead()
        XCTAssertFalse(writer.requireManualHandoffSend(wrong))
        XCTAssertEqual(try fixture.readHead(), before)
        var stale = ThreadSave(head: before, dirtyTurns: [:])
        stale.head.handoffDraft = wrong
        stale.head.handoffRequiresManualSend = true
        XCTAssertTrue(writer.writeThreadSynchronously(stale))
        XCTAssertNil(try fixture.readHead().handoffRequiresManualSend)
        XCTAssertTrue(writer.requireManualHandoffSend(intent))
        let held = try fixture.readHead()
        let edited = fixture.firstMessage("Changed", head: held)
        XCTAssertFalse(writer.claimHandoffTurn(edited, consuming: wrong, automatic: false))
        let wrongDiscard = await writer.clearHandoffDraft(wrong)
        XCTAssertFalse(wrongDiscard)
        XCTAssertEqual(try fixture.readHead(), held)
        let discarded = await writer.clearHandoffDraft(intent)
        XCTAssertTrue(discarded)
        XCTAssertTrue(writer.writeThreadSynchronously(ThreadSave(head: held, dirtyTurns: [:])))
        XCTAssertNil(try fixture.readHead().handoffDraft)
        XCTAssertNil(try fixture.readHead().handoffRequiresManualSend)
        XCTAssertFalse(writer.claimHandoffTurn(edited, consuming: intent, automatic: false))
    }

    func testInvalidManualSendValueCannotBeBypassedByAnOlderWriter() async throws {
        for badValue in [NSNull(), "false", 0] as [Any] {
            let fixture = try Fixture()
            defer { fixture.remove() }
            let writer = DiskWriter(threadsDirectory: fixture.directory)
            let intent = try fixture.newChatIntent()
            let prepared = await writer.prepareHandoffDestination(intent)
            XCTAssertTrue(prepared)
            let stale = try fixture.readHead()
            let data = try Data(contentsOf: fixture.headURL)
            var json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            json["handoffRequiresManualSend"] = badValue
            try JSONSerialization.data(withJSONObject: json).write(to: fixture.headURL)
            XCTAssertTrue(try fixture.readHead().handoffRequiresManualSend == true)
            XCTAssertFalse(writer.claimHandoffTurn(fixture.firstMessage(intent.draftText, head: stale), consuming: intent))
            XCTAssertTrue(writer.claimHandoffTurn(fixture.firstMessage("Reviewed", head: stale), consuming: intent, automatic: false))
            XCTAssertNil(try fixture.readHead().handoffDraft)
        }
    }

    func testManualHoldRecoveredBySnapshotRetryAtSameOrNewRevision() async throws {
        for sameRevision in [false, true] {
            let fixture = try Fixture()
            defer { fixture.remove() }
            let writer = DiskWriter(threadsDirectory: fixture.directory)
            let intent = try fixture.newChatIntent()
            let prepared = await writer.prepareHandoffDestination(intent)
            XCTAssertTrue(prepared)
            let writerID = UUID()
            var snapshot = ThreadSave(head: try fixture.readHead(), dirtyTurns: [:])
            snapshot.head.saveRevision = ThreadSaveRevision(writerID: writerID, sequence: 1)
            XCTAssertTrue(writer.writeThreadSynchronously(snapshot))
            let prior = snapshot
            snapshot.head.saveRevision = ThreadSaveRevision(writerID: writerID, sequence: sameRevision ? 1 : 2)
            snapshot.head.handoffRequiresManualSend = true
            let retry = await writer.writeThreadDurably(snapshot)
            XCTAssertTrue(retry)
            XCTAssertEqual(try fixture.readHead().handoffRequiresManualSend, true)
            XCTAssertEqual(writer.writeThreadSynchronously(prior), sameRevision)
            XCTAssertEqual(try fixture.readHead().handoffRequiresManualSend, true)
            var stale = fixture.firstMessage(intent.draftText, head: prior.head)
            stale.head.saveRevision = ThreadSaveRevision(writerID: writerID, sequence: 3)
            XCTAssertFalse(writer.claimHandoffTurn(stale, consuming: intent))
        }
    }

    func testOnlyOneWriterClaimsTheSameWait() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let firstWriter = DiskWriter(threadsDirectory: fixture.directory)
        let secondWriter = DiskWriter(threadsDirectory: fixture.directory)
        let seeded = await firstWriter.compareAndWriteContinuation(fixture.snapshot(fixture.waiting), replacing: nil)
        XCTAssertTrue(seeded)

        let firstClaim = try fixture.claim()
        let secondClaim = try fixture.claim()
        async let first = firstWriter.compareAndWriteContinuation(fixture.snapshot(firstClaim), replacing: fixture.waiting)
        async let second = secondWriter.compareAndWriteContinuation(fixture.snapshot(secondClaim), replacing: fixture.waiting)
        let (firstWon, secondWon) = await (first, second)

        XCTAssertNotEqual(firstWon, secondWon)
        XCTAssertEqual(try fixture.readHead().continuationCheckpoint, firstWon ? firstClaim : secondClaim)
    }

    func testTwoThousandConcurrentClaimAttemptsProduceOneClaimPerThread() async throws {
        let fixtures = try (0..<8).map { _ in try Fixture() }
        defer { for fixture in fixtures { fixture.remove() } }
        let writers = fixtures.map { fixture in
            (0..<4).map { _ in DiskWriter(threadsDirectory: fixture.directory) }
        }
        for (index, fixture) in fixtures.enumerated() {
            let seeded = await writers[index][0].compareAndWriteContinuation(
                fixture.snapshot(fixture.waiting), replacing: nil
            )
            XCTAssertTrue(seeded)
        }
        var winners: [Int: Int] = [:]
        try await withThrowingTaskGroup(of: (Int, Bool).self) { group in
            for attempt in 0..<2_000 {
                let index = attempt % fixtures.count
                let fixture = fixtures[index]
                let writer = writers[index][(attempt / fixtures.count) % writers[index].count]
                group.addTask {
                    let result = await writer.compareAndWriteContinuation(
                        fixture.snapshot(try fixture.claim()), replacing: fixture.waiting
                    )
                    return (index, result)
                }
            }
            for try await (index, won) in group where won { winners[index, default: 0] += 1 }
        }
        XCTAssertEqual(winners.values.reduce(0, +), fixtures.count)
        for (index, fixture) in fixtures.enumerated() {
            XCTAssertEqual(winners[index], 1)
            guard case .claimed = try fixture.readHead().continuationCheckpoint?.state else {
                return XCTFail("The committed checkpoint did not retain its claim.")
            }
        }
    }

    func testCheckpointWriterWaitsForTheLockHeldByAnotherProcess() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let writer = DiskWriter(threadsDirectory: fixture.directory)
        let seeded = await writer.compareAndWriteContinuation(fixture.snapshot(fixture.waiting), replacing: nil)
        XCTAssertTrue(seeded)
        let locked = fixture.directory.appendingPathComponent("locked")
        let release = fixture.directory.appendingPathComponent("release")
        let lock = fixture.directory.appendingPathComponent(".\(fixture.id.uuidString).lock")
        let code = """
            import fcntl, pathlib, sys, time
            lock, ready, release = map(pathlib.Path, sys.argv[1:])
            with lock.open("rb") as handle:
                fcntl.flock(handle, fcntl.LOCK_EX)
                ready.touch()
                deadline = time.monotonic() + 8
                while not release.exists():
                    if time.monotonic() >= deadline:
                        raise SystemExit(1)
                    time.sleep(0.01)
            """
        let process = Task {
            try await Shell.run(URL(fileURLWithPath: "/usr/bin/python3"),
                ["-I", "-c", code, lock.path, locked.path, release.path],
                in: fixture.directory, environment: ["HOME": fixture.directory.path, "PATH": "/usr/bin:/bin"],
                timeout: 10)
        }
        defer { process.cancel() }
        let deadline = ContinuousClock.now.advanced(by: .seconds(4))
        while !FileManager.default.fileExists(atPath: locked.path), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        guard FileManager.default.fileExists(atPath: locked.path) else { return XCTFail("The lock fixture did not start.") }
        let claim = try fixture.claim()
        let writing = Task {
            await writer.compareAndUpdateContinuation(claim, threadID: fixture.id, replacing: fixture.waiting)
        }
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(try fixture.readHead().continuationCheckpoint, fixture.waiting)
        try Data().write(to: release)
        let committed = await writing.value
        XCTAssertTrue(committed)
        let result = try await process.value
        XCTAssertTrue(result.succeeded)
        XCTAssertEqual(try fixture.readHead().continuationCheckpoint, claim)
    }

    func testClaimFromStaleWaitFailsAfterCancellation() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let writer = DiskWriter(threadsDirectory: fixture.directory)
        let seeded = await writer.compareAndWriteContinuation(fixture.snapshot(fixture.waiting), replacing: nil)
        XCTAssertTrue(seeded)
        var cancelled = fixture.waiting
        XCTAssertTrue(cancelled.cancel(expectedOwner: cancelled.owner))
        let cancelledOnDisk = await writer.compareAndWriteContinuation(fixture.snapshot(cancelled), replacing: fixture.waiting)
        XCTAssertTrue(cancelledOnDisk)

        let staleWriter = DiskWriter(threadsDirectory: fixture.directory)
        let claim = try fixture.claim()
        let claimed = await staleWriter.compareAndWriteContinuation(fixture.snapshot(claim), replacing: fixture.waiting)

        XCTAssertFalse(claimed)
        XCTAssertEqual(try fixture.readHead().continuationCheckpoint, cancelled)
    }

    func testTranscriptSavesPreserveTheCommittedClaim() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let writer = DiskWriter(threadsDirectory: fixture.directory)
        let seeded = await writer.compareAndWriteContinuation(fixture.snapshot(fixture.waiting), replacing: nil)
        XCTAssertTrue(seeded)
        let claim = try fixture.claim()
        let claimed = await writer.compareAndWriteContinuation(fixture.snapshot(claim), replacing: fixture.waiting)
        XCTAssertTrue(claimed)

        let staleWriter = DiskWriter(threadsDirectory: fixture.directory)
        var stale = fixture.snapshot(fixture.waiting)
        stale.head.usage = ContextUsage(usedTokens: 10, windowTokens: 100)
        let staleSnapshot = stale
        let saved = await withCheckedContinuation { continuation in
            staleWriter.writeThread(staleSnapshot) { continuation.resume(returning: $0) }
        }
        XCTAssertTrue(saved)
        XCTAssertEqual(try fixture.readHead().continuationCheckpoint, claim)
        XCTAssertEqual(try fixture.readHead().usage, stale.head.usage)

        var withoutCheckpoint = fixture.snapshot(nil)
        withoutCheckpoint.head.usage = ContextUsage(usedTokens: 20, windowTokens: 100)
        XCTAssertTrue(staleWriter.writeThreadSynchronously(withoutCheckpoint))
        XCTAssertEqual(try fixture.readHead().continuationCheckpoint, claim)
        XCTAssertEqual(try fixture.readHead().usage, withoutCheckpoint.head.usage)
    }

    func testFailedTransitionLeavesThePreviousTurnRevisionReadable() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let writer = DiskWriter(threadsDirectory: fixture.directory)
        let originalTurn = TurnRecord(id: fixture.waiting.sourceTurnID, index: 0, startedAt: fixture.now, status: .completed)
        let originalReference = ThreadTurnReference(id: originalTurn.id, revision: 1)
        var original = fixture.snapshot(fixture.waiting)
        original.head.turnIndex = [originalReference]
        original.dirtyTurns[originalTurn.id] = StoredTurn(turn: originalTurn, items: [], itemPositions: [:])
        let seeded = await writer.compareAndWriteContinuation(original, replacing: nil)
        XCTAssertTrue(seeded)
        let previousHead = try fixture.readHead()

        var next = fixture.snapshot(try fixture.claim())
        next.head.turnIndex = [
            ThreadTurnReference(id: originalTurn.id, revision: 2),
            ThreadTurnReference(id: UUID(), revision: 1),
        ]
        var editedTurn = originalTurn
        editedTurn.providerTurnID = "fixture-edited-turn"
        next.dirtyTurns[originalTurn.id] = StoredTurn(turn: editedTurn, items: [], itemPositions: [:])
        let written = await writer.compareAndWriteContinuation(next, replacing: fixture.waiting)
        XCTAssertFalse(written)

        next.head.turnIndex = [originalReference]
        let conflictingRevision = await writer.compareAndWriteContinuation(next, replacing: fixture.waiting)
        XCTAssertFalse(conflictingRevision)
        XCTAssertEqual(try fixture.readHead(), previousHead)
        let turns = Storage.readTurns(fixture.id, from: fixture.turnsDirectory, references: [originalReference])
        XCTAssertEqual(turns.document.turns, [originalTurn])
    }

    func testLegacyThreadWithoutCheckpointAcceptsTheFirstWait() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let legacy = Data("""
            {"threadID":"\(fixture.id.uuidString)","usage":{"usedTokens":10,"windowTokens":100}}
            """.utf8)
        try legacy.write(to: fixture.headURL)
        let original = try fixture.readHead()
        var snapshot = ThreadSave(head: original, dirtyTurns: [:])
        snapshot.head.continuationCheckpoint = fixture.waiting

        let writer = DiskWriter(threadsDirectory: fixture.directory)
        let saved = await writer.compareAndWriteContinuation(snapshot, replacing: nil)

        XCTAssertTrue(saved)
        XCTAssertEqual(try fixture.readHead(), snapshot.head)
    }

    func testMalformedCheckpointDoesNotMatchMissingCheckpoint() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let original = Data("""
            {"threadID":"\(fixture.id.uuidString)","continuationCheckpoint":{"version":999}}
            """.utf8)
        try original.write(to: fixture.headURL)

        let writer = DiskWriter(threadsDirectory: fixture.directory)
        let saved = await writer.compareAndWriteContinuation(fixture.snapshot(fixture.waiting), replacing: nil)

        XCTAssertFalse(saved)
        XCTAssertEqual(try Data(contentsOf: fixture.headURL), original)
    }

    func testSymlinkAtLockPathLeavesBothFilesUntouched() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let original = try JSONEncoder.storage.encode(fixture.snapshot(nil).head)
        try original.write(to: fixture.headURL)
        let lockTarget = fixture.directory.appendingPathComponent("lock-target")
        let targetBytes = Data("fixture lock target".utf8)
        try targetBytes.write(to: lockTarget)
        let lockURL = fixture.directory.appendingPathComponent(".\(fixture.id.uuidString).lock")
        try FileManager.default.createSymbolicLink(at: lockURL, withDestinationURL: lockTarget)

        let writer = DiskWriter(threadsDirectory: fixture.directory)
        let saved = await writer.compareAndWriteContinuation(fixture.snapshot(fixture.waiting), replacing: nil)

        XCTAssertFalse(saved)
        XCTAssertEqual(try Data(contentsOf: fixture.headURL), original)
        XCTAssertEqual(try Data(contentsOf: lockTarget), targetBytes)
    }

    private struct Fixture: Sendable {
        let directory: URL
        let id = UUID()
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let waiting: ContinuationCheckpoint

        var headURL: URL { directory.appendingPathComponent("\(id.uuidString).json") }
        var turnsDirectory: URL { directory.appendingPathComponent("\(id.uuidString).turns", isDirectory: true) }

        init() throws {
            directory = FileManager.default.temporaryDirectory.appendingPathComponent(
                "ensembyte-continuation-\(UUID().uuidString)", isDirectory: true
            )
            waiting = ContinuationCheckpoint(
                id: UUID(), sourceTurnID: UUID(), provider: .codex, accountID: UUID(),
                providerSessionID: "fixture-session", waitDeadline: now, expiresAt: now.addingTimeInterval(60)
            )
            try FileManager.default.createDirectory(
                at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700]
            )
        }

        func newChatIntent(review: Bool = false) throws -> ContinuationHandoffIntent {
            try XCTUnwrap(ContinuationHandoffIntent(
                sourceThreadID: UUID(), sourceCheckpointID: UUID(), destinationThreadID: id,
                destinationAccountID: UUID(), destinationProvider: .codex, draftText: "Finish this",
                autoStart: true, requiresAttachmentReview: review
            ))
        }

        func firstMessage(_ text: String, head: ThreadDocument) -> ThreadSave {
            var proposed = ThreadSave(head: head, dirtyTurns: [:])
            var turn = TurnRecord(index: 0)
            let item = TimelineItem(turnID: turn.id, content: .user(UserMessage(text: text)))
            turn.userItemID = item.id
            proposed.head.turns = [turn]
            proposed.head.items = [item]
            return proposed
        }

        func snapshot(_ checkpoint: ContinuationCheckpoint?) -> ThreadSave {
            var head = ThreadDocument(threadID: id)
            head.continuationCheckpoint = checkpoint
            return ThreadSave(head: head, dirtyTurns: [:])
        }

        func claim() throws -> ContinuationCheckpoint {
            var checkpoint = waiting
            guard checkpoint.claim(continuationTurnID: UUID(), at: now, expectedOwner: waiting.owner) else {
                throw InvalidFixture.claimRejected
            }
            return checkpoint
        }

        func readHead() throws -> ThreadDocument {
            try JSONDecoder.storage.decode(ThreadDocument.self, from: Data(contentsOf: headURL))
        }

        func remove() {
            try? FileManager.default.removeItem(at: directory)
        }

        private enum InvalidFixture: Error {
            case claimRejected
        }
    }
}
