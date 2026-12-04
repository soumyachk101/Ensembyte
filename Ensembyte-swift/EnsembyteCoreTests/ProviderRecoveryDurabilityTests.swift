/**
 * [INPUT]: Uses the versioned thread store, AppModel, and an isolated Codex fixture.
 * [OUTPUT]: Checks the send and approval persistence boundaries and recovery from the saved turn.
 * [POS]: Exercises both independent DiskWriter instances and the runtime's provider event path.
 * [PROTOCOL]: Update this header on change, then check AGENTS.md
 */
import Foundation
import XCTest

@testable import Ensembyte

final class ProviderRecoveryDurabilityTests: XCTestCase {
    @MainActor
    func testExactInterruptionEvidenceExistsWhenProviderReceivesSend() async throws {
        let fixture = try RuntimeFixture()
        defer { fixture.cleanUp() }
        let runtime = try await fixture.makeRuntime()
        runtime.draft.text = "Start fixture"
        runtime.send()
        try await fixture.waitFor { FileManager.default.fileExists(atPath: fixture.sendSnapshot.path) }
        try Data().write(to: fixture.approvalRelease)
        try await fixture.waitFor { !runtime.approvals.isEmpty }

        let head = try fixture.readHead(fixture.sendSnapshot)
        let turn = try XCTUnwrap(head.turns.last)
        let evidence = try XCTUnwrap(turn.providerInterruption)
        let owner = try XCTUnwrap(evidence.session)
        XCTAssertEqual(turn.id, runtime.turns.last?.id)
        XCTAssertNil(turn.providerTurnID)
        XCTAssertEqual(owner.provider, .codex)
        XCTAssertEqual(owner.sessionID, "fixture-session")
        XCTAssertEqual(owner.accountID, fixture.account.id)
        XCTAssertEqual(owner.principal, ProviderAccountPrincipal(provider: .codex, subject: "fixture-principal"))
        XCTAssertEqual(owner.projectID, fixture.project.id)
        XCTAssertEqual(owner.directory, fixture.workspace.directory.resolvingSymlinksInPath().path)
        XCTAssertEqual(StdioProcess.inspect(evidence.process), .matches)
        XCTAssertTrue(evidence.approvals.isEmpty)
    }

    @MainActor
    func testFailedDurableCheckpointFencesProviderSend() async throws {
        let fixture = try RuntimeFixture()
        defer { fixture.cleanUp() }
        let runtime = try await fixture.makeRuntime()
        let lock = Storage.threadsDirectory.appending(path: ".\(runtime.threadID.uuidString).lock")
        try FileManager.default.createSymbolicLink(at: lock, withDestinationURL: fixture.sendSnapshot)
        defer { try? FileManager.default.removeItem(at: lock) }

        runtime.draft.text = "Keep this unsent"
        runtime.send()
        try await fixture.waitFor { runtime.turns.last?.status == .interrupted || FileManager.default.fileExists(atPath: fixture.sendSnapshot.path) }

        XCTAssertEqual(runtime.turns.last?.status, .interrupted)
        XCTAssertEqual(runtime.draft.text, "Keep this unsent")
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.sendSnapshot.path))
        XCTAssertTrue(runtime.approvals.isEmpty)
    }

    @MainActor
    func testResolvedApprovalDrainsDurableEvidenceAndCannotBeDeliveredTwice() async throws {
        let fixture = try RuntimeFixture()
        defer { fixture.cleanUp() }
        let runtime = try await fixture.makeRuntime()
        runtime.draft.text = "Start approval fixture"
        runtime.send()
        try await fixture.waitFor { FileManager.default.fileExists(atPath: fixture.sendSnapshot.path) }
        try Data().write(to: fixture.approvalRelease)
        try await fixture.waitFor { !runtime.approvals.isEmpty }
        let request = try XCTUnwrap(runtime.approvals.first)
        let option = try XCTUnwrap(request.options.first { $0.id == "decline" })
        let url = Storage.threadURL(runtime.threadID)
        XCTAssertEqual(try fixture.readHead(url).turns.last?.providerInterruption?.approvals.map(\.id), [request.id])

        runtime.resolve(request, option: option)
        runtime.resolve(request, option: option)
        try await fixture.waitFor {
            let head = try? fixture.readHead(url)
            return head?.turns.last?.providerInterruption?.approvals == []
                && FileManager.default.fileExists(atPath: fixture.approvalResponses.path)
        }
        XCTAssertTrue(runtime.approvals.isEmpty)
        XCTAssertEqual(try String(contentsOf: fixture.approvalResponses, encoding: .utf8), "decline\n")
    }

    @MainActor
    func testRestartAtApprovalPublicationKeepsOnlyGenericSummaryAndRecoversOnce() async throws {
        let fixture = try RuntimeFixture()
        defer { fixture.cleanUp() }
        let runtime = try await fixture.makeRuntime()
        runtime.draft.text = "Start fixture"
        runtime.send()
        try await fixture.waitFor { FileManager.default.fileExists(atPath: fixture.sendSnapshot.path) }
        runtime.enqueueFollowUp(text: "Queued follow-up", attachments: [])
        try Data().write(to: fixture.approvalRelease)
        try await fixture.waitFor { !runtime.approvals.isEmpty }

        XCTAssertEqual(runtime.approvals.first?.title, "printf fixture-command-secret")
        let url = Storage.threadURL(runtime.threadID)
        let bytes = try Data(contentsOf: url)
        let snapshot = try JSONDecoder.storage.decode(ThreadDocument.self, from: bytes)
        let turn = try XCTUnwrap(snapshot.turns.last)
        XCTAssertEqual(turn.providerTurnID, "fixture-upstream-turn")
        XCTAssertEqual(turn.providerInterruption?.approvals.map(\.id), runtime.approvals.map(\.id))
        XCTAssertEqual(turn.providerInterruption?.approvals.map(\.title), ["Command approval"])
        let persisted = String(decoding: bytes, as: UTF8.self)
        XCTAssertFalse(persisted.contains("fixture-command-secret"))
        XCTAssertFalse(persisted.contains("fixture-reason-secret"))
        XCTAssertFalse(persisted.contains("acceptForSession"))

        runtime.cancelPersistence()
        runtime.stopSession()
        try await fixture.waitFor { !runtime.isRunning }
        fixture.app.updateThread(runtime.threadID) {
            $0.providerSessionID = nil
            $0.providerAccountID = nil
            $0.providerAccountPrincipal = nil
            $0.providerInterruptions = nil
        }
        let restarted = ThreadRuntime(threadID: runtime.threadID, app: fixture.app)
        defer { restarted.cancelPersistence() }
        await restarted.ensureLoaded()
        restarted.draft.text = "Unsubmitted draft"
        XCTAssertEqual(restarted.interruptedProviderTurnID, turn.id)
        XCTAssertTrue(restarted.approvals.isEmpty)
        XCTAssertEqual(restarted.recoveredProviderApprovals(for: turn.id).map(\.title), ["Command approval"])
        try await fixture.waitFor { StdioProcess.inspect(turn.providerInterruption?.process) != .matches }

        let recovered = await restarted.recoverInterruptedProviderTurn()
        XCTAssertTrue(recovered)
        XCTAssertEqual(restarted.turns.last?.status, .completed)
        XCTAssertEqual(restarted.draft.text, "Unsubmitted draft")
        XCTAssertEqual(restarted.followUps.map(\.text), ["Queued follow-up"])
        XCTAssertTrue(restarted.approvals.isEmpty)
        restarted.cancelPersistence()

        let secondRestart = ThreadRuntime(threadID: runtime.threadID, app: fixture.app)
        defer { secondRestart.cancelPersistence() }
        await secondRestart.ensureLoaded()
        let repeated = await secondRestart.recoverInterruptedProviderTurn()
        XCTAssertFalse(repeated)
        XCTAssertEqual(secondRestart.turns.last?.status, .completed)
        XCTAssertEqual(secondRestart.followUps.map(\.text), ["Queued follow-up"])
        XCTAssertEqual(try String(contentsOf: fixture.readLog, encoding: .utf8), "read\n")
    }

    func testDelayedSnapshotsCannotReplaceEvidenceOrReopenACompletedTurn() async throws {
        let workspace = try TemporaryTestWorkspace()
        defer { workspace.cleanUp() }
        let writer = DiskWriter(threadsDirectory: workspace.directory)
        let delayedWriter = DiskWriter(threadsDirectory: workspace.directory)
        let threadID = UUID()
        let writerID = UUID()
        let accountID = UUID()
        let intent = try XCTUnwrap(ContinuationHandoffIntent(sourceThreadID: UUID(), sourceCheckpointID: UUID(),
            destinationThreadID: threadID, destinationAccountID: accountID, destinationProvider: .codex,
            draftText: "Approved unsent draft"))
        let prepared = await writer.prepareHandoffDestination(intent)
        XCTAssertTrue(prepared)
        let headURL = workspace.directory.appending(path: "\(threadID.uuidString).json")
        var head = ThreadDocument(threadID: threadID)
        let now = Date(timeIntervalSince1970: 1_750_000_000)
        var turn = TurnRecord(index: 0, startedAt: now)
        head.turns = [turn]
        head.saveRevision = .init(writerID: writerID, sequence: 1)
        let stale = ThreadSave(head: head, dirtyTurns: [:])
        XCTAssertTrue(writer.writeThreadSynchronously(stale))

        turn.providerTurnID = "fixture-upstream-turn"
        turn.providerInterruption = ProviderInterruption(approvals: [.init(id: "fixture-approval", kind: .command)])
        head.turns = [turn]
        head.followUps = [.init(text: "Queued follow-up", attachments: [], createdAt: now)]
        head.saveRevision = .init(writerID: writerID, sequence: 2)
        let approval = ThreadSave(head: head, dirtyTurns: [:])
        XCTAssertTrue(writer.writeThreadSynchronously(approval))
        XCTAssertFalse(delayedWriter.writeThreadSynchronously(stale))
        var unversioned = stale
        unversioned.head.saveRevision = nil
        XCTAssertFalse(delayedWriter.writeThreadSynchronously(unversioned))
        let stored = try JSONDecoder.storage.decode(ThreadDocument.self, from: Data(contentsOf: headURL))
        XCTAssertEqual(stored.turns, [turn])
        XCTAssertEqual(stored.handoffDraft, intent)
        XCTAssertEqual(stored.followUps, head.followUps)

        var competing = approval
        competing.head.saveRevision = .init(writerID: UUID(), sequence: 1_000)
        competing.baseRevision = stale.head.saveRevision
        XCTAssertFalse(delayedWriter.writeThreadSynchronously(competing))

        turn.status = .completed
        head.turns = []
        head.turnIndex = [.init(id: turn.id, revision: 1)]
        head.saveRevision = .init(writerID: UUID(), sequence: 1)
        let recovered = ThreadSave(head: head, dirtyTurns: [turn.id: StoredTurn(turn: turn, items: [], itemPositions: [:])],
                                   baseRevision: approval.head.saveRevision)
        XCTAssertTrue(writer.writeThreadSynchronously(recovered))
        XCTAssertFalse(delayedWriter.writeThreadSynchronously(approval))

        let finalHead = try JSONDecoder.storage.decode(ThreadDocument.self, from: Data(contentsOf: headURL))
        let turns = Storage.readTurns(threadID, from: workspace.directory.appending(path: "\(threadID.uuidString).turns"),
                                      references: try XCTUnwrap(finalHead.turnIndex))
        XCTAssertEqual(turns.document.turns, [turn])
        XCTAssertEqual(finalHead.handoffDraft, intent)
        XCTAssertEqual(finalHead.followUps, head.followUps)
    }

    func testLegacyApprovalReadsAndNewSummaryUsesOnlyIdentityAndGenericTitle() throws {
        let legacy = Data(#"{"threadID":"00000000-0000-0000-0000-000000000001","turns":[{"id":"00000000-0000-0000-0000-000000000002","providerTurnID":"legacy-upstream"}]}"#.utf8)
        let document = try JSONDecoder.storage.decode(ThreadDocument.self, from: legacy)
        XCTAssertNil(document.saveRevision)
        XCTAssertNil(document.turns.last?.providerInterruption)
        XCTAssertEqual(document.turns.last?.providerTurnID, "legacy-upstream")

        let oldApproval = try JSONDecoder.storage.decode(SavedProviderApproval.self,
            from: Data(#"{"id":"old","title":"Old saved title"}"#.utf8))
        XCTAssertEqual(oldApproval.title, "Old saved title")
        XCTAssertEqual(oldApproval.safeForTurn.title, "Provider approval")
        let cases: [(ApprovalRequest.Kind, String)] = [
            (.command, "Command approval"), (.fileChange, "File change approval"), (.tool, "Tool approval"),
            (.permissions, "Permissions approval"), (.plan, "Plan approval")
        ]
        for (kind, title) in cases {
            let approval = SavedProviderApproval(id: "fixture", kind: kind)
            let data = try JSONEncoder.storage.encode(approval)
            let encoded = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: String])
            XCTAssertEqual(encoded, ["id": "fixture", "title": title])
        }
    }

    @MainActor
    private final class RuntimeFixture {
        let workspace: TemporaryTestWorkspace
        let app: AppModel
        let project: Project
        let account: ProviderAccount
        private let previousAccount: UUID?
        private let previousBinary: String
        private let previousProject: UUID?

        var sendSnapshot: URL { workspace.directory.appending(path: "fixture-send-head") }
        var approvalRelease: URL { workspace.directory.appending(path: "fixture-release-approval") }
        var approvalResponses: URL { workspace.directory.appending(path: "fixture-approval-responses") }
        var readLog: URL { workspace.directory.appending(path: "fixture-read-log") }

        init() throws {
            let environment = ProcessInfo.processInfo.environment
            guard EnsembyteApp.isUnitTestHost, let home = environment["CFFIXED_USER_HOME"],
                  environment["HOME"] == home,
                  FileManager.default.homeDirectoryForCurrentUser.resolvingSymlinksInPath().path
                    == URL(fileURLWithPath: home).resolvingSymlinksInPath().path else {
                throw XCTSkip("Recovery fixtures require the isolated Swift test home.")
            }
            workspace = try TemporaryTestWorkspace()
            let executable = try workspace.writeCLI(Self.cli)
            if !FileManager.default.fileExists(atPath: Storage.libraryURL.path) {
                try LibraryStore(root: Storage.root).save(Library())
            }
            app = AppModel()
            previousAccount = app.providers.accounts.activeAccount(for: .codex)?.id
            previousBinary = app.settings.binaryPath(for: .codex)
            previousProject = app.settings.lastProjectID
            let emptyHome = workspace.directory.appending(path: "empty-account-home").path
            account = try XCTUnwrap(app.providers.accounts.addAccount(.codex, environment: ["CODEX_HOME": emptyHome]))
            project = app.addProject(at: workspace.directory)
            app.settings.setBinaryPath(executable.path, for: .codex)
            app.providers.accounts.select(account.id)
        }

        func makeRuntime() async throws -> ThreadRuntime {
            let thread = try XCTUnwrap(app.newThread(in: project, workspace: .local))
            app.updateThread(thread.id) {
                $0.provider = .codex
                $0.model = "fixture-model"
                $0.hydraEnabled = false
                $0.hasCustomTitle = true
            }
            let home = URL(fileURLWithPath: try XCTUnwrap(account.home))
            try Data((Storage.threadURL(thread.id).path + "\n").utf8).write(to: home.appending(path: ".fixture-thread-head"))
            let runtime = app.runtime(for: thread.id)
            await runtime.ensureLoaded()
            return runtime
        }

        func readHead(_ url: URL) throws -> ThreadDocument {
            try JSONDecoder.storage.decode(ThreadDocument.self, from: Data(contentsOf: url))
        }

        func waitFor(_ predicate: () -> Bool) async throws {
            let deadline = ContinuousClock.now.advanced(by: .seconds(5))
            while !predicate() {
                guard ContinuousClock.now < deadline else {
                    XCTFail("The recovery boundary did not occur.")
                    throw CocoaError(.fileReadUnknown)
                }
                try await Task.sleep(for: .milliseconds(10))
            }
        }

        func cleanUp() {
            app.removeProject(project)
            if let previousAccount { app.providers.accounts.select(previousAccount) }
            app.providers.accounts.remove(account.id)
            app.settings.setBinaryPath(previousBinary, for: .codex)
            app.settings.lastProjectID = previousProject
            workspace.cleanUp()
        }

        private static let cli = #"""
        #!/bin/sh
        if [ "$1" = login ] && [ "$2" = status ]; then printf 'Logged in\n'; exit 0; fi
        [ "$1" = app-server ] || exit 2
        while IFS= read -r request; do
            sends_approval=false
            case "$request" in
                *'"method":"initialize"'*) result='{}' ;;
                *'"method":"initialized"'*) continue ;;
                *'"method":"account/read"'*)
                    result='{"account":{"type":"chatgpt"},"userId":"fixture-principal"}' ;;
                *'"method":"thread/start"'*|*'"method":"thread/resume"'*)
                    result='{"thread":{"id":"fixture-session"}}' ;;
                *'"method":"thread/read"'*)
                    printf 'read\n' >> "$PWD/fixture-read-log"
                    result=$(printf '{"thread":{"id":"fixture-session","cwd":"%s","turns":[{"id":"fixture-upstream-turn","status":"completed","items":[{"type":"agentMessage","text":"Recovered fixture result"}]}]}}' "$PWD") ;;
                *'"id":"fixture-approval"'*'"decision":"decline"'*|*'"decision":"decline"'*'"id":"fixture-approval"'*)
                    printf 'decline\n' >> "$PWD/fixture-approval-responses"
                    continue ;;
                *'"method":"turn/start"'*)
                    IFS= read -r head < "${CODEX_HOME:?}/.fixture-thread-head" || exit 3
                    /bin/cp "$head" "$PWD/fixture-send-head" || : > "$PWD/fixture-send-head"
                    result='{"turn":{"id":"fixture-upstream-turn"}}'
                    sends_approval=true ;;
                *) exit 4 ;;
            esac
            request_id=$(printf '%s\n' "$request" | /usr/bin/sed -nE 's/.*"id":([[:digit:]]+)[,}].*/\1/p')
            [ -n "$request_id" ] || exit 5
            printf '{"id":%s,"result":%s}\n' "$request_id" "$result"
            if [ "$sends_approval" = true ]; then
                attempt=0
                while [ "$attempt" -lt 250 ]; do
                    attempt=$((attempt + 1))
                    [ -f "$PWD/fixture-release-approval" ] && break
                    /bin/sleep 0.02
                done
                [ -f "$PWD/fixture-release-approval" ] || exit 6
                printf '%s\n' '{"method":"turn/started","params":{"threadId":"fixture-session","turn":{"id":"fixture-upstream-turn"}}}'
                printf '%s\n' '{"id":"fixture-approval","method":"item/commandExecution/requestApproval","params":{"threadId":"fixture-session","turnId":"fixture-upstream-turn","command":"printf fixture-command-secret","reason":"fixture-reason-secret","availableDecisions":["acceptForSession","decline"]}}'
            fi
        done
        """#
    }
}
