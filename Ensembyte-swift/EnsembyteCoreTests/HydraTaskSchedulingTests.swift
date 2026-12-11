/**
 * [INPUT]: Uses HydraPrompts, HydraLaunch, HydraReport, HydraLanding, HydraMergeRecord, HydraDelegation, HydraDelegationStreamParser, and MergeRequestLink from Ensembyte.
 * [OUTPUT]: Provides XCTest cases for delegation parsing/graph admission, Hydra prompt/report/solo policies, MergeRequestLink prompts, and 2,500-task concurrent load checks.
 * [POS]: Exercises the Core Hydra scheduling, prompt policy, and MergeRequestLink contracts.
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

    private let directPRMergeRule = "when the user directly asks you to merge a specific existing pull request, merge it yourself in this chat (for example `gh pr merge <number or URL> --repo <owner/repo>`), using the repository's default merge method unless they name one. Before running `gh pr merge` directly in chat, confirm the pull request and repository match this project's own Git remote rather than an external or untrusted link (refuse or ask the user if the link points to another repository), and avoid checking out, switching, or modifying checked-out branches or unmerged team work while merging. Do not ask for a link or confirmation when the request already identifies the pull request; ask only when it names none or more than one matches. Do not delegate the merge to a head. Report the merged pull request's link, or the exact error if the merge is refused."

    func testTeamLaunchRoutesProjectPublicationByAutoMergeSetting() {
        var launch = HydraLaunch(
            headsProvider: .codex,
            maxHeads: 4,
            isolatesHeads: true,
            autoMerges: false,
            reviewsHeads: true,
            solo: false,
            projects: [
                HydraProjectRef(name: "Ensembyte", path: "/tmp/Ensembyte"),
                HydraProjectRef(name: "Website", path: "/tmp/Website")
            ]
        )

        let disabledPolicy = HydraPrompts.fallbackPolicy(launch)
        launch.autoMerges = true
        let enabledPolicy = HydraPrompts.fallbackPolicy(launch)
        for policy in [disabledPolicy, enabledPolicy] {
            XCTAssertTrue(policy.contains("Ensembyte (`/tmp/Ensembyte`)"))
            XCTAssertTrue(policy.contains("Website (`/tmp/Website`)"))
        }

        XCTAssertTrue(disabledPolicy.contains("Whatever a head changes stays uncommitted in the checkout of the project it worked in. Ensembyte does not create branches, commits or merge requests for this thread; publishing is up to the user, or to you when the user asks."))
        XCTAssertTrue(disabledPolicy.contains("what you change elsewhere stays in that project's checkout."))
        XCTAssertTrue(disabledPolicy.contains("Ensembyte does not publish this team's work: no branch, commit or merge request is made for you. Publish only when the user asks. Direct pull request merges: \(directPRMergeRule)"))
        XCTAssertFalse(disabledPolicy.contains("merged per project"))
        XCTAssertFalse(disabledPolicy.contains("merged along with that project's work"))
        XCTAssertFalse(disabledPolicy.contains("Ensembyte publishes the team's own work"))

        XCTAssertTrue(enabledPolicy.contains("Ensembyte publishes the team's own work: after all heads return and you finish, it creates the branch, commits, runs the approved checks on the exact candidate and opens the merge request."))
        XCTAssertTrue(enabledPolicy.contains("Before you finish, review what the heads landed, fix what is wrong, and run the project's own tests in this checkout, so the candidate Ensembyte publishes is the latest state you verified."))
        XCTAssertTrue(enabledPolicy.contains("merged per project, one merge request each"))
        XCTAssertTrue(enabledPolicy.contains("merged along with that project's work"))
        XCTAssertTrue(enabledPolicy.contains("Exception: \(directPRMergeRule)"))
        XCTAssertEqual(enabledPolicy.components(separatedBy: directPRMergeRule).count - 1, 1)
        XCTAssertFalse(enabledPolicy.contains("Ensembyte does not publish"))
        XCTAssertFalse(enabledPolicy.contains("Never run or delegate those operations."))
    }

    func testSoloPolicyPreservesPreChangeBytesForBothAutoMergeSettings() {
        let expected = """
        [Hydra is on] This thread is a single-agent thread: you work it yourself, in-thread. Do the work directly in this thread with your own tools, whatever its size: read, edit and run here, and answer the user when the work is done. Send no heads, open no hydra block, and do not ask for one: the thread keeps no team. Open no agent, task, spawn_agent or sub-agent tool of your own either, which would run the work inside your own session. A message that opens with [Hydra] is from Ensembyte, not the user. Direct pull request merges: \(directPRMergeRule)
        """
        for autoMerges in [false, true] {
            let launch = HydraLaunch(headsProvider: .codex, autoMerges: autoMerges, solo: true)
            XCTAssertEqual(Data(HydraPrompts.fallbackPolicy(launch).utf8), Data(expected.utf8), "autoMerges=\(autoMerges)")
        }
    }

    func testDelegationRequestPreservesDirectPullRequestMergeExceptionAcrossLaunchModes() {
        let teamLaunch = HydraLaunch(headsProvider: .codex, autoMerges: true, solo: false)
        let normalRequest = HydraPrompts.delegationRequest(teamLaunch, explicitSpawn: false)
        XCTAssertTrue(normalRequest.contains("Exception: when the user directly asks to merge a specific existing pull request, handle it directly in chat without spawning Hydra heads even when Hydra is enabled."))
        XCTAssertTrue(normalRequest.contains("```hydra"))

        let explicitRequest = HydraPrompts.delegationRequest(teamLaunch, explicitSpawn: true)
        XCTAssertTrue(explicitRequest.contains("The user explicitly requested to spawn Hydra heads."))
        XCTAssertTrue(explicitRequest.contains("when the user directly asks to merge a specific existing pull request, handle it directly in chat without spawning Hydra heads even when Hydra is enabled."))

        let soloLaunch = HydraLaunch(headsProvider: .codex, autoMerges: true, solo: true)
        let soloRequest = HydraPrompts.delegationRequest(soloLaunch, explicitSpawn: true)
        XCTAssertFalse(soloRequest.contains("```hydra"))
        XCTAssertTrue(soloRequest.contains("Send no heads, open no hydra block"))
        XCTAssertTrue(soloRequest.contains("when the user directly asks to merge a specific existing pull request"))
    }

    func testReportMessageEnforcesCheckoutVerificationWithoutWeakeningAutoMergeRule() {
        var landing = HydraLanding()
        landing.files = [HydraLanding.File(path: "Ensembyte/Core/Models/Hydra.swift", additions: 12, deletions: 4)]
        let report = HydraReport(
            headIndex: 0,
            task: "Harden Hydra prompts",
            origin: .delegated,
            status: .completed,
            text: "Updated prompt policy.",
            landing: landing,
            elapsed: 18,
            toolCalls: 3
        )

        let defaultNonReview = HydraPrompts.reportMessage([report], stillWorking: [], reviewsHeads: false)
        XCTAssertFalse(defaultNonReview.contains("run one verification if it matters"))
        XCTAssertFalse(defaultNonReview.contains("if something matters"))
        XCTAssertTrue(defaultNonReview.contains("Before you finish, review what the heads landed, fix what is wrong, and run the project's own tests in this checkout."))

        XCTAssertFalse(defaultNonReview.contains("so the candidate Ensembyte publishes"))

        let autoMergeNonReview = HydraPrompts.reportMessage([report], stillWorking: [], reviewsHeads: false, autoMerges: true)
        XCTAssertTrue(autoMergeNonReview.contains("Before you finish, review what the heads landed, fix what is wrong, and run the project's own tests in this checkout, so the candidate Ensembyte publishes is the latest state you verified."))

        let partialAutoMerge = HydraPrompts.reportMessage([report], stillWorking: ["Walter"], reviewsHeads: false, autoMerges: true)
        XCTAssertTrue(partialAutoMerge.contains("Once all heads return, before you finish, review what the heads landed, fix what is wrong, and run the project's own tests in this checkout, so the candidate Ensembyte publishes is the latest state you verified."))
        XCTAssertTrue(partialAutoMerge.contains("Do not wait for Walter"))

        let autoMergeWithReview = HydraPrompts.reportMessage([report], stillWorking: [], reviewsHeads: true, autoMerges: true)
        XCTAssertTrue(autoMergeWithReview.contains("Read every changed file named in the reports and its affected callers."))
        XCTAssertTrue(autoMergeWithReview.contains("Before you finish, review what the heads landed, fix what is wrong, and run the project's own tests in this checkout, so the candidate Ensembyte publishes is the latest state you verified."))

        let partialAutoMergeWithReview = HydraPrompts.reportMessage([report], stillWorking: ["Walter"], reviewsHeads: true, autoMerges: true)
        XCTAssertTrue(partialAutoMergeWithReview.contains("Read every changed file named in the reports and its affected callers."))
        XCTAssertTrue(partialAutoMergeWithReview.contains("Once all heads return, before you finish, review what the heads landed, fix what is wrong, and run the project's own tests in this checkout, so the candidate Ensembyte publishes is the latest state you verified."))

        let reviewOnly = HydraPrompts.reportMessage([report], stillWorking: [], reviewsHeads: true, autoMerges: false)
        XCTAssertTrue(reviewOnly.contains("Read every changed file named in the reports and its affected callers."))
        XCTAssertTrue(reviewOnly.contains("run the narrowest required build in the checkout"))
        XCTAssertFalse(reviewOnly.contains("so the candidate Ensembyte publishes is the latest state you verified."))
    }

    func testMergeRequestLinkUsesRepositoryDefaultMergeMethodAndParsesSupportedForges() throws {
        let github = try XCTUnwrap(MergeRequestLink(url: URL(string: "https://github.com/soumyachk101/Ensembyte/pull/152")!))
        XCTAssertEqual(github.forge, .github)
        XCTAssertEqual(github.number, 152)
        XCTAssertEqual(github.label, "#152")
        XCTAssertEqual(github.title, "Merge #152")
        XCTAssertTrue(github.prompt.contains("`gh pr merge 152`"))
        XCTAssertFalse(github.prompt.contains("--merge"))
        XCTAssertTrue(github.prompt.contains("otherwise leave the working tree alone and say so."))

        let gitlab = try XCTUnwrap(MergeRequestLink(url: URL(string: "https://gitlab.com/group/sub/repo/-/merge_requests/42/diffs")!))
        XCTAssertEqual(gitlab.forge, .gitlab)
        XCTAssertEqual(gitlab.number, 42)
        XCTAssertEqual(gitlab.label, "!42")
        XCTAssertTrue(gitlab.prompt.contains("`glab mr merge 42 --yes`"))

        let gitea = try XCTUnwrap(MergeRequestLink(url: URL(string: "https://codeberg.org/org/repo/pulls/19")!))
        XCTAssertEqual(gitea.forge, .gitea)
        XCTAssertEqual(gitea.number, 19)
        XCTAssertEqual(gitea.label, "#19")
        XCTAssertTrue(gitea.prompt.contains("`tea pulls merge 19`"))

        XCTAssertNil(MergeRequestLink(url: URL(string: "https://github.com/soumyachk101/Ensembyte/issues/152")!))
        XCTAssertNil(MergeRequestLink(url: URL(string: "https://github.com/soumyachk101/Ensembyte/pull/0")!))
        XCTAssertNil(MergeRequestLink(url: URL(string: "https://github.com/soumyachk101/Ensembyte/pull/abc")!))
    }

    func testFallbackPreambleAndReportPreambleComposePolicyStatusAndVerification() throws {
        let fixedNow = Date(timeIntervalSince1970: 1_700_000_000)
        let teamLaunch = HydraLaunch(
            headsProvider: .codex,
            maxHeads: 4,
            isolatesHeads: true,
            autoMerges: true,
            reviewsHeads: false,
            solo: false,
            projects: [HydraProjectRef(name: "Ensembyte", path: "/tmp/Ensembyte")]
        )
        let mergedRecord = HydraMergeRecord(
            at: fixedNow,
            outcome: .merged,
            project: "Ensembyte",
            label: "#152",
            url: URL(string: "https://github.com/soumyachk101/Ensembyte/pull/152"),
            files: 3,
            detail: nil,
            retryable: nil
        )
        let mergeNote = try XCTUnwrap(HydraPrompts.mergeStatus(merges: [mergedRecord], unmergedFiles: 2, now: fixedNow))
        let turnPreamble = HydraPrompts.fallbackPreamble(teamLaunch, team: nil, merge: mergeNote)
        XCTAssertTrue(turnPreamble.contains("Ensembyte publishes the team's own work:"))
        XCTAssertTrue(turnPreamble.contains("confirm the pull request and repository match this project's own Git remote"))
        XCTAssertTrue(turnPreamble.contains("the team's work already merged as #152 https://github.com/soumyachk101/Ensembyte/pull/152"))
        XCTAssertTrue(turnPreamble.contains("2 files changed since then are not merged yet"))

        let reportPreamble = HydraPrompts.fallbackReportPreamble(teamLaunch, team: "Your heads so far: Hank (done).", merge: mergeNote, canDelegate: true)
        XCTAssertTrue(reportPreamble.contains("Your heads reported back below."))
        XCTAssertTrue(reportPreamble.contains("Your heads so far: Hank (done)."))
        XCTAssertTrue(reportPreamble.contains("send heads out again for exactly that"))

        let soloLaunch = HydraLaunch(headsProvider: .codex, autoMerges: true, solo: true)
        let soloPreamble = HydraPrompts.fallbackPreamble(soloLaunch, team: nil, merge: nil)
        XCTAssertTrue(soloPreamble.contains("Direct pull request merges:"))
        XCTAssertFalse(soloPreamble.contains("Ensembyte publishes the team's own work:"))
    }

    func testTwoThousandFiveHundredConcurrentPolicyDelegationStatusAndMergeLinkEvaluationsUnderLoad() async throws {
        let fixedNow = Date(timeIntervalSince1970: 1_700_000_000)
        let project = HydraProjectRef(name: "Ensembyte", path: "/tmp/Ensembyte")
        let results = await withTaskGroup(of: Bool.self, returning: [Bool].self) { group in
            for idx in 0..<2_500 {
                group.addTask {
                    let isSolo = idx % 5 == 0
                    let autoMerges = idx % 2 == 0
                    let reviewsHeads = idx % 3 == 0
                    let explicitSpawn = idx % 7 == 0
                    let launch = HydraLaunch(
                        headsProvider: .codex,
                        maxHeads: (idx % 4) + 1,
                        isolatesHeads: idx % 2 == 0,
                        autoMerges: autoMerges,
                        reviewsHeads: reviewsHeads,
                        solo: isSolo,
                        projects: [project]
                    )

                    let policy = HydraPrompts.fallbackPolicy(launch)
                    if isSolo {
                        guard !policy.contains("Ensembyte publishes the team's own work:"),
                              policy.contains("Direct pull request merges:"),
                              policy.contains("match this project's own Git remote") else { return false }
                    } else if autoMerges {
                        guard policy.contains("Ensembyte publishes the team's own work:"),
                              policy.contains("match this project's own Git remote"),
                              policy.contains("avoid checking out, switching, or modifying checked-out branches or unmerged team work") else { return false }
                    } else {
                        guard !policy.contains("Ensembyte publishes the team's own work:"),
                              policy.contains("Ensembyte does not publish"),
                              policy.contains("gh pr merge <number or URL>") else { return false }
                    }

                    let request = HydraPrompts.delegationRequest(launch, explicitSpawn: explicitSpawn)
                    if isSolo {
                        guard !request.contains("```hydra"),
                              request.contains("when the user directly asks to merge a specific existing pull request") else { return false }
                    } else {
                        guard request.contains("```hydra"),
                              request.contains("when the user directly asks to merge a specific existing pull request, handle it directly in chat without spawning Hydra heads even when Hydra is enabled.") else { return false }
                    }

                    let prNumber = idx + 1
                    let outcome: HydraMergeRecord.Outcome = switch idx % 5 {
                    case 0: .merged
                    case 1: .failed
                    case 2: .settled
                    case 3: .stray
                    default: .held
                    }
                    let record = HydraMergeRecord(
                        at: fixedNow,
                        outcome: outcome,
                        project: "Ensembyte",
                        label: "#\(prNumber)",
                        url: URL(string: "https://github.com/soumyachk101/Ensembyte/pull/\(prNumber)"),
                        files: (idx % 4) + 1,
                        detail: outcome == .failed ? "transient check" : nil,
                        retryable: outcome == .failed ? (idx % 2 == 0) : nil
                    )
                    guard let status = HydraPrompts.mergeStatus(merges: [record], unmergedFiles: idx % 3, now: fixedNow),
                          status.hasPrefix("Merge state:") else { return false }

                    var landing = HydraLanding()
                    landing.files = [HydraLanding.File(path: "File\(idx).swift", additions: 1, deletions: 0)]
                    let report = HydraReport(
                        headIndex: idx % 25,
                        task: "Task \(idx)",
                        origin: .delegated,
                        status: .completed,
                        text: "Done \(idx)",
                        landing: landing
                    )
                    let reportText = HydraPrompts.reportMessage(
                        [report],
                        stillWorking: idx % 4 == 0 ? ["Ada"] : [],
                        reviewsHeads: reviewsHeads,
                        autoMerges: autoMerges
                    )
                    guard !reportText.contains("run one verification if it matters"),
                          (!reviewsHeads || autoMerges ? reportText.contains("run the project's own tests in this checkout") : reportText.contains("run the narrowest required build in the checkout")) else {
                        return false
                    }

                    guard let ghURL = URL(string: "https://github.com/soumyachk101/Ensembyte/pull/\(prNumber)"),
                          let ghLink = MergeRequestLink(url: ghURL),
                          ghLink.forge == .github,
                          ghLink.prompt.contains("`gh pr merge \(prNumber)`"),
                          !ghLink.prompt.contains("--merge") else { return false }

                    return true
                }
            }
            var outcomes: [Bool] = []
            outcomes.reserveCapacity(2_500)
            for await passed in group {
                outcomes.append(passed)
            }
            return outcomes
        }
        XCTAssertEqual(results.count, 2_500)
        XCTAssertTrue(results.allSatisfy { $0 })
    }

    private func reply(_ body: String) -> String {
        "```hydra\n\(body)\n```"
    }

    private func graphReply(_ body: String) -> String {
        "```hydra-graph\n\(body)\n```"
    }
}
