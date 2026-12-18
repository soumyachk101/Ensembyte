/**
 * [INPUT]: Uses XCTest and the Core checkpoint and thread document models.
 * [OUTPUT]: Verifies checkpoint persistence, claim eligibility, terminal failure and uncertain recovery.
 * [POS]: Exercises the persisted continuation state through the thread document boundary.
 * [PROTOCOL]: Update this header on change, then check AGENTS.md
 */
import Foundation
import XCTest
@testable import Ensembyte

final class ContinuationCheckpointTests: XCTestCase {
    private let deadline = Date(timeIntervalSinceReferenceDate: 100)
    private let expiry = Date(timeIntervalSinceReferenceDate: 200)
    private let owner = ContinuationCheckpoint.Owner(
        provider: .codex, accountID: UUID(), providerSessionID: "provider-session"
    )
    private let sourceTurnID = UUID()
    private let continuationTurnID = UUID()

    func testLegacyThreadDocumentKeepsTranscriptAndForwardedContext() throws {
        let legacy = document()
        let encoded = try JSONEncoder().encode(legacy)
        var fields = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        fields.removeValue(forKey: "continuationCheckpoint")
        let data = try JSONSerialization.data(withJSONObject: fields)
        let restored = try JSONDecoder().decode(ThreadDocument.self, from: data)

        XCTAssertEqual(restored, legacy)
        XCTAssertNil(restored.continuationCheckpoint)
    }

    func testUnsupportedOrMalformedCheckpointKeepsTranscriptAndDisablesDispatch() throws {
        let original = document(checkpoint: checkpoint())
        let data = try JSONEncoder().encode(original)
        let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let persisted = try XCTUnwrap(fields["continuationCheckpoint"] as? [String: Any])
        let invalidValues: [Any] = [
            "not a checkpoint",
            persisted.merging(["version": 2]) { _, replacement in replacement },
            persisted.merging(["state": "retrying"]) { _, replacement in replacement },
            persisted.merging(["state": "claimed"]) { _, replacement in replacement },
            persisted.merging(["continuationTurnID": continuationTurnID.uuidString]) { _, replacement in replacement },
            persisted.merging(["waitDeadline": "tomorrow"]) { _, replacement in replacement },
            persisted.merging(["accountID": "invalid UUID"]) { _, replacement in replacement },
            persisted.filter { $0.key != "accountID" },
            persisted.merging(["providerSessionID": " "]) { _, replacement in replacement }
        ]

        for value in invalidValues {
            var modified = fields
            modified["continuationCheckpoint"] = value
            let corrupted = try JSONSerialization.data(withJSONObject: modified)
            let restored = try JSONDecoder().decode(ThreadDocument.self, from: corrupted)

            XCTAssertNil(restored.continuationCheckpoint)
            XCTAssertEqual(restored.items, original.items)
            XCTAssertEqual(restored.continuation, original.continuation)
        }
    }

    func testWaitingDeadlineSurvivesThreadRoundTrip() throws {
        let waiting = checkpoint()
        let restored = try XCTUnwrap(roundTrip(document(checkpoint: waiting)).continuationCheckpoint)

        XCTAssertEqual(restored, waiting)
        XCTAssertEqual(restored.waitDeadline, deadline)
        XCTAssertEqual(restored.expiresAt, expiry)
        XCTAssertEqual(restored.decision(at: deadline.addingTimeInterval(-1), expectedOwner: owner),
                       .waiting(until: deadline))
        XCTAssertEqual(restored.decision(at: deadline, expectedOwner: owner), .readyToClaim)
    }

    func testUnknownResetStaysWaitingWithoutAutomaticEligibility() throws {
        let defaultOwner = ContinuationCheckpoint.Owner(provider: .codex, accountID: nil,
                                                        providerSessionID: owner.providerSessionID)
        let waiting = ContinuationCheckpoint(id: UUID(), sourceTurnID: sourceTurnID, provider: defaultOwner.provider,
                                             accountID: nil, providerSessionID: defaultOwner.providerSessionID,
                                             waitDeadline: nil, expiresAt: nil)
        var restored = try XCTUnwrap(roundTrip(document(checkpoint: waiting)).continuationCheckpoint)

        XCTAssertEqual(restored, waiting)
        XCTAssertEqual(restored.state, .waiting)
        XCTAssertEqual(restored.decision(at: expiry, expectedOwner: defaultOwner), .waiting(until: nil))
        XCTAssertFalse(restored.claim(continuationTurnID: continuationTurnID, at: expiry, expectedOwner: defaultOwner))
    }

    func testEarlyAndExpiredClaimsAreRejected() {
        var waiting = checkpoint()

        XCTAssertFalse(waiting.claim(continuationTurnID: continuationTurnID, at: deadline.addingTimeInterval(-1),
                                     expectedOwner: owner))
        XCTAssertFalse(waiting.claim(continuationTurnID: continuationTurnID, at: expiry, expectedOwner: owner))
        XCTAssertEqual(waiting.decision(at: expiry, expectedOwner: owner), .ineligible)
        XCTAssertEqual(waiting.state, .waiting)
    }

    func testClaimRequiresMatchingProviderAccountAndSessionAndOccursOnce() {
        var waiting = checkpoint()
        let otherOwners: [ContinuationCheckpoint.Owner] = [
            .init(provider: .claude, accountID: owner.accountID, providerSessionID: owner.providerSessionID),
            .init(provider: owner.provider, accountID: nil, providerSessionID: owner.providerSessionID),
            .init(provider: owner.provider, accountID: owner.accountID, providerSessionID: "different-session")
        ]

        for otherOwner in otherOwners {
            XCTAssertFalse(waiting.claim(continuationTurnID: continuationTurnID, at: deadline, expectedOwner: otherOwner))
        }
        XCTAssertFalse(waiting.claim(continuationTurnID: sourceTurnID, at: deadline, expectedOwner: owner))
        XCTAssertTrue(waiting.claim(continuationTurnID: continuationTurnID, at: deadline, expectedOwner: owner))
        XCTAssertFalse(waiting.claim(continuationTurnID: continuationTurnID, at: deadline, expectedOwner: owner))
        XCTAssertFalse(waiting.claim(continuationTurnID: UUID(), at: deadline, expectedOwner: owner))
        XCTAssertEqual(waiting.state, .claimed(continuationTurnID: continuationTurnID))
    }

    func testCancellationBeforeClaimSurvivesReload() throws {
        var waiting = checkpoint()
        XCTAssertTrue(waiting.cancel(expectedOwner: owner))
        var restored = try XCTUnwrap(roundTrip(document(checkpoint: waiting)).continuationCheckpoint)

        XCTAssertEqual(restored.state, .cancelled)
        XCTAssertEqual(restored.decision(at: deadline, expectedOwner: owner), .ineligible)
        XCTAssertFalse(restored.claim(continuationTurnID: continuationTurnID, at: deadline, expectedOwner: owner))
    }

    func testRestoredClaimRequiresRecoveryAndCannotAutomaticallyClaimAgain() throws {
        var claimed = checkpoint()
        XCTAssertTrue(claimed.claim(continuationTurnID: continuationTurnID, at: deadline, expectedOwner: owner))
        var restored = try XCTUnwrap(roundTrip(document(checkpoint: claimed)).continuationCheckpoint)

        XCTAssertEqual(restored.decision(at: deadline, expectedOwner: owner),
                       .recoveryRequired(continuationTurnID: continuationTurnID))
        XCTAssertEqual(restored.decision(at: expiry, expectedOwner: owner),
                       .recoveryRequired(continuationTurnID: continuationTurnID))
        XCTAssertFalse(restored.claim(continuationTurnID: UUID(), at: deadline, expectedOwner: owner))
        XCTAssertFalse(restored.cancel(expectedOwner: owner))
    }

    func testOnlyConfirmedFailureOfTheClaimedTurnCanRetireItWithoutReplay() throws {
        var claimed = checkpoint()
        let wrong = ContinuationCheckpoint.Owner(provider: owner.provider, accountID: UUID(),
                                                  providerSessionID: owner.providerSessionID)
        XCTAssertFalse(claimed.complete(continuationTurnID: continuationTurnID, expectedOwner: owner, status: .failed))
        XCTAssertTrue(claimed.claim(continuationTurnID: continuationTurnID, at: deadline, expectedOwner: owner))
        XCTAssertFalse(claimed.complete(continuationTurnID: continuationTurnID, expectedOwner: wrong, status: .failed))
        XCTAssertFalse(claimed.complete(continuationTurnID: UUID(), expectedOwner: owner, status: .failed))
        XCTAssertFalse(claimed.complete(continuationTurnID: continuationTurnID, expectedOwner: owner, status: .running))
        XCTAssertFalse(claimed.complete(continuationTurnID: continuationTurnID, expectedOwner: owner, status: .interrupted))
        XCTAssertEqual(claimed.state, .claimed(continuationTurnID: continuationTurnID))
        XCTAssertTrue(claimed.complete(continuationTurnID: continuationTurnID, expectedOwner: owner, status: .failed))
        let restored = try XCTUnwrap(roundTrip(document(checkpoint: claimed)).continuationCheckpoint)
        XCTAssertEqual(restored.state, .cancelled)
        XCTAssertEqual(restored.decision(at: deadline, expectedOwner: owner), .ineligible)
    }

    func testCompletionRequiresMatchingClaimAndPreventsRedispatch() throws {
        var claimed = checkpoint()
        XCTAssertFalse(claimed.complete(continuationTurnID: continuationTurnID, expectedOwner: owner))
        XCTAssertTrue(claimed.claim(continuationTurnID: continuationTurnID, at: deadline, expectedOwner: owner))
        XCTAssertFalse(claimed.complete(continuationTurnID: UUID(), expectedOwner: owner))
        XCTAssertTrue(claimed.complete(continuationTurnID: continuationTurnID, expectedOwner: owner))
        let restored = try XCTUnwrap(roundTrip(document(checkpoint: claimed)).continuationCheckpoint)

        XCTAssertEqual(restored.state, .completed)
        XCTAssertEqual(restored.decision(at: deadline, expectedOwner: owner), .ineligible)
    }

    private func checkpoint() -> ContinuationCheckpoint {
        ContinuationCheckpoint(id: UUID(), sourceTurnID: sourceTurnID, provider: owner.provider,
                               accountID: owner.accountID, providerSessionID: owner.providerSessionID,
                               waitDeadline: deadline, expiresAt: expiry)
    }

    private func document(checkpoint: ContinuationCheckpoint? = nil) -> ThreadDocument {
        var document = ThreadDocument(threadID: UUID())
        document.items = [
            TimelineItem(turnID: sourceTurnID, date: deadline, content: .user(UserMessage(text: "Keep this transcript")))
        ]
        document.continuation = ThreadContinuation(sourceThreadID: UUID(), sourceTitle: "Earlier chat",
                                                   context: "Forwarded context", isTruncated: false)
        document.continuationCheckpoint = checkpoint
        return document
    }

    private func roundTrip(_ document: ThreadDocument) throws -> ThreadDocument {
        try JSONDecoder().decode(ThreadDocument.self, from: JSONEncoder().encode(document))
    }
}
