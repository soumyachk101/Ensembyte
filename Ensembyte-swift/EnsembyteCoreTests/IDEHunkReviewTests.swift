/**
 * [INPUT]: Uses persisted FileEdit patches, repository diff hunks, and disposable workspaces.
 * [OUTPUT]: Tests revision-bound hunk decisions against the workspace filesystem.
 * [POS]: Exercises IDEHunkReview without a live provider or Git process.
 * [PROTOCOL]: Update this header on change, then check AGENTS.md
 */
import Foundation
import XCTest
@testable import Ensembyte

final class IDEHunkReviewTests: XCTestCase {
    private let patch = """
        diff --git a/notes.txt b/notes.txt
        --- a/notes.txt
        +++ b/notes.txt
        @@ -2,2 +2,3 @@
         anchor
        -before
        +after
        +inserted
        """

    func testApplyChangesOnlyTheDisplayedHunkAndCannotBeReplayed() throws {
        let fixture = try TemporaryTestWorkspace()
        defer { fixture.cleanUp() }
        let root = fixture.directory.path
        let path = fixture.directory.appending(path: "notes.txt")
        try Data("user header\nanchor\nbefore\nuser tail\n".utf8).write(to: path)
        let proposal = self.proposal(at: path)
        let review = try self.review(root: root, proposals: [proposal], state: .pending)

        XCTAssertEqual(review.originalRange, 1..<3)
        XCTAssertEqual(review.replacementRange, 1..<4)
        try IDEHunkReview.decide(.apply, review: review, workspace: root, proposals: [proposal])

        XCTAssertEqual(try Data(contentsOf: path), Data("user header\nanchor\nafter\ninserted\nuser tail\n".utf8))
        XCTAssertThrowsError(try IDEHunkReview.decide(.apply, review: review, workspace: root, proposals: [proposal])) {
            XCTAssertEqual($0 as? WorkspaceFileAccess.Failure, .changed)
        }
    }

    func testRejectPreservesOtherWorkingTreeHunksAndTheFileEncoding() throws {
        let fixture = try TemporaryTestWorkspace()
        defer { fixture.cleanUp() }
        let root = fixture.directory.path
        let path = fixture.directory.appending(path: "notes.txt")
        let otherHunk = "\n@@ -6 +7 @@\n-user old\n+user new"
        let current = "\u{FEFF}head\nanchor\nafter\ninserted\na\nb\nuser new\n"
        try Data(current.utf8).write(to: path)
        let proposal = self.proposal(at: path)
        let shown = try XCTUnwrap(DiffParser.parse(patch + otherHunk).first)
        let reviews = try IDEHunkReview.prepare(shown, repositoryRoot: root, workspace: root, proposals: [proposal])
        let aiHunk = try XCTUnwrap(shown.hunks.first)
        let userHunk = try XCTUnwrap(shown.hunks.last)

        XCTAssertNil(reviews[userHunk.id])
        try IDEHunkReview.decide(.reject, review: XCTUnwrap(reviews[aiHunk.id]), workspace: root, proposals: [proposal])

        XCTAssertEqual(try Data(contentsOf: path), Data("\u{FEFF}head\nanchor\nbefore\na\nb\nuser new\n".utf8))
    }

    func testAcceptAlreadyLandedHunkKeepsItsDiskRevision() throws {
        let fixture = try TemporaryTestWorkspace()
        defer { fixture.cleanUp() }
        let root = fixture.directory.path
        let path = fixture.directory.appending(path: "notes.txt")
        try Data("head\nanchor\nafter\ninserted\n".utf8).write(to: path)
        let proposal = self.proposal(at: path)
        let review = try self.review(root: root, proposals: [proposal])
        let before = try XCTUnwrap(IDEFileIO.open(path.path, workspace: root))

        try IDEHunkReview.decide(.apply, review: review, workspace: root, proposals: [proposal])

        XCTAssertEqual(IDEFileIO.open(path.path, workspace: root)?.revision, before.revision)
    }

    func testConcurrentDiskEditOutsideTheHunkInvalidatesDisplayedReview() throws {
        let fixture = try TemporaryTestWorkspace()
        defer { fixture.cleanUp() }
        let root = fixture.directory.path
        let path = fixture.directory.appending(path: "notes.txt")
        try Data("head\nanchor\nafter\ninserted\n".utf8).write(to: path)
        let proposal = self.proposal(at: path)
        let review = try self.review(root: root, proposals: [proposal])
        let latest = Data("external header\nanchor\nafter\ninserted\n".utf8)
        try latest.write(to: path, options: .atomic)

        XCTAssertThrowsError(try IDEHunkReview.decide(.reject, review: review, workspace: root, proposals: [proposal])) {
            XCTAssertEqual($0 as? WorkspaceFileAccess.Failure, .changed)
        }
        XCTAssertEqual(try Data(contentsOf: path), latest)
    }

    func testStaleCoordinatesStayPreviewOnlyEvenWhenTheTextOccursElsewhere() throws {
        let fixture = try TemporaryTestWorkspace()
        defer { fixture.cleanUp() }
        let root = fixture.directory.path
        let path = fixture.directory.appending(path: "notes.txt")
        try Data("head\nextra\nanchor\nafter\ninserted\n".utf8).write(to: path)
        let shown = try XCTUnwrap(DiffParser.parse(patch).first)

        let reviews = try IDEHunkReview.prepare(shown, repositoryRoot: root, workspace: root, proposals: [proposal(at: path)])

        XCTAssertTrue(reviews.isEmpty)
    }

    func testDuplicateOverlappingAndCountOnlyProvenanceStayPreviewOnly() throws {
        let fixture = try TemporaryTestWorkspace()
        defer { fixture.cleanUp() }
        let root = fixture.directory.path
        let path = fixture.directory.appending(path: "notes.txt")
        try Data("head\nanchor\nafter\ninserted\n".utf8).write(to: path)
        let shown = try XCTUnwrap(DiffParser.parse(patch).first)
        let overlapping = """
            diff --git a/notes.txt b/notes.txt
            --- a/notes.txt
            +++ b/notes.txt
            @@ -3 +3 @@
            -older
            +after
            """

        let conflicts: [String?] = [patch, overlapping, nil]
        for conflictingPatch in conflicts {
            let other = IDEHunkReview.Proposal(
                threadID: UUID(), turnID: UUID(), itemID: "other", editIndex: 0,
                edit: FileEdit(path: path.path, diff: conflictingPatch, additions: 1, deletions: 1)
            )
            let reviews = try IDEHunkReview.prepare(
                shown, repositoryRoot: root, workspace: root, proposals: [proposal(at: path), other]
            )
            XCTAssertTrue(reviews.isEmpty)
        }
    }

    func testDecisionRequiresTheSameWorkspaceAndProposalIdentity() throws {
        let fixture = try TemporaryTestWorkspace()
        defer { fixture.cleanUp() }
        let root = fixture.directory.path
        let path = fixture.directory.appending(path: "notes.txt")
        let bytes = Data("head\nanchor\nafter\ninserted\n".utf8)
        try bytes.write(to: path)
        let proposal = self.proposal(at: path)
        let review = try self.review(root: root, proposals: [proposal])

        XCTAssertThrowsError(try IDEHunkReview.decide(.reject, review: review, workspace: root + "/other", proposals: [proposal]))
        XCTAssertThrowsError(try IDEHunkReview.decide(.reject, review: review, workspace: root, proposals: [self.proposal(at: path)]))
        XCTAssertEqual(try Data(contentsOf: path), bytes)
    }

    func testRepositoryPathOutsideSelectedWorkspaceCannotBeReviewed() throws {
        let fixture = try TemporaryTestWorkspace()
        defer { fixture.cleanUp() }
        let root = fixture.directory.path
        let workspace = fixture.directory.appending(path: "workspace")
        let path = fixture.directory.appending(path: "notes.txt")
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: false)
        let bytes = Data("head\nanchor\nafter\ninserted\n".utf8)
        try bytes.write(to: path)
        let shown = try XCTUnwrap(DiffParser.parse(patch).first)

        XCTAssertThrowsError(try IDEHunkReview.prepare(shown, repositoryRoot: root, workspace: workspace.path, proposals: [proposal(at: path)])) {
            XCTAssertEqual($0 as? WorkspaceFileAccess.Failure, .outsideWorkspace)
        }
        XCTAssertEqual(try Data(contentsOf: path), bytes)
    }

    private func proposal(at path: URL) -> IDEHunkReview.Proposal {
        IDEHunkReview.Proposal(
            threadID: UUID(), turnID: UUID(), itemID: "command", editIndex: 0,
            edit: FileEdit(path: path.path, diff: patch, additions: 2, deletions: 1)
        )
    }

    private func review(
        root: String, proposals: [IDEHunkReview.Proposal], state: IDEHunkReview.State = .landed
    ) throws -> IDEHunkReview.Review {
        let shown = try XCTUnwrap(DiffParser.parse(patch).first)
        let reviews = try IDEHunkReview.prepare(shown, repositoryRoot: root, workspace: root, proposals: proposals, state: state)
        return try XCTUnwrap(reviews[try XCTUnwrap(shown.hunks.first).id])
    }
}
