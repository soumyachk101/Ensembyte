/**
 * [INPUT]: Uses XCTest, LimitHandoff, and the Core checkpoint and thread document models.
 * [OUTPUT]: Verifies approval binding, idempotency, payload sanitization, and manual Send after restart.
 * [POS]: Exercises the source and destination documents with synthetic handoff data.
 * [PROTOCOL]: Update this header on change, then check AGENTS.md
 */
import Foundation
import XCTest
@testable import Ensembyte

final class ContinuationHandoffRecoveryTests: XCTestCase {
    private let sourceThreadID = UUID()
    private let checkpointID = UUID()
    private let destinationThreadID = UUID()
    private let destinationAccountID = UUID()
    private let owner = ContinuationCheckpoint.Owner(
        provider: .codex, accountID: UUID(), providerSessionID: "synthetic-source-session"
    )
    private let deadline = Date(timeIntervalSinceReferenceDate: 100)

    func testVersionOneCheckpointAndLegacyTranscriptDecodeWithoutHandoff() throws {
        let original = sourceDocument(checkpoint())
        var fields = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(original)) as? [String: Any])
        var stored = try XCTUnwrap(fields["continuationCheckpoint"] as? [String: Any])
        stored["version"] = 1
        stored.removeValue(forKey: "approvedHandoff")
        stored.removeValue(forKey: "handoffDraftCreated")
        fields["continuationCheckpoint"] = stored
        fields.removeValue(forKey: "handoffDraft")
        let restored = try JSONDecoder().decode(ThreadDocument.self, from: JSONSerialization.data(withJSONObject: fields))
        XCTAssertEqual(restored, original)
        XCTAssertEqual(restored.continuationCheckpoint?.decision(at: deadline, expectedOwner: owner), .readyToClaim)
        XCTAssertNil(restored.continuationCheckpoint?.pendingHandoff)

        fields.removeValue(forKey: "continuationCheckpoint")
        let legacy = try JSONDecoder().decode(ThreadDocument.self, from: JSONSerialization.data(withJSONObject: fields))
        XCTAssertNil(legacy.continuationCheckpoint)
        XCTAssertNil(legacy.handoffDraft)
        XCTAssertEqual(legacy.items, original.items)
    }

    func testApprovalRequiresMatchingWaitingCheckpoint() throws {
        let proposal = try intent()
        let wrongCheckpoint = try intent(checkpointID: UUID())
        let wrongOwner = ContinuationCheckpoint.Owner(
            provider: owner.provider, accountID: owner.accountID, providerSessionID: "another-synthetic-session"
        )
        var waiting = checkpoint()
        XCTAssertNil(waiting.approveHandoff(wrongCheckpoint, expectedOwner: owner))
        XCTAssertNil(waiting.approveHandoff(proposal, expectedOwner: wrongOwner))
        XCTAssertEqual(waiting.state, .waiting)

        var cancelled = waiting
        XCTAssertTrue(cancelled.cancel(expectedOwner: owner))
        XCTAssertNil(cancelled.approveHandoff(proposal, expectedOwner: owner))
        var claimed = waiting
        let claimID = UUID()
        XCTAssertTrue(claimed.claim(continuationTurnID: claimID, at: deadline, expectedOwner: owner))
        XCTAssertNil(claimed.approveHandoff(proposal, expectedOwner: owner))
        XCTAssertTrue(claimed.complete(continuationTurnID: claimID, expectedOwner: owner))
        XCTAssertNil(claimed.approveHandoff(proposal, expectedOwner: owner))

        XCTAssertEqual(waiting.approveHandoff(proposal, expectedOwner: owner), proposal)
        XCTAssertEqual(waiting.state, .cancelled)
        XCTAssertEqual(waiting.pendingHandoff, proposal)
    }

    func testRepeatApprovalKeepsOriginalDestinationAndText() throws {
        var original = checkpoint()
        let first = try intent()
        XCTAssertEqual(original.approveHandoff(first, expectedOwner: owner), first)
        var restored = try XCTUnwrap(roundTrip(sourceDocument(original)).continuationCheckpoint)
        let repeated = try intent(destinationThreadID: UUID(), objective: "Reworded synthetic objective")
        let differentAccount = try intent(destinationAccountID: UUID())

        XCTAssertNil(restored.approveHandoff(differentAccount, expectedOwner: owner))
        XCTAssertEqual(restored.approveHandoff(repeated, expectedOwner: owner), first)
        XCTAssertEqual(restored.pendingHandoff?.destinationThreadID, destinationThreadID)
        XCTAssertFalse(restored.markHandoffDraftCreated(destinationThreadID: UUID()))
        XCTAssertTrue(restored.markHandoffDraftCreated(destinationThreadID: destinationThreadID))
        XCTAssertTrue(restored.markHandoffDraftCreated(destinationThreadID: destinationThreadID))
        var finished = try XCTUnwrap(roundTrip(sourceDocument(restored)).continuationCheckpoint)
        XCTAssertNil(finished.pendingHandoff)
        XCTAssertEqual(finished.approveHandoff(repeated, expectedOwner: owner), first)
    }

    func testInterruptedHandoffRestoresOnlyTheUnsentDestination() throws {
        var source = checkpoint()
        let approved = try intent()
        XCTAssertEqual(source.approveHandoff(approved, expectedOwner: owner), approved)
        let original = sourceDocument(source)
        let reopened = try roundTrip(original)
        var restored = try XCTUnwrap(reopened.continuationCheckpoint)
        let pending = try XCTUnwrap(restored.pendingHandoff)
        XCTAssertEqual(reopened.items, original.items)
        XCTAssertEqual(restored.decision(at: deadline, expectedOwner: owner), .ineligible)
        XCTAssertFalse(restored.claim(continuationTurnID: UUID(), at: deadline, expectedOwner: owner))

        let destination = try roundTrip(pending.makeDestinationDocument())
        XCTAssertEqual(destination.threadID, destinationThreadID)
        XCTAssertEqual(destination.handoffDraft, approved)
        XCTAssertEqual(destination.handoffDraft?.destinationProvider, owner.provider)
        XCTAssertEqual(destination.handoffDraft?.destinationAccountID, destinationAccountID)
        XCTAssertEqual(destination.handoffDraft?.sourceCheckpointID, checkpointID)
        XCTAssertNil(destination.continuationCheckpoint)
        XCTAssertNil(destination.continuation)
        XCTAssertTrue(destination.items.isEmpty)
        XCTAssertTrue(destination.turns.isEmpty)
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(destination), as: UTF8.self)
            .contains(owner.providerSessionID))

        var cleared = destination
        cleared.handoffDraft = nil
        XCTAssertNil(try roundTrip(cleared).handoffDraft)
    }

    func testManualSendSurvivesRestartWithoutSavingAnotherCopyOfTheDraft() throws {
        let approved = try intent()
        var destination = approved.makeDestinationDocument()
        let legacy = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(destination)) as? [String: Any])
        XCTAssertNil(legacy["handoffRequiresManualSend"])
        XCTAssertNil(try roundTrip(destination).handoffRequiresManualSend)

        destination.handoffRequiresManualSend = true
        let reopened = try roundTrip(roundTrip(destination))
        XCTAssertEqual(reopened.handoffDraft, approved)
        XCTAssertEqual(reopened.handoffRequiresManualSend, true)
        var stored = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(reopened)) as? [String: Any])
        XCTAssertEqual(stored.removeValue(forKey: "handoffRequiresManualSend") as? Bool, true)
        XCTAssertEqual(try JSONSerialization.data(withJSONObject: stored, options: .sortedKeys),
                       try JSONSerialization.data(withJSONObject: legacy, options: .sortedKeys))
    }

    func testManualSendOnlyAppliesToAnExistingBoundDraft() throws {
        var destination = try intent().makeDestinationDocument()
        destination.handoffRequiresManualSend = true
        destination.threadID = UUID()
        let unbound = try roundTrip(destination)
        XCTAssertNil(unbound.handoffDraft)
        XCTAssertNil(unbound.handoffRequiresManualSend)
        destination.handoffDraft = nil
        XCTAssertNil(try roundTrip(destination).handoffRequiresManualSend)
    }

    func testMalformedManualSendFlagKeepsDraftForExplicitReview() throws {
        let approved = try intent()
        let destination = approved.makeDestinationDocument()
        let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(destination)) as? [String: Any])
        for invalid: Any in [NSNull(), "false", 0, ["manual": true]] {
            let stored = replacing(fields, "handoffRequiresManualSend", invalid)
            let restored = try JSONDecoder().decode(ThreadDocument.self, from: JSONSerialization.data(withJSONObject: stored))
            XCTAssertEqual(restored.handoffDraft, approved)
            XCTAssertEqual(restored.handoffRequiresManualSend, true)
        }
        let explicitFalse = replacing(fields, "handoffRequiresManualSend", false)
        let restored = try JSONDecoder().decode(ThreadDocument.self, from: JSONSerialization.data(withJSONObject: explicitFalse))
        XCTAssertNil(restored.handoffRequiresManualSend)
    }

    func testMalformedIntentsFailClosedAndKeepTheTranscript() throws {
        var source = checkpoint()
        let approved = try intent()
        XCTAssertEqual(source.approveHandoff(approved, expectedOwner: owner), approved)
        let original = sourceDocument(source)
        let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(original)) as? [String: Any])
        let checkpointFields = try XCTUnwrap(fields["continuationCheckpoint"] as? [String: Any])
        let intentFields = try XCTUnwrap(checkpointFields["approvedHandoff"] as? [String: Any])
        let malformedIntents = [
            intentFields.filter { $0.key != "destinationAccountID" },
            replacing(intentFields, "destinationThreadID", "bad-uuid"),
            replacing(intentFields, "destinationThreadID", sourceThreadID.uuidString),
            replacing(intentFields, "destinationAccountID", try XCTUnwrap(owner.accountID).uuidString),
            replacing(intentFields, "destinationProvider", ProviderKind.claude.rawValue),
            replacing(intentFields, "sourceCheckpointID", UUID().uuidString),
            replacing(intentFields, "sourceThreadID", UUID().uuidString),
            replacing(intentFields, "draftText", "  "),
            replacing(intentFields, "draftText", String(repeating: "a", count: 20_000)),
            replacing(intentFields, "draftText", "Objective with API_KEY=synthetic-credential"),
            replacing(intentFields, "draftText", "Objective with \(owner.providerSessionID)")
        ]
        var malformedCheckpoints = malformedIntents.map { replacing(checkpointFields, "approvedHandoff", $0) }
        malformedCheckpoints.append(replacing(checkpointFields, "state", "waiting"))
        malformedCheckpoints.append(replacing(checkpointFields.filter { $0.key != "approvedHandoff" },
                                               "handoffDraftCreated", true))
        for malformed in malformedCheckpoints {
            let payload = replacing(fields, "continuationCheckpoint", malformed)
            let restored = try JSONDecoder().decode(ThreadDocument.self,
                from: JSONSerialization.data(withJSONObject: payload))
            XCTAssertNil(restored.continuationCheckpoint)
            XCTAssertEqual(restored.items, original.items)
        }

        var misboundDestination = approved.makeDestinationDocument()
        misboundDestination.threadID = UUID()
        XCTAssertNil(try roundTrip(misboundDestination).handoffDraft)
    }

    func testDraftUsesBoundedApprovedContextAndSafeGitMetadata() throws {
        let home = "/synthetic/account-config"
        let objective = "Review \(owner.providerSessionID) and API_KEY=fixture-credential under \(home)/auth.json"
        let remaining = """
        Inspect Sources/Fixture.swift; \(String(repeating: "x", count: 2_001)) end of synthetic input
        """
        let approved = try intent(objective: objective, remaining: remaining, accountHomePaths: [home])

        XCTAssertTrue(approved.draftText.contains("Review"))
        XCTAssertTrue(approved.draftText.contains("Sources/Fixture.swift"))
        XCTAssertTrue(approved.draftText.contains("2 completed tool operations"))
        XCTAssertTrue(approved.draftText.contains("HEAD abcdef123456, 3 changed paths."))
        for omitted in [home, owner.providerSessionID, "fixture-credential", "end of synthetic input"] {
            XCTAssertFalse(approved.draftText.contains(omitted))
        }
        XCTAssertNil(handoff().intent(to: destinationAccountID, destinationThreadID: destinationThreadID,
            objective: " ", remaining: "", sourceProviderSessionID: owner.providerSessionID))
        XCTAssertNil(handoff().intent(to: destinationAccountID, destinationThreadID: sourceThreadID,
            objective: "Synthetic objective", remaining: "", sourceProviderSessionID: owner.providerSessionID))
    }

    private func checkpoint() -> ContinuationCheckpoint {
        ContinuationCheckpoint(id: checkpointID, sourceTurnID: UUID(), provider: owner.provider,
                               accountID: owner.accountID, providerSessionID: owner.providerSessionID,
                               waitDeadline: deadline, expiresAt: nil)
    }

    private func handoff(checkpointID: UUID? = nil) -> LimitHandoff {
        LimitHandoff(sourceThreadID: sourceThreadID, checkpointID: checkpointID ?? self.checkpointID,
                     provider: owner.provider, sourceAccountID: owner.accountID, completedTools: 2,
                     gitState: "HEAD abcdef123456, 3 changed paths.")
    }

    private func intent(checkpointID: UUID? = nil, destinationThreadID: UUID? = nil,
                        destinationAccountID: UUID? = nil, objective: String = "Finish the synthetic task",
                        remaining: String = "Review the pending change", accountHomePaths: [String] = []) throws
        -> ContinuationHandoffIntent {
        try XCTUnwrap(handoff(checkpointID: checkpointID).intent(to: destinationAccountID ?? self.destinationAccountID,
            destinationThreadID: destinationThreadID ?? self.destinationThreadID, objective: objective,
            remaining: remaining, sourceProviderSessionID: owner.providerSessionID, accountHomePaths: accountHomePaths))
    }

    private func sourceDocument(_ checkpoint: ContinuationCheckpoint) -> ThreadDocument {
        var document = ThreadDocument(threadID: sourceThreadID)
        document.continuationCheckpoint = checkpoint
        document.items = [
            TimelineItem(turnID: checkpoint.sourceTurnID, content: .user(UserMessage(text: "Synthetic source transcript")))
        ]
        return document
    }

    private func replacing(_ fields: [String: Any], _ key: String, _ value: Any) -> [String: Any] {
        var fields = fields
        fields[key] = value
        return fields
    }

    private func roundTrip(_ document: ThreadDocument) throws -> ThreadDocument {
        try JSONDecoder().decode(ThreadDocument.self, from: JSONEncoder().encode(document))
    }
}
