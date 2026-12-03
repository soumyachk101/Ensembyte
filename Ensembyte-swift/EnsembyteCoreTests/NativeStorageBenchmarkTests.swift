/**
 * [INPUT]: Uses native turn serialization and disposable transcript fixtures.
 * [OUTPUT]: Records JSON elapsed-time samples for opening and salvaging transcript history.
 * [POS]: Measures the production turn reader in the isolated XCTest host.
 * [PROTOCOL]: Update this header on change, then check AGENTS.md
 */
import Foundation
import XCTest
@testable import Ensembyte

final class NativeStorageBenchmarkTests: XCTestCase {
    private struct FixtureTurnFile: Encodable {
        let revisions: [String: StoredTurn]
    }

    private struct Result: Encodable {
        let schemaVersion = 1
        let measurement: String
        let messages: Int
        let recoveredMessages: Int
        let serializedBytes: Int
        let elapsedSeconds: [Double]
        let medianSeconds: Double
        let p95Seconds: Double
    }

    func testMeasureNativeTranscriptOpenAndSalvage() throws {
        try XCTSkipUnless(
            EnsembyteApp.isUnitTestHost
                && ProcessInfo.processInfo.environment["ENSEMBYTE_NATIVE_STORAGE_BENCHMARK"] == "1",
            "Use the isolated benchmark runner to collect storage timings."
        )

        for messages in [1_000, 10_000] {
            let workspace = try TemporaryTestWorkspace()
            defer { workspace.cleanUp() }
            let references = try writeTranscript(messages: messages, directory: workspace.directory)
            let threadID = UUID()
            try measure("transcript read", messages: messages, expecting: messages) {
                Storage.readTurns(threadID, from: workspace.directory, references: references)
            }

            let damaged = try XCTUnwrap(references.dropFirst(references.count / 2).first)
            let damagedURL = workspace.directory.appending(path: damaged.id.uuidString + ".json")
            let damagedBytes = Data("incomplete fixture".utf8)
            try damagedBytes.write(to: damagedURL, options: .atomic)
            try measure("transcript salvage", messages: messages, expecting: messages - 2) {
                Storage.readTurns(threadID, from: workspace.directory, references: references)
            }
            XCTAssertEqual(try Data(contentsOf: damagedURL), damagedBytes)
        }
    }

    private func writeTranscript(messages: Int, directory: URL) throws -> [ThreadTurnReference] {
        let encoder = JSONEncoder.storage
        return try (0..<messages / 2).map { index in
            let turnID = UUID()
            let date = Date(timeIntervalSince1970: 1_750_000_000 + Double(index))
            let userID = "user-\(index)"
            let replyID = "assistant-\(index)"
            let turn = TurnRecord(id: turnID, index: index, startedAt: date, completedAt: date, status: .completed, userItemID: userID)
            let prompt = TimelineItem(id: userID, turnID: turnID, date: date, content: .user(UserMessage(
                text: "Review inventory fixture item \(index % 6) for audit \(index)."
            )))
            let reply = TimelineItem(id: replyID, turnID: turnID, date: date, content: .assistant(AssistantMessage(
                text: "**Inventory audit \(index)**\n\n- Checked synthetic item \(index % 6).\n- Reorder threshold: 30."
            )))
            let stored = StoredTurn(turn: turn, items: [prompt, reply],
                                    itemPositions: [userID: Double(index * 2), replyID: Double(index * 2 + 1)])
            let url = directory.appending(path: turnID.uuidString + ".json")
            try encoder.encode(FixtureTurnFile(revisions: ["1": stored])).write(to: url)
            return ThreadTurnReference(id: turnID, revision: 1)
        }
    }

    private func measure(
        _ name: String, messages: Int, expecting count: Int,
        read: () -> (document: ThreadDocument, cost: Int)
    ) throws {
        // Warm the filesystem cache before collecting samples.
        XCTAssertEqual(read().document.items.count, count)
        var elapsed: [Double] = []
        var bytes = 0
        for _ in 0..<20 {
            let start = ProcessInfo.processInfo.systemUptime
            let result = read()
            elapsed.append(ProcessInfo.processInfo.systemUptime - start)
            XCTAssertEqual(result.document.items.count, count)
            XCTAssertEqual(result.document.turns.count, count / 2)
            bytes = result.cost
        }
        let ordered = elapsed.sorted()
        let middle = ordered.count / 2
        let report = Result(
            measurement: name, messages: messages, recoveredMessages: count,
            serializedBytes: bytes, elapsedSeconds: elapsed,
            medianSeconds: (ordered[middle - 1] + ordered[middle]) / 2,
            p95Seconds: ordered[Int(ceil(Double(ordered.count) * 0.95)) - 1]
        )
        let attachment = XCTAttachment(data: try JSONEncoder().encode(report), uniformTypeIdentifier: "public.json")
        attachment.name = "\(name.replacingOccurrences(of: " ", with: "-"))-\(messages).json"
        attachment.lifetime = .keepAlways
        add(attachment)
        print("Storage benchmark: \(name), \(messages) messages, median \(report.medianSeconds)s, p95 \(report.p95Seconds)s.")
    }
}
