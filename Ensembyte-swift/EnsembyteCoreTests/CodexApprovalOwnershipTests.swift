/**
 * [INPUT]: Uses the Codex session adapter and a local synthetic app-server.
 * [OUTPUT]: Covers upstream ownership and response delivery for live approvals.
 * [POS]: Exercises the adapter across JSON-RPC turn and request boundaries.
 * [PROTOCOL]: Update this header on change, then check AGENTS.md
 */
import XCTest
@testable import Ensembyte

@MainActor
final class CodexApprovalOwnershipTests: XCTestCase {
    func testAdmitsOnlyApprovalsForTheActiveThreadAndTurn() async throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        try await fixture.startTurn("first turn")
        _ = try await fixture.session.voiceRequest("fixture/mixed", seconds: 5)

        XCTAssertEqual(fixture.approvals.map(\.toolItemID), ["101", "102", "103"])
        let expectedOptions = ["accept", "acceptForSession", "turn"]
        for (request, option) in zip(fixture.approvals, expectedOptions) {
            let delivered = await fixture.resolve(request, option: option)
            XCTAssertTrue(delivered)
        }

        let responses = try await fixture.responses()
        XCTAssertEqual(responses[101]?["decision"]?.string, "accept")
        XCTAssertEqual(responses[102]?["decision"]?.string, "acceptForSession")
        XCTAssertEqual(responses[103]?["permissions"]?["network"]?["enabled"]?.bool, true)
        XCTAssertEqual(responses[103]?["scope"]?.string, "turn")
        XCTAssertEqual(responses[104]?["decision"]?.string, "decline")
        XCTAssertEqual(responses[105]?["decision"]?.string, "decline")
        XCTAssertEqual(responses[106]?["permissions"]?.object, [:])
    }

    func testTurnCompletionRetiresPendingApprovalAndRejectsDelayedPriorTurnRequests() async throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        try await fixture.startTurn("first turn")
        _ = try await fixture.session.voiceRequest("fixture/old", seconds: 5)
        let previous = try XCTUnwrap(fixture.approvals.first)
        _ = try await fixture.session.voiceRequest("fixture/finishFirst", seconds: 5)

        try await fixture.send("second turn")
        _ = try await fixture.session.voiceRequest("fixture/next", seconds: 5)
        XCTAssertEqual(fixture.approvals.map(\.toolItemID), ["111", "111"])
        let current = try XCTUnwrap(fixture.approvals.last)
        XCTAssertNotEqual(current.id, previous.id)

        let oldDelivered = await fixture.resolve(previous, option: "accept")
        XCTAssertFalse(oldDelivered)
        let beforeCurrentDecision = try await fixture.responses()
        XCTAssertNil(beforeCurrentDecision[111])
        XCTAssertEqual(beforeCurrentDecision[112]?["decision"]?.string, "decline")

        let currentDelivered = await fixture.resolve(current, option: "accept")
        XCTAssertTrue(currentDelivered)
        let responses = try await fixture.responses()
        XCTAssertEqual(responses[111]?["decision"]?.string, "accept")
    }

    func testOnlyScopedTurnStartCanEstablishOwnershipBeforeStartReply() async throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        try await fixture.startTurn("startup ordering")
        XCTAssertEqual(fixture.activity, ["started:turn-1", "approval:122"])

        let approval = try XCTUnwrap(fixture.approvals.first)
        let delivered = await fixture.resolve(approval, option: "accept")
        XCTAssertTrue(delivered)
        let responses = try await fixture.responses()
        XCTAssertEqual(responses[121]?["decision"]?.string, "decline")
        XCTAssertEqual(responses[122]?["decision"]?.string, "accept")
    }

    @MainActor
    private final class Fixture {
        let workspace: TemporaryTestWorkspace
        let session: CodexSession
        private(set) var approvals: [ApprovalRequest] = []
        private(set) var activity: [String] = []

        init() throws {
            let workspace = try TemporaryTestWorkspace()
            do {
                let executable = try workspace.writeCLI(Self.cli)
                session = CodexSession(configuration: SessionConfiguration(
                    provider: .codex, executable: executable, workingDirectory: workspace.directory,
                    environment: workspace.environment, resumeID: nil, resumeAt: nil, model: nil, effort: nil,
                    runtimeMode: .supervised, interactionMode: .build, apiKey: nil, hydra: nil, antiSlopEnabled: false
                ))
            } catch {
                workspace.cleanUp()
                throw error
            }
            self.workspace = workspace
            session.onEvent = { [weak self] event in
                switch event {
                case .turnStarted(let id): self?.activity.append("started:\(id ?? "")")
                case .approval(let request):
                    self?.approvals.append(request)
                    self?.activity.append("approval:\(request.toolItemID ?? "")")
                default: break
                }
            }
        }

        func startTurn(_ text: String) async throws {
            let thread = try await session.start()
            XCTAssertEqual(thread, "fixture-thread")
            try await send(text)
        }

        func send(_ text: String) async throws {
            try await session.send(TurnInput(
                text: text, images: [], model: nil, effort: nil,
                runtimeMode: .supervised, interactionMode: .build, command: nil
            ))
        }

        func resolve(_ approval: ApprovalRequest, option: String) async -> Bool {
            await withCheckedContinuation { continuation in
                session.resolveApproval(approval.id, optionID: option) { continuation.resume(returning: $0) }
            }
        }

        func responses() async throws -> [Int: JSONValue] {
            let reply = try await session.voiceRequest("fixture/responses", seconds: 5)
            var results: [Int: JSONValue] = [:]
            for response in try XCTUnwrap(reply["responses"]?.array) {
                results[try XCTUnwrap(response["id"]?.int)] = response["result"]
            }
            return results
        }

        func close() {
            session.stop()
            workspace.cleanUp()
        }

        private static let cli = #"""
        #!/bin/sh
        [ "$1" = app-server ] || exit 2
        begin_turn() {
            printf '{"method":"turn/started","params":{"threadId":"fixture-thread","turn":{"id":"%s"}}}\n' "$1"
        }
        approval() {
            printf '{"id":%s,"method":"item/%s/requestApproval","params":{"itemId":"%s"%s}}\n' "$1" "$2" "$1" "$3"
        }
        current=',"threadId":"fixture-thread","turnId":"turn-1"'
        responses=''
        while IFS= read -r request; do
            case "$request" in
                *'"method":"initialized"'*) continue ;;
                *'"method":"initialize"'*) result='{}' ;;
                *'"method":"thread/start"'*) result='{"thread":{"id":"fixture-thread"}}' ;;
                *'"method":"turn/start"'*)
                    case "$request" in
                        *'"text":"startup ordering"'*)
                            printf '%s\n' '{"method":"turn/started","params":{"turn":{"id":"unscoped-turn"}}}'
                            approval 121 commandExecution ',"threadId":"fixture-thread","turnId":"unscoped-turn"'
                            begin_turn turn-1
                            approval 122 commandExecution "$current" ;;
                        *'"text":"second turn"'*) ;;
                        *) begin_turn turn-1 ;;
                    esac
                    case "$request" in
                        *'"text":"second turn"'*) result='{"turn":{"id":"turn-2"}}' ;;
                        *) result='{"turn":{"id":"turn-1"}}' ;;
                    esac ;;
                *'"method":"fixture/mixed"'*)
                    approval 101 commandExecution "$current"
                    approval 102 fileChange "$current"
                    approval 103 permissions "$current"',"permissions":{"network":{"enabled":true}}'
                    approval 104 commandExecution ',"threadId":"foreign-thread","turnId":"turn-1"'
                    approval 105 fileChange ',"turnId":"turn-1"'
                    approval 106 permissions ',"threadId":"fixture-thread","turnId":null'
                    result='{}' ;;
                *'"method":"fixture/old"'*) approval 111 commandExecution "$current"; result='{}' ;;
                *'"method":"fixture/finishFirst"'*)
                    printf '%s\n' '{"method":"turn/completed","params":{"threadId":"fixture-thread","turn":{"id":"turn-1","status":"completed"}}}'
                    result='{}' ;;
                *'"method":"fixture/next"'*)
                    approval 112 commandExecution "$current"
                    approval 111 commandExecution ',"threadId":"fixture-thread","turnId":"turn-2"'
                    result='{}' ;;
                *'"method":"fixture/responses"'*) result="{\"responses\":[$responses]}" ;;
                *'"result":'*|*'"error":'*) responses="${responses}${responses:+,}$request"; continue ;;
                *) exit 3 ;;
            esac
            id=$(printf '%s\n' "$request" | /usr/bin/sed -nE 's/.*"id":([[:digit:]]+)[,}].*/\1/p')
            [ -n "$id" ] || exit 4
            printf '{"id":%s,"result":%s}\n' "$id" "$result"
        done
        """#
    }
}
