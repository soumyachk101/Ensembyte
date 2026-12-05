/**
 * [INPUT]: Uses AppModel's thread notification events and the native requests they construct.
 * [OUTPUT]: Tests fixed product copy and the opaque thread routing payload.
 * [POS]: Tests the request passed to Notification Center without scheduling a banner.
 * [PROTOCOL]: Update this header on change, then check AGENTS.md
 */
import Foundation
import UserNotifications
import XCTest

@testable import Ensembyte

final class NativeNotificationPrivacyTests: XCTestCase {
    @MainActor
    func testTerminalTurnNotificationsUseFixedCopyAndRouteByThreadID() throws {
        let expected: [(status: TurnStatus, body: String)] = [
            (.completed, "Finished."),
            (.failed, "Stopped with an error."),
            (.interrupted, "Stopped."),
        ]
        let threadID = try XCTUnwrap(UUID(uuidString: "C4C37C92-65E0-4951-95C9-21BF7BF81C22"))

        for (status, body) in expected {
            let event = try XCTUnwrap(AppModel.ThreadNotification(finishedTurn: status))
            let request = event.request(threadID: threadID, sound: nil)
            assertPrivateRequest(request, body: body, threadID: threadID)
            XCTAssertNil(request.content.sound)
        }
        XCTAssertNil(AppModel.ThreadNotification(finishedTurn: .running))
    }

    @MainActor
    func testWaitingForInputNotificationUsesFixedCopyAndRouteByThreadID() throws {
        let threadID = try XCTUnwrap(UUID(uuidString: "AFAC44AA-8BDF-45A5-BAA1-2646BE0B27FC"))
        let request = AppModel.ThreadNotification.waitingForInput.request(threadID: threadID, sound: .default)

        assertPrivateRequest(request, body: "Waiting for your decision.", threadID: threadID)
        XCTAssertNotNil(request.content.sound)
    }

    @MainActor
    func testBackgroundThreadUpdatesUseFixedCopyAndRouteByThreadID() throws {
        let expected: [(event: AppModel.ThreadNotification, body: String)] = [
            (.hydraUpdate, "Hydra has an update."),
            (.usageLimitReached, "Usage limit reached. Open Ensembyte for details."),
        ]
        let threadID = try XCTUnwrap(UUID(uuidString: "5ECA1ED8-63BF-4820-A280-0DC8E50CEB30"))

        for (event, body) in expected {
            let request = event.request(threadID: threadID, sound: .default)
            assertPrivateRequest(request, body: body, threadID: threadID)
            XCTAssertNotNil(request.content.sound)
        }
    }

    @MainActor
    func testUpdateNotificationSkipsCaptureRunAndPersistsVersionOnlyOnSuccess() async throws {
        let suite = "NativeNotificationPrivacyTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let update = AvailableUpdate(
            version: "2.0.0",
            tag: "v2.0.0",
            downloadURL: try XCTUnwrap(URL(string: "https://github.com/soumyachk101/Ensembyte/releases/download/v2.0.0/Ensembyte-2.0.0.dmg")),
            assetId: 1,
            size: 1024,
            notes: "Release notes",
            releasedAt: nil,
            pageURL: try XCTUnwrap(URL(string: "https://github.com/soumyachk101/Ensembyte/releases/tag/v2.0.0")),
            signedManifestAvailable: true
        )

        var deliveredRequests: [UNNotificationRequest] = []
        let captureAttempt = await UpdateChecker.deliverUpdateNotification(
            about: update,
            defaults: defaults,
            isCaptureRun: true,
            deliver: { request in
                deliveredRequests.append(request)
                return true
            }
        )
        XCTAssertFalse(captureAttempt)
        XCTAssertTrue(deliveredRequests.isEmpty)
        XCTAssertNil(defaults.string(forKey: UpdateChecker.notifiedVersionDefaultsKey))

        let failedAttempt = await UpdateChecker.deliverUpdateNotification(
            about: update,
            defaults: defaults,
            isCaptureRun: false,
            deliver: { request in
                deliveredRequests.append(request)
                return false
            }
        )
        XCTAssertFalse(failedAttempt)
        XCTAssertEqual(deliveredRequests.count, 1)
        XCTAssertNil(defaults.string(forKey: UpdateChecker.notifiedVersionDefaultsKey))

        let succeededAttempt = await UpdateChecker.deliverUpdateNotification(
            about: update,
            defaults: defaults,
            isCaptureRun: false,
            deliver: { request in
                deliveredRequests.append(request)
                return true
            }
        )
        XCTAssertTrue(succeededAttempt)
        XCTAssertEqual(deliveredRequests.count, 2)
        XCTAssertEqual(defaults.string(forKey: UpdateChecker.notifiedVersionDefaultsKey), "2.0.0")

        let duplicateAttempt = await UpdateChecker.deliverUpdateNotification(
            about: update,
            defaults: defaults,
            isCaptureRun: false,
            deliver: { request in
                deliveredRequests.append(request)
                return true
            }
        )
        XCTAssertFalse(duplicateAttempt)
        XCTAssertEqual(deliveredRequests.count, 2)
    }

    private func assertPrivateRequest(
        _ request: UNNotificationRequest,
        body: String,
        threadID: UUID,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let content = request.content
        XCTAssertEqual(content.title, "Ensembyte", file: file, line: line)
        XCTAssertEqual(content.body, body, file: file, line: line)
        XCTAssertEqual(content.subtitle, "", file: file, line: line)
        XCTAssertTrue(content.attachments.isEmpty, file: file, line: line)
        XCTAssertEqual(request.identifier, threadID.uuidString, file: file, line: line)
        XCTAssertNil(request.trigger, file: file, line: line)

        let routingValue = content.userInfo["threadID"] as? String
        XCTAssertEqual(routingValue.flatMap { UUID(uuidString: $0) }, threadID, file: file, line: line)
        XCTAssertEqual(content.userInfo as? [String: String], ["threadID": threadID.uuidString], file: file, line: line)

        let deliveredText = [content.title, content.subtitle, content.body, request.identifier]
            + content.userInfo.map { "\($0.key)=\($0.value)" }
        let privateText = [
            "Secret thread title",
            "Review the confidential prompt",
            "Private workspace",
            "/Users/fixture/private-worktree",
            "Internal provider failure detail",
        ]
        for text in privateText {
            XCTAssertFalse(deliveredText.contains { $0.contains(text) }, file: file, line: line)
        }
    }
}
