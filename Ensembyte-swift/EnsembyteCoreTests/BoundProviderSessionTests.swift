/**
 * [INPUT]: Uses ChatThread, ThreadRuntime, ProviderAccountStore, ACP, and synthetic CLI fixtures.
 * [OUTPUT]: Exercises persisted account ownership, legacy account selection, and exact session resume.
 * [POS]: Covers library decoding and provider startup without live credentials or network access.
 * [PROTOCOL]: Update this header on change, then check AGENTS.md
 */
import Foundation
import XCTest

@testable import Ensembyte

final class BoundProviderSessionTests: XCTestCase {
    func testLegacyThreadDecodesWithoutAccountOwnership() throws {
        let data = Data("""
            {"id":"00000000-0000-0000-0000-000000000001",
             "projectID":"00000000-0000-0000-0000-000000000002",
             "providerSessionID":"fixture-existing"}
            """.utf8)
        var thread = try JSONDecoder().decode(ChatThread.self, from: data)
        XCTAssertEqual(thread.providerSessionID, "fixture-existing")
        XCTAssertNil(thread.providerAccountID)

        let owner = UUID()
        thread.providerAccountID = owner
        let encoded = try JSONEncoder().encode(thread)
        XCTAssertEqual(try JSONDecoder().decode(ChatThread.self, from: encoded).providerAccountID, owner)
    }

    @MainActor
    func testDefaultAccountIdentitySurvivesStoreRecreationAndPreservesStoredIDs() throws {
        let workspace = try TemporaryTestWorkspace()
        defer { workspace.cleanUp() }
        let url = workspace.directory.appending(path: "accounts.json")
        let first = ProviderAccountStore(url: url)
        let reloaded = ProviderAccountStore(url: url)
        for provider in ProviderKind.allCases where provider.supportsAccounts {
            let defaultID = try XCTUnwrap(first.activeAccount(for: provider)?.id)
            XCTAssertEqual(reloaded.activeAccount(for: provider)?.id, defaultID)
        }

        var book = ProviderAccountBook()
        let stored = ProviderAccount(provider: .codex, home: nil)
        book.accounts = [stored]
        try JSONEncoder().encode(book).write(to: url)
        XCTAssertEqual(ProviderAccountStore(url: url).activeAccount(for: .codex)?.id, stored.id)
    }

    @MainActor
    func testLegacyResumeUsesOnlyTheSoleDefaultAccount() throws {
        let workspace = try TemporaryTestWorkspace()
        defer { workspace.cleanUp() }
        let url = workspace.directory.appending(path: "accounts.json")
        let store = ProviderAccountStore(url: url)
        let defaultID = try XCTUnwrap(store.activeAccount(for: .codex)?.id)
        XCTAssertEqual(
            try store.accountForSession(.codex, boundAccountID: nil, resuming: true)?.id,
            defaultID
        )
        XCTAssertNil(try store.accountForSession(.copilot, boundAccountID: nil, resuming: true))

        var book = ProviderAccountBook()
        book.accounts = store.book.accounts + [ProviderAccount(provider: .codex, home: workspace.directory.path)]
        try JSONEncoder().encode(book).write(to: url)
        let multiple = ProviderAccountStore(url: url)
        XCTAssertThrowsError(try multiple.accountForSession(.codex, boundAccountID: nil, resuming: true)) {
            XCTAssertTrue($0.localizedDescription.contains("Confirm"))
        }
    }

    @MainActor
    func testFirstLaunchBindsAccountAndStrictReopenKeepsIt() async throws {
        let fixture = try RuntimeFixture()
        defer { fixture.cleanUp() }

        let original = try await fixture.runtime.codexSessionForVoice()
        XCTAssertEqual(fixture.thread?.providerAccountID, fixture.owner.id)
        XCTAssertEqual(original.voiceThreadID, "fixture-original")
        fixture.persistSessionID("fixture-original")
        fixture.store.select(fixture.replacement.id)
        await original.stopAndWait(timeout: 2)

        let session = try await fixture.runtime.resumeBoundSession(directory: fixture.project.path)
        let reopened = try XCTUnwrap(session as? CodexSession)
        XCTAssertFalse(reopened === original)
        XCTAssertEqual(reopened.voiceThreadID, "fixture-original")
        XCTAssertEqual(fixture.thread?.providerAccountID, fixture.owner.id)
        let response = try await reopened.voiceRequest("fixture/owner", seconds: 5)
        XCTAssertEqual(response["owner"]?.string, "owner")
    }

    @MainActor
    func testRemovedOrSignedOutOwnerBlocksResume() async throws {
        let fixture = try RuntimeFixture()
        defer { fixture.cleanUp() }

        let original = try await fixture.runtime.codexSessionForVoice()
        fixture.persistSessionID("fixture-original")
        fixture.store.select(fixture.replacement.id)
        fixture.app.providers.accountStates[fixture.owner.id] = ProviderAccountState(auth: .signedOut)
        do {
            _ = try await fixture.resume()
            XCTFail("A signed-out owner must block even reuse of a running session.")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("Sign in"))
        }

        await original.stopAndWait(timeout: 2)
        fixture.store.remove(fixture.owner.id)
        do {
            _ = try await fixture.resume()
            XCTFail("A removed owner must block reopen.")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("removed"))
        }
        XCTAssertEqual(fixture.thread?.providerAccountID, fixture.owner.id)
        XCTAssertEqual(fixture.thread?.providerSessionID, "fixture-original")
    }

    @MainActor
    func testRuntimeStrictResumeRequiresAndPreservesAnExactSessionID() async throws {
        let fixture = try RuntimeFixture()
        defer { fixture.cleanUp() }

        let original = try await fixture.runtime.codexSessionForVoice()
        do {
            _ = try await fixture.resume()
            XCTFail("Strict resume requires a persisted upstream ID.")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("original"))
        }

        fixture.persistSessionID("fixture-returns-fresh")
        await original.stopAndWait(timeout: 2)
        do {
            _ = try await fixture.resume()
            XCTFail("Strict resume must reject a different upstream ID.")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("original"))
        }
        XCTAssertEqual(fixture.thread?.providerSessionID, "fixture-returns-fresh")
        XCTAssertEqual(fixture.thread?.providerAccountID, fixture.owner.id)
    }

    @MainActor
    func testACPStrictLoadNeverStartsANewSession() async throws {
        let workspace = try TemporaryTestWorkspace()
        defer { workspace.cleanUp() }
        let executable = try workspace.writeCLI(Self.acpCLI)
        let newSessionMarker = workspace.directory.appending(path: "fixture-new")

        for mode in ["unsupported", "refused", "different", "matched"] {
            let session = ACPSession(configuration: SessionConfiguration(
                provider: .grok,
                executable: executable,
                workingDirectory: workspace.directory,
                environment: workspace.environment.merging(["FIXTURE_MODE": mode]) { _, value in value },
                resumeID: "fixture-original",
                runtimeMode: .supervised,
                interactionMode: .build,
                allowNewSession: false
            ))
            defer { session.stop() }
            do {
                let id = try await session.start()
                XCTAssertEqual(mode, "matched")
                XCTAssertEqual(id, "fixture-original")
            } catch {
                XCTAssertNotEqual(mode, "matched", error.localizedDescription)
            }
            XCTAssertFalse(FileManager.default.fileExists(atPath: newSessionMarker.path))
        }
    }

    private static let acpCLI = #"""
    #!/bin/sh
    while IFS= read -r request; do
        request_id=$(printf '%s\n' "$request" | /usr/bin/sed -nE 's/.*"id":([[:digit:]]+)[,}].*/\1/p')
        [ -n "$request_id" ] || continue
        case "$request" in
            *'"method":"initialize"'*)
                case "$FIXTURE_MODE" in
                    unsupported) payload='"result":{"protocolVersion":1}' ;;
                    *) payload='"result":{"protocolVersion":1,"agentCapabilities":{"loadSession":true}}' ;;
                esac ;;
            *'"method":"session/load"'*)
                case "$FIXTURE_MODE" in
                    refused) payload='"error":{"code":-32000,"message":"Fixture refused load"}' ;;
                    different) payload='"result":{"sessionId":"fixture-fresh"}' ;;
                    matched) payload='"result":{}' ;;
                    *) exit 2 ;;
                esac ;;
            *'"method":"session/new"'*)
                : > fixture-new
                payload='"result":{"sessionId":"fixture-fresh"}' ;;
            *) exit 3 ;;
        esac
        printf '{"jsonrpc":"2.0","id":%s,%s}\n' "$request_id" "$payload"
    done
    """#

    @MainActor
    private final class RuntimeFixture {
        let workspace: TemporaryTestWorkspace
        let app: AppModel
        let project: Project
        let owner: ProviderAccount
        let replacement: ProviderAccount
        let runtime: ThreadRuntime
        let previousAccountID: UUID?
        let previousBinaryPath: String
        let previousProjectID: UUID?

        var store: ProviderAccountStore { app.providers.accounts }
        var thread: ChatThread? { app.thread(runtime.threadID) }

        init() throws {
            let environment = ProcessInfo.processInfo.environment
            guard EnsembyteApp.isUnitTestHost, let home = environment["CFFIXED_USER_HOME"],
                  environment["HOME"] == home,
                  FileManager.default.homeDirectoryForCurrentUser.resolvingSymlinksInPath().path
                    == URL(fileURLWithPath: home).resolvingSymlinksInPath().path else {
                throw XCTSkip("Account tests require the isolated Swift test home.")
            }

            let workspace = try TemporaryTestWorkspace()
            let app = AppModel()
            let store = app.providers.accounts
            let previousAccountID = store.activeAccount(for: .codex)?.id
            let previousBinaryPath = app.settings.binaryPath(for: .codex)
            let previousProjectID = app.settings.lastProjectID
            var accounts: [ProviderAccount] = []
            let project = app.addProject(at: workspace.directory)
            do {
                let executable = try workspace.writeCLI(Self.cli)
                for marker in ["owner", "replacement"] {
                    let account = try XCTUnwrap(store.addAccount(.codex, environment: ["CODEX_HOME": workspace.directory.appending(path: "empty").path]))
                    accounts.append(account)
                    let accountHome = try XCTUnwrap(account.home)
                    try Data("\(marker)\n".utf8).write(to: URL(fileURLWithPath: accountHome).appending(path: ".fixture-owner"))
                }
                let thread = try XCTUnwrap(app.newThread(in: project, workspace: .local))
                app.updateThread(thread.id) {
                    $0.provider = .codex
                    $0.model = "fixture-model"
                    $0.hydraEnabled = false
                }
                store.select(accounts[0].id)
                app.settings.setBinaryPath(executable.path, for: .codex)
                self.workspace = workspace
                self.app = app
                self.project = project
                self.owner = accounts[0]
                self.replacement = accounts[1]
                self.runtime = app.runtime(for: thread.id)
                self.previousAccountID = previousAccountID
                self.previousBinaryPath = previousBinaryPath
                self.previousProjectID = previousProjectID
            } catch {
                for account in accounts { store.remove(account.id) }
                app.removeProject(project)
                app.settings.lastProjectID = previousProjectID
                workspace.cleanUp()
                throw error
            }
        }

        func persistSessionID(_ id: String) {
            // The fixture has no turns. Supply the ID that the first send would persist.
            app.updateThread(runtime.threadID) { $0.providerSessionID = id }
        }

        func resume() async throws -> CodexSession {
            let session = try await runtime.ensureSession(directory: project.path, allowNewSession: false)
            return try XCTUnwrap(session as? CodexSession)
        }

        func cleanUp() {
            runtime.stopSession()
            app.removeProject(project)
            if let previousAccountID { store.select(previousAccountID) }
            store.remove(owner.id)
            store.remove(replacement.id)
            app.settings.setBinaryPath(previousBinaryPath, for: .codex)
            app.settings.lastProjectID = previousProjectID
            workspace.cleanUp()
        }

        private static let cli = #"""
        #!/bin/sh
        [ "$1" = app-server ] || exit 2
        IFS= read -r account < "${CODEX_HOME:?}/.fixture-owner" || exit 3
        while IFS= read -r request; do
            case "$request" in
                *'"method":"initialize"'*) result='{}' ;;
                *'"method":"initialized"'*) continue ;;
                *'"method":"thread/start"'*) result='{"thread":{"id":"fixture-original"}}' ;;
                *'"method":"thread/resume"'*)
                    case "$request" in
                        *'"threadId":"fixture-returns-fresh"'*) result='{"thread":{"id":"fixture-fresh"}}' ;;
                        *) result='{"thread":{"id":"fixture-original"}}' ;;
                    esac ;;
                *'"method":"fixture/owner"'*) result=$(printf '{"owner":"%s"}' "$account") ;;
                *'"method":"account/read"'*) result=$(printf '{"account":{"type":"chatgpt"},"userId":"fixture-%s"}' "$account") ;;
                *) exit 4 ;;
            esac
            request_id=$(printf '%s\n' "$request" | /usr/bin/sed -nE 's/.*"id":([[:digit:]]+)[,}].*/\1/p')
            [ -n "$request_id" ] || exit 5
            printf '{"id":%s,"result":%s}\n' "$request_id" "$result"
        done
        """#
    }
}
