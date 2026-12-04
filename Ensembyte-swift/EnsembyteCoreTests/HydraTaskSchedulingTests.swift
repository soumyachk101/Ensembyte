/**
 * [INPUT]: Uses HydraPrompts, HydraDelegation and HydraDelegationStreamParser from Ensembyte.
 * [OUTPUT]: Provides XCTest cases for the delegation wire format and graph admission.
 * [POS]: Exercises the parser boundary that supplies delegation batches to ThreadRuntime.
 * [PROTOCOL]: Update this header on change, then check AGENTS.md
 */

import Foundation
import XCTest
@testable import Ensembyte

final class HydraTaskSchedulingTests: XCTestCase {
    func testLegacyBareDelegationKeepsRoutingAliases() throws {
        let text = reply("""
            {"title":"Audit parser","instructions":"Read the parser","head":"Zola","repo":"Example","role":"quick"}
            """)

        let delegations = try XCTUnwrap(HydraPrompts.delegations(in: text))

        XCTAssertEqual(delegations.count, 1)
        let delegation = try XCTUnwrap(delegations.first)
        XCTAssertEqual(delegation.task, "Audit parser")
        XCTAssertEqual(delegation.prompt, "Read the parser")
        XCTAssertEqual(delegation.name, "Zola")
        XCTAssertEqual(delegation.project, "Example")
        XCTAssertEqual(delegation.profile, "quick")
    }

    func testLegacyArrayStreamsEntriesInDeclarationOrder() throws {
        let turnID = try XCTUnwrap(UUID(uuidString: "00000000-0000-0000-0000-000000000063"))
        let parser = HydraDelegationStreamParser(turnID: turnID, entryID: "legacy-reply")
        let first = "```hydra\n["
        let second = #"{"task":"First","prompt":"Read files"},"#
        let third = "{\"task\":\"Second\"}]\n```"

        parser.ingest(first + second)

        XCTAssertFalse(parser.isComplete)
        XCTAssertEqual(parser.delegations.map(\.task), ["First"])

        parser.ingest(third)

        XCTAssertTrue(parser.isComplete)
        XCTAssertEqual(parser.delegations.map(\.task), ["First", "Second"])
        XCTAssertEqual(parser.delegations.map(\.prompt), ["Read files", "Second"])
        XCTAssertEqual(parser.delegations, try XCTUnwrap(HydraPrompts.delegations(in: first + second + third)))
    }

    func testLegacyEmptyArrayRequestsNoHeads() throws {
        let delegations = try XCTUnwrap(HydraPrompts.delegations(in: reply("[]")))

        XCTAssertTrue(delegations.isEmpty)
    }

    func testLegacyRetainsValidEntriesAndIgnoresUnusableEntries() throws {
        let text = reply(#"[null,{"task":"First"},{},{"task":"Second"}]"#)
        let delegations = try XCTUnwrap(HydraPrompts.delegations(in: text))

        XCTAssertEqual(delegations.map(\.task), ["First", "Second"])
    }

    func testGraphFenceCannotStreamHeadsEvenWhenAnEntryHasNoID() {
        let stream = HydraDelegationStreamParser(turnID: UUID(), entryID: "graph-reply")
        stream.ingest("```hydra-")
        stream.ingest("graph\n[" + #"{"task":"Invalid graph entry"},"#)
        stream.ingest("{\"id\":\"later\",\"task\":\"Later\"}]\n```")

        XCTAssertTrue(stream.delegations.isEmpty)
        XCTAssertNil(HydraPrompts.delegations(in: graphReply(
            #"[{"task":"Invalid graph entry"},{"id":"later","task":"Later"}]"#
        )))
    }

    func testLegacyFenceNeverAdmitsGraphEntries() throws {
        let text = reply(#"[{"task":"First"},{"id":"graph","task":"Do not dispatch"}]"#)
        let parser = HydraDelegationStreamParser(turnID: UUID(), entryID: "legacy-reply")
        parser.ingest(text)

        XCTAssertEqual(parser.delegations.map(\.task), ["First"])
        XCTAssertEqual(try XCTUnwrap(HydraPrompts.delegations(in: text)).map(\.task), ["First"])
    }

    func testExplicitTaskIDsStayDistinctAcrossParsesAndPositions() throws {
        let prepare = #"{"id":"prepare","task":"Read files"}"#
        let review = #"{"id":"review","task":"Read files"}"#
        let first = try XCTUnwrap(HydraPrompts.delegations(in: graphReply("[\(prepare),\(review)]")))
        let reversed = try XCTUnwrap(HydraPrompts.delegations(in: graphReply("[\(review),\(prepare)]")))
        let prepareTask = try XCTUnwrap(first.first)
        let reviewTask = try XCTUnwrap(first.last)

        XCTAssertEqual(first.count, 2)
        XCTAssertNotEqual(prepareTask, reviewTask)
        XCTAssertEqual(Array(first.reversed()), reversed)
    }

    func testForwardDependencyReferenceSurvivesParsing() throws {
        func graph(dependency: String) -> String {
            graphReply("""
                [
                  {"id":"verify","task":"Verify files","dependsOn":["\(dependency)"]},
                  {"id":"prepare","task":"Read files"},
                  {"id":"alternate","task":"Read files"}
                ]
                """)
        }

        let prepareGraph = try XCTUnwrap(HydraPrompts.delegations(in: graph(dependency: "prepare")))
        let alternateGraph = try XCTUnwrap(HydraPrompts.delegations(in: graph(dependency: "alternate")))
        let repeatedGraph = try XCTUnwrap(HydraPrompts.delegations(in: graph(dependency: "prepare")))
        let verifyAfterPrepare = try XCTUnwrap(prepareGraph.first)
        let verifyAfterAlternate = try XCTUnwrap(alternateGraph.first)

        XCTAssertEqual(prepareGraph.count, 3)
        XCTAssertEqual(prepareGraph, repeatedGraph)
        XCTAssertNotEqual(verifyAfterPrepare, verifyAfterAlternate)
    }

    func testUnknownDependencyRejectsWholeBlock() {
        XCTAssertNil(HydraPrompts.delegations(in: graphReply("""
            [
              {"id":"independent","task":"Read files"},
              {"id":"verify","task":"Verify files","dependsOn":["missing"]}
            ]
            """)))
    }

    func testDuplicateTaskIDRejectsWholeBlock() {
        XCTAssertNil(HydraPrompts.delegations(in: graphReply("""
            [
              {"id":"independent","task":"Read files"},
              {"id":"prepare","task":"Prepare files"},
              {"id":"prepare","task":"Review files"}
            ]
            """)))
    }

    func testSelfDependencyRejectsWholeBlock() {
        XCTAssertNil(HydraPrompts.delegations(in: graphReply("""
            [
              {"id":"independent","task":"Read files"},
              {"id":"verify","task":"Verify files","dependsOn":["verify"]}
            ]
            """)))
    }

    func testIndirectCycleRejectsWholeBlock() {
        XCTAssertNil(HydraPrompts.delegations(in: graphReply("""
            [
              {"id":"independent","task":"Read files"},
              {"id":"a","task":"Stage A","dependsOn":["b"]},
              {"id":"b","task":"Stage B","dependsOn":["c"]},
              {"id":"c","task":"Stage C","dependsOn":["a"]}
            ]
            """)))
    }

    private func reply(_ body: String) -> String {
        "```hydra\n\(body)\n```"
    }

    private func graphReply(_ body: String) -> String {
        "```hydra-graph\n\(body)\n```"
    }
}
