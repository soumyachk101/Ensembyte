/**
 * [INPUT]: Uses the legacy Library decoder, DiskWriter, and temporary persistence fixtures.
 * [OUTPUT]: Checks legacy compatibility, rejection of damaged roots, and preservation of saved bytes after failed writes.
 * [POS]: Exercises the library and writer without opening Application Support.
 * [PROTOCOL]: Update this header on change, then check AGENTS.md
 */
import Foundation
import XCTest

@testable import Ensembyte

final class PersistenceRecoveryTests: XCTestCase {
    func testLegacyLibraryRetainsIntactRecordsBesideDamagedEntries() throws {
        let projectID = UUID()
        let threadID = UUID()
        let project: [String: Any] = [
            "id": projectID.uuidString,
            "name": "Synthetic project",
            "path": "/fixture/project",
        ]
        let thread: [String: Any] = [
            "id": threadID.uuidString,
            "projectID": projectID.uuidString,
            "title": "Keep this conversation",
        ]
        let data = try JSONSerialization.data(withJSONObject: [
            "projects": [project, ["id": "damaged project"]],
            "threads": [["id": "damaged thread"], thread],
        ])

        let library = try JSONDecoder.storage.decode(Library.self, from: data)

        XCTAssertEqual(library.projects.map(\.id), [projectID])
        XCTAssertEqual(library.threads.map(\.id), [threadID])
        XCTAssertEqual(library.threads.first?.title, "Keep this conversation")
    }

    func testLegacyLibraryAcceptsAnExplicitlyEmptyLibrary() throws {
        let data = Data(#"{"projects":[],"threads":[]}"#.utf8)

        let library = try JSONDecoder.storage.decode(Library.self, from: data)

        XCTAssertTrue(library.projects.isEmpty)
        XCTAssertTrue(library.threads.isEmpty)
    }

    func testLegacyDecoderRejectsMalformedCollectionShape() {
        let data = Data(#"{"projects":[],"threads":{"saved":"damaged container"}}"#.utf8)

        XCTAssertThrowsError(try JSONDecoder.storage.decode(Library.self, from: data))
    }

    func testLegacyDecoderDoesNotTreatUnrecognizedEnvelopeAsEmptyLibrary() {
        let data = Data(#"{"schemaVersion":999,"payload":{"projects":[],"threads":[]}}"#.utf8)

        XCTAssertThrowsError(try JSONDecoder.storage.decode(Library.self, from: data))
    }

    func testWriterLeavesExistingLegacySnapshotIntactOnEncodingFailure() async throws {
        let root = try makeFixtureDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let libraryURL = root.appendingPathComponent("library.json")
        let legacyBytes = Data(#"{"projects":[],"threads":[]}"#.utf8)
        try legacyBytes.write(to: libraryURL)
        let writer = DiskWriter()

        do {
            try await writer.writeOrThrow(RejectedFixture(), to: libraryURL)
            XCTFail("The synthetic serialization failure must reach the caller.")
        } catch RejectedFixture.EncodingFailure.intentional {
            XCTAssertEqual(try Data(contentsOf: libraryURL), legacyBytes)
            XCTAssertNotNil(writer.lastWriteError(of: libraryURL))
        }
    }

    func testWriterReportsBlockedDestinationAndPreservesTheObstruction() async throws {
        let root = try makeFixtureDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let obstruction = root.appendingPathComponent("not-a-directory")
        let original = Data("preserve this fixture file".utf8)
        try original.write(to: obstruction)
        let libraryURL = obstruction.appendingPathComponent("library.json")
        let writer = DiskWriter()

        do {
            try await writer.writeOrThrow(Library(), to: libraryURL)
            XCTFail("A regular file cannot serve as the destination directory.")
        } catch {
            XCTAssertEqual(try Data(contentsOf: obstruction), original)
            XCTAssertNotNil(writer.lastWriteError(of: libraryURL))
        }
    }

    private func makeFixtureDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
            "ensembyte-recovery-\(UUID().uuidString)", isDirectory: true
        )
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700]
        )
        return directory
    }

    private struct RejectedFixture: Encodable, Sendable {
        enum EncodingFailure: Error {
            case intentional
        }

        func encode(to encoder: any Encoder) throws {
            throw EncodingFailure.intentional
        }
    }
}
