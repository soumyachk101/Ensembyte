/**
 * [INPUT]: Uses approved project verification, HydraMergeOwnership, worktree/landing evidence, Hydra journals, GitHubAPI, and guarded forge operations.
 * [OUTPUT]: Verifies per-checkpoint ownership across local/worktree/multi-project checkouts, publishes verified candidates with resilient PR creation/lookup, reconciles interrupted publications, and records Hydra details in the lead transcript.
 * [POS]: Coordinates Hydra's optional repository publication.
 * [PROTOCOL]: Update this header on change, then check AGENTS.md
 */
import AppKit
import Foundation

// Hydra prepares a commit containing the team's files and verifies it in a detached snapshot
// before pushing its branch and opening a review request. The source checkout stays in place.

/// A head whose work a merge takes, for the note the merge popover reads.
struct HydraMergeHead {
    var name: String
    var index: Int
    var task: String
    /// The head's files among the merge's, relative to the checkout.
    var files: [String]
}

/// What merging one project's share of a Hydra job came to.
private enum HydraProjectMerge {
    case alreadyOnMain
    case failed
    /// Not now, and nothing to tell: the checkout is mid-rebase or mid-merge, or the lead
    /// took up work again while the files were gathered. The sweep picks the job up again.
    case deferred
}

extension AppModel {
    /// One project's share of a job: the paths this merge takes, the turns and heads they
    /// settle, the paths that lie under no checkout, and the heads' files.
    typealias HydraWork = (paths: [String], unverified: [String], turnIDs: [UUID], headIDs: [UUID], outside: [String], heads: [HydraMergeHead])

    /// Whether any chat's team work is on its way to the remote right now.
    var isAnyHydraMergeRunning: Bool { liveRuntimes.contains { $0.isHydraMerging } }

    /// How long after its last message a lead is still one the auto-merge visits. It is
    /// the window `resumeHydraMerges` sweeps, and so also how long a head's claim on its
    /// files lives once the lead has gone quiet: a lead outside it never merges again,
    /// and a claim of its heads could only hold those files from every later merge.
    private static var hydraMergeWindow: TimeInterval { 3 * 24 * 3600 }

    /// Merges the last run left unfinished: a lead chat with the auto-merge on, no turn
    /// running, no head still out, and work of its own that never went out - a finished
    /// turn's files, or a head whose landing no merge has taken, which stands even when
    /// every turn reads as spent. The merge itself finds the files and lets a job that
    /// changed nothing be.
    func resumeHydraMerges() async {
        guard hydraStartupRecoveryAllowsMaintenance, settings.hydraAutoMerge else { return }
        let cutoff = Date.now.addingTimeInterval(-Self.hydraMergeWindow)
        let leads = threads.filter { !$0.isArchived && hydraIsOn($0) && $0.updatedAt > cutoff }
            .sorted { $0.id.uuidString < $1.id.uuidString }
        // Load every competitor before choosing the first winner. A cold runtime
        // must not keep a completed job looking unfinished until the next sweep.
        for lead in leads {
            let runtime = runtime(for: lead.id)
            await runtime.ensureLoaded()
            await runtime.loadHydraGoal()
        }
        for lead in leads {
            guard let runtime = existingRuntime(for: lead.id),
                  runtime.hydraGoalAllowsPublication, runtime.isReadyForHydraMerge, !runtime.isHydraMerging else { continue }
            // The job is finished, whatever its turns read: a lead whose report-review turn
            // was booked spent while its head's work never went out has no unmerged turn
            // left, and requiring one here stranded exactly that head. A head whose landing
            // no merge has taken yet is work of its own, and the test below counts it.
            let finished = runtime.hydraUnmergedTurns.filter { $0.status == .completed }
            // A chat with nothing of its own to show never merges: Hydra merely being
            // switched on is not work, and the checkout sweep would otherwise take whatever
            // else in that checkout had changed, another chat's files or the user's own.
            let hasOwnWork = finished.contains { !($0.touchedPaths ?? []).isEmpty }
                || hydraUnmergedTeam(of: lead.id).contains { $0.hydra.map { $0.mergedAt == nil && ($0.landing?.landed ?? false) } ?? false }
            guard hasOwnWork else { continue }
            await autoMergeHydraWork(of: lead.id)
        }
    }

    /// Lands a lead's finished work, when the setting says so. Runs once per finished job;
    /// what happened lands in the lead's timeline as a note from Hydra.
    func autoMergeHydraWork(of leadID: UUID) async {
        guard hydraStartupRecoveryAllowsMaintenance, settings.hydraAutoMerge, let waiting = thread(leadID), hydraIsOn(waiting),
              let queued = existingRuntime(for: leadID), !queued.isHydraMerging, !queued.isHydraMergeQueued,
              queued.isReadyForHydraMerge, await queued.loadHydraGoal(), queued.hydraGoalAllowsPublication else { return }
        // One merge goes out at a time: several jobs finishing in the same moment would
        // otherwise snapshot shared files side by side. A job that finishes while another
        // merges waits its turn right here and goes the moment that one is done. It used
        // to step aside for the sweep five minutes later, and a chat that was plainly
        // finished sat there unmerged.
        if isAnyHydraMergeRunning {
            queued.isHydraMergeQueued = true
            defer { queued.isHydraMergeQueued = false }
            while isAnyHydraMergeRunning {
                try? await Task.sleep(for: .milliseconds(400))
                guard !Task.isCancelled else { return }
            }
        }
        // Everything is read again after the wait, and the flag below is set with no
        // suspension after this guard, so of several waiters exactly one goes.
        guard settings.hydraAutoMerge, let lead = thread(leadID), hydraIsOn(lead), let project = project(lead.projectID),
              let runtime = existingRuntime(for: leadID), !runtime.isHydraMerging, !isAnyHydraMergeRunning,
              runtime.hydraGoalAllowsPublication, runtime.isReadyForHydraMerge else { return }
        runtime.isHydraMerging = true
        runtime.hydraMergeStartedAt = .now
        runtime.hydraMergeNoteID = UUID().uuidString
        runtime.hydraMergeStage = HydraMergeStage.gathering.words
        runtime.hydraMergeStep = .gathering
        defer {
            runtime.isHydraMerging = false
            runtime.hydraMergeStage = nil
            runtime.hydraMergeStep = nil
            runtime.hydraMergeStartedAt = nil
            runtime.hydraMergeNoteID = nil
        }
        // A head's work still going into the checkout finishes first: the snapshot the
        // commit is built from must hold the patch whole or not at all. Landings that have
        // not started yet wait for the merge instead (see `waitForSettledCheckout`).
        await runtime.hydraLanding?.value
        guard runtime.hydraGoalAllowsPublication, runtime.isReadyForHydraMerge else { return }

        // What the team touched, and only that, so a sibling's uncommitted work in the
        // same checkout stays behind. The chat's own checkout goes first, then every
        // other sidebar project that holds touched files, one merge each; only paths
        // under no sidebar project at all stay out. What the records do not hold in one
        // of those other checkouts cannot be told apart from a sibling's work there and
        // stays behind without a word: none of it was this merge's to take.
        let ownCheckout = lead.worktreePath ?? project.path
        let own = await hydraWork(of: leadID, runtime: runtime, checkout: ownCheckout, git: Git(ownCheckout), projectID: project.id, leadCheckout: ownCheckout, leadProjectID: project.id, sweepsCheckout: true)
        var groups: [(project: Project, checkout: String, work: HydraWork)] = [(project, ownCheckout, own)]
        // An outside path belongs to the sidebar project with the longest path that
        // holds it, so nested checkouts resolve to the inner one.
        var owners: [String: Project] = [:]
        for path in own.outside {
            if let holder = projects.filter({ $0.id != project.id && TouchedPaths.relative(path, root: $0.path) != nil }).max(by: { $0.path.count < $1.path.count }) {
                owners[path] = holder
            }
        }
        for other in projects where other.id != project.id && owners.values.contains(where: { $0.id == other.id }) {
            let work = await hydraWork(of: leadID, runtime: runtime, checkout: other.path, git: Git(other.path), projectID: other.id, leadCheckout: ownCheckout, leadProjectID: project.id, sweepsCheckout: false)
            groups.append((other, other.path, work))
        }
        // A head's scratch (a throwaway script in /tmp, a stray write into its own copy)
        // is nobody's project and not worth a word; only a real folder outside the
        // sidebar is something the user can act on.
        let stray = own.outside.filter { path in !Self.isScratchPath(path) && !projects.contains { TouchedPaths.relative(path, root: $0.path) != nil } }
        func strayBody(_ paths: [String]) -> String {
            let shown = paths.prefix(6).map { "`\($0)`" }.joined(separator: ", ") + (paths.count > 6 ? " and \(paths.count - 6) more" : "")
            return "\(paths.count == 1 ? "1 file was" : "\(paths.count) files were") changed outside every project: \(shown). Add the folder that holds them to the sidebar and ask for the merge again."
        }
        let unverified = groups.flatMap { $0.work.unverified }
        if !unverified.isEmpty {
            note(leadID, "Hydra paused the merge.", "Review local changes whose ownership Hydra could not verify before sending them.", cue: .error)
            return
        }
        groups.removeAll { $0.work.paths.isEmpty }
        guard !groups.isEmpty else {
            guard !stray.isEmpty else {
                // Nothing to send and nothing outside a project: whatever the turns
                // recorded is already on the branch, ignored, build output, or gone. Mark
                // it spent, or the merge note counts those files forever.
                runtime.markHydraMerged(own.turnIDs)
                let spentAt = Date.now
                for headID in own.headIDs { updateHydraHead(headID) { $0.mergedAt = spentAt } }
                if runtime.hydraMerges.last?.outcome == .held {
                    recordHydraSettlement(leadID: leadID, runtime: runtime)
                }
                return
            }
            runtime.recordHydraMerge(HydraMergeRecord(at: .now, outcome: .stray, project: nil, label: nil, url: nil, files: stray.count, detail: strayBody(stray)))
            note(leadID, "Hydra did not merge: the team's files are outside every project.", strayBody(stray), cue: .error)
            return
        }
        let several = groups.count > 1
        var outcomes: [HydraProjectMerge] = []
        for group in groups {
            outcomes.append(await mergeHydraProject(of: leadID, lead: lead, project: group.project, checkout: group.checkout, work: group.work, runtime: runtime, several: several))
        }
        guard !outcomes.contains(.failed), !outcomes.contains(.deferred) else { return }
        // Another job that waited on this one, or was put off by it, goes now rather than
        // at the next sweep. Scheduled, so it starts once this merge has let go.
        Task { [weak self] in await self?.resumeHydraMerges() }
        // The work is on the default branch now, so these turns are spent: the next
        // job merges what comes after them and never this again.
        runtime.markHydraMerged(groups.flatMap { $0.work.turnIDs })
        let mergedAt = Date.now
        for headID in groups.flatMap({ $0.work.headIDs }) { updateHydraHead(headID) { $0.mergedAt = mergedAt } }
        // The projects' shares went out; only what no project holds stayed behind.
        if !stray.isEmpty {
            runtime.recordHydraMerge(HydraMergeRecord(at: .now, outcome: .stray, project: nil, label: nil, url: nil, files: stray.count, detail: strayBody(stray)))
            note(leadID, "Hydra left \(stray.count == 1 ? "a file" : "\(stray.count) files") outside every project.", strayBody(stray), cue: .error)
        } else if outcomes.allSatisfy({ $0 == .alreadyOnMain }) {
            recordHydraSettlement(leadID: leadID, runtime: runtime)
        }
    }

    /// A path no sidebar project could ever hold: a head's copy of a checkout under the
    /// worktrees folder, the temporary folders a head drops a throwaway script into,
    /// `~/Library`, and the dot-folders under home where agents keep their own state
    /// (`~/.claude`, `~/.codex`, `~/.swarm-code-dev`): a lead writing its memory files
    /// is not leaving work behind.
    private static func isScratchPath(_ path: String) -> Bool {
        let full = ((path as NSString).expandingTildeInPath as NSString).standardizingPath
        let home = (LoginEnvironment.homeDirectory as NSString).standardizingPath
        var roots = [Storage.worktreesDirectory.path, NSTemporaryDirectory(), "/tmp", "/private/tmp", "/var/folders", "/private/var/folders"]
        roots.append((home as NSString).appendingPathComponent("Library"))
        let underHome = home.hasSuffix("/") ? home : home + "/"
        if full.hasPrefix(underHome), full.dropFirst(underHome.count).first == "." { return true }
        // `standardizingPath` drops a leading `/private` only while the file still exists,
        // so a head's temp file deleted since it was written keeps its `/private/tmp`
        // form while the roots lose theirs: both spellings are tried.
        let spellings = full.hasPrefix("/private/") ? [full, String(full.dropFirst("/private".count))] : [full]
        return roots.contains { root in
            let root = (root as NSString).standardizingPath
            let prefix = root.hasSuffix("/") ? root : root + "/"
            return spellings.contains { $0.hasPrefix(prefix) }
        }
    }

    /// Merges one project's share of a lead's finished work from its checkout: the guards
    /// for repository, remote and operation in progress; the conflict-marker check; the
    /// commit, branch, push, merge request and notes. The caller groups the projects and
    /// marks the turns and heads merged once every project went through.
    ///
    /// It says something only when the user has to act (a sign-in, conflict markers, a
    /// real conflict with the remote). Everything that clears by itself - a checkout mid-
    /// rebase, a commit landing while the work was prepared, a forge still checking the
    /// request - is retried quietly instead of posted.
    private func mergeHydraProject(of leadID: UUID, lead: ChatThread, project: Project, checkout: String, work: HydraWork, runtime: ThreadRuntime, several: Bool) async -> HydraProjectMerge {
        guard runtime.hydraGoalAllowsPublication, !hydraPublicationIsFenced(projectID: project.id, excluding: leadID)
        else { return .deferred }
        var goalPublicationID: UUID?
        var goalPublicationOwner: UUID?
        var checkedRepository: URL?
        let verificationLaunch = HydraPublicationLaunchGate()
        let remoteLaunch = HydraPublicationLaunchGate()
        defer {
            runtime.removeHydraPublicationLaunchGate(verificationLaunch)
            remoteLaunch.revoke()
            runtime.removeHydraPublicationLaunchGate(remoteLaunch)
            if let operationID = goalPublicationID {
                Task {
                    if remoteLaunch.hasLaunched {
                        await runtime.markHydraGoalPublicationUncertain(operationID: operationID)
                    } else {
                        await runtime.finishHydraGoalPublicationWithoutRemoteEffect(operationID: operationID)
                    }
                }
            }
        }
        func stage(_ name: String) -> String { several ? "\(project.name): \(name)" : name }
        func title(_ name: String) -> String { several ? "\(project.name): \(name)" : name }
        func mayWriteRemote() -> Bool {
            hydraMayWriteRemote(runtime, projectID: project.id, repository: checkedRepository,
                                operationID: goalPublicationID, goalID: goalPublicationOwner)
        }
        // The words carry the project's name with several projects, the step is the dot on the pill's track.
        func advance(_ step: HydraMergeStage) { runtime.hydraMergeStage = stage(step.words); runtime.hydraMergeStep = step }
        func fail(_ headline: String, _ body: String, label: String? = nil, url: URL? = nil, retryable: Bool = false, cue: SoundCueKind = .error) -> HydraProjectMerge {
            let ambiguous = goalPublicationID != nil && remoteLaunch.hasLaunched
            let retryable = retryable && !ambiguous
            let body = ambiguous
                ? "Hydra could not confirm the publication outcome. Inspect the checkout and any open request before another publication."
                : body
            let detail = title(headline) + ": " + body
            if retryable { scheduleHydraMergeRetry(of: leadID) }
            // The same failure again (the sweep retries every job it can) is not news.
            if let last = runtime.hydraMerges.last, last.outcome == .failed, last.detail == detail { return .failed }
            // A failure that clears by itself is said once it has kept failing, never on
            // the first try: the retry a minute from now normally just lands.
            let saysIt = !retryable || runtime.hydraMerges.suffix(2).filter { $0.outcome == .failed && $0.retryable == true }.count >= 2
            runtime.recordHydraMerge(HydraMergeRecord(at: .now, outcome: .failed, project: project.name, label: label, url: url, files: 0, detail: detail, retryable: retryable ? true : nil))
            if saysIt { note(leadID, title(headline), body, cue: cue) }
            return .failed
        }

        let git = Git(checkout)
        guard await git.isRepository(), await git.hasCommits() else { return .failed }
        guard await git.remoteURL() != nil else {
            return fail("Hydra did not merge: no remote.", "The team's work is in the checkout; there is no origin to push it to.")
        }
        // Someone is rebasing or merging in this checkout: the work waits for them, quietly,
        // and looks again in a minute.
        guard !(await git.hasOperationInProgress()) else {
            scheduleHydraMergeRetry(of: leadID)
            return .deferred
        }

        let sorted = work.paths
        // A head's landing can leave conflict markers behind (see `Git.apply`), and a lead
        // told not to look at git status may answer without settling them. Those markers
        // must never reach the remote: the job stays in the checkout until they are gone.
        let conflicted = await Self.pathsWithConflictMarkers(sorted, in: checkout)
        guard conflicted.isEmpty else {
            let files = conflicted.map { "`\($0)`" }.joined(separator: ", ")
            let headline = "Hydra did not merge: conflict markers in \(conflicted.count == 1 ? "a file" : "\(conflicted.count) files")."
            return fail(headline, "\(files) still \(conflicted.count == 1 ? "holds" : "hold") conflict markers from a head's landing. Resolve them and the merge goes out by itself.")
        }

        do {
            let origin = try await git.verifiedOrigin()
            guard let publicationRepository = Self.hydraPublicationRepository(origin),
                  Self.hydraPublicationForge(publicationRepository) != nil else {
                return fail("Hydra paused publication.", "This remote needs manual publication and merge review.")
            }
            checkedRepository = publicationRepository
            let status = await git.status()
            let target = try await git.remoteDefaultBranch(at: origin)
            // On the default branch the commit goes to a branch of its own, made and pushed
            // without ever being checked out; on any other branch it is that branch's.
            let branch = Self.hydraBranchName(for: lead)
            try await git.fetch()
            let remoteBase = try await git.commitHash(of: "origin/\(target)")

            // A commit landing while the work is prepared (the user's, in a terminal) moves
            // HEAD under it. That is no reason to stop: the work is prepared again on top.
            var prepared: (commit: String, head: String, sourceTree: String, message: String, files: [DiffFile])?
            // The text engine writes the message from the patch; a retry with the same
            // patch reuses it rather than asking again.
            var described: (patch: String, message: String)?
            for _ in 0..<3 {
                let head = try await git.commitHash()
                advance(.committing)
                guard let sourceTree = try await Self.hydraPublicationSourceTree(
                    git: git, selectedPaths: sorted, checkoutHead: head
                ) else {
                    return fail("Hydra paused publication.", "Review staged changes to the team's files before publishing.")
                }
                guard try await Set(git.changedPaths(from: head, to: sourceTree)).isSubset(of: Set(sorted)) else {
                    return fail("Hydra paused publication.", "The captured tree includes files outside the team's recorded work.")
                }
                // On the default branch the work is built on the remote as it is now, so a
                // checkout that fell behind never sends a request that conflicts on the forge.
                let parent = remoteBase
                guard let captured = try await git.hydraPublicationTree(
                    sourceTree: sourceTree, checkoutHead: head, targetHead: remoteBase
                ) else {
                    return fail("Hydra paused publication.", "The target and candidate changed the same files. Sync the checkout and review the overlap.")
                }
                // A lead can resume while gathering or capturing files: it has work under
                // way again, and this job goes out with it once it finishes.
                guard runtime.isReadyForHydraMerge else { return .deferred }
                // Everything the team did is committed already: taken along by another chat's
                // merge from the same checkout, or committed by hand. The job is spent either
                // way, and there is nothing to tell: the work is where it was meant to go.
                if try await captured == git.treeHash(of: parent) {
                    return .alreadyOnMain
                }

                let sweepsCheckout = (lead.projectID == project.id)
                let leadCheckout = lead.worktreePath ?? self.project(lead.projectID)?.path ?? checkout
                let ownershipEvidence = hydraHeadOwnershipEvidence(
                    for: leadID,
                    in: checkout,
                    leadCheckout: leadCheckout,
                    leadProjectID: lead.projectID
                )
                let lastTurn = runtime.hydraUnmergedTurns.last
                let resolution = HydraMergeOwnership.checkpointGroups(
                    for: sorted,
                    lastTurnEndCheckpoint: sweepsCheckout ? lastTurn?.endCheckpoint : nil,
                    lastTurnCompletedAt: sweepsCheckout ? lastTurn?.completedAt : nil,
                    landedHeads: ownershipEvidence.landedHeads
                )
                guard resolution.missingCheckpointPaths.isEmpty else {
                    return fail("Hydra paused the merge.", "The captured files differ from the turn checkpoint. Review them before publishing.")
                }
                for (checkpoint, groupPaths) in resolution.groups where !groupPaths.isEmpty {
                    guard try Set(groupPaths).isDisjoint(with: await git.changedPaths(from: checkpoint, to: sourceTree)) else {
                        return fail("Hydra paused the merge.", "The captured files differ from the turn checkpoint. Review them before publishing.")
                    }
                }
                let patch = (try? await git.diff(from: parent, to: captured)) ?? ""
                let files = await Task.detached(priority: .utility) { DiffParser.parse(patch) }.value
                advance(.describing)
                let message: String
                if let described, described.patch == patch {
                    message = described.message
                } else {
                    message = await commitMessage(for: lead, files: files, patch: patch, directory: checkout)
                    described = (patch, message)
                }
                let commit = try await git.commitWork(captured, parent: parent, message: message)
                // Writing the branch to a commit prepared from `head` drops anything committed
                // since: HEAD is read again, and a checkout that moved is prepared again.
                guard try await git.commitHash() == head else { continue }
                prepared = (commit, head, sourceTree, message, files)
                break
            }
            guard let prepared else {
                return fail("Hydra did not merge: the checkout kept moving.", "Commits kept landing on `\(status?.branch ?? target)` while the team's work was prepared. The work is in the checkout and goes out on the next try.", retryable: true)
            }
            let subject = TextCleanup.singleLine(prepared.message, limit: 72)

            let remote = try await git.remoteBranchHead(branch, at: origin)
            let pendingRef = "refs/ensembyte/pending-push/\(branch)"
            let sentRef = "refs/ensembyte/pushed/\(branch)"
            let reviewRef = "refs/ensembyte/requested-review/\(branch)"
            let pending = try? await git.commitHash(of: pendingRef)
            let sent = try? await git.commitHash(of: sentRef)
            guard remote == sent || remote == pending else { throw GitError.staleRemoteBranch }
            if let remote, (try? await git.commitHash(of: reviewRef)) == remote,
               try await git.commitHash(of: "\(remote)^") == remoteBase,
               try await git.treeHash(of: remote) == git.treeHash(of: prepared.commit) {
                return .deferred
            }
            guard let policy = settings.hydraVerificationPolicy(for: project) else {
                return fail("Hydra paused publication.", "Approve verification commands for this project before publishing.")
            }
            guard mayWriteRemote(),
                  runtime.installHydraPublicationLaunchGate(verificationLaunch) else { return .deferred }
            let candidate = try HydraCandidateVerification.Candidate(
                projectID: project.id, commit: prepared.commit, targetCommit: remoteBase,
                remote: publicationRepository.absoluteString, targetBranch: target
            )
            let goal = runtime.persistedHydraGoal.flatMap { goal in
                let owned = work.turnIDs.contains(goal.sourceTurnID) || !Set(work.headIDs).isDisjoint(with: goal.tasks.flatMap {
                    $0.attempts.compactMap(\.binding.headID)
                })
                return owned ? goal : nil
            }
            let verifyAuthorization: @Sendable () async -> Bool = { [self, runtime, projectID = project.id] in
                await hydraMayWriteVerifiedRemote(runtime, projectID: projectID, repository: publicationRepository,
                                                  policy: policy, operationID: nil, goalID: nil)
            }
            runtime.hydraMergeStage = stage("Verifying the exact candidate")
            let evidence: HydraCandidateVerification.Evidence
            do {
                let root = Git(policy.repositoryPath)
                let commonDirectoryArguments = ["rev-parse", "--path-format=absolute", "--git-common-dir"]
                let sourceObjects = try await git.output(commonDirectoryArguments)
                guard try await root.output(commonDirectoryArguments) == sourceObjects else {
                    return fail("Hydra paused publication.", "The checkout is no longer part of the approved project repository.")
                }
                evidence = try await HydraCandidateVerifier.verify(candidate, policy: policy, repository: root.directory,
                                                                   authorize: verifyAuthorization, launchGate: verificationLaunch)
            } catch is CancellationError {
                return fail("Hydra paused verification.", "Verification was cancelled before publication.")
            } catch {
                return fail("Hydra paused verification.", error.localizedDescription)
            }
            runtime.removeHydraPublicationLaunchGate(verificationLaunch)
            guard evidence.permits(candidate: candidate, policy: policy) else {
                if let goal { _ = await runtime.recordHydraCandidateVerification(evidence, goalID: goal.id) }
                let detail = evidence.failedResult.map { "\($0.command.name) exited with status \($0.exitCode)." }
                return fail("Hydra paused publication.", detail ?? "Verification did not produce a successful result for the candidate.")
            }
            guard await verifyAuthorization(),
                  await Self.hydraPublicationSnapshotIsCurrent(
                    git: git, origin: origin, target: target, targetCommit: remoteBase,
                    checkoutHead: prepared.head, selectedPaths: sorted, sourceTree: prepared.sourceTree
                  ) else {
                return fail("Hydra paused publication.", "The checkout or target changed during verification.", retryable: true)
            }
            if let goal {
                let operationID = UUID()
                guard await runtime.beginHydraGoalPublication(
                    operationID: operationID, goalID: goal.id, evidence: evidence, sourceBranch: branch
                ) else { return .deferred }
                goalPublicationID = operationID
                goalPublicationOwner = goal.id
                guard runtime.installHydraPublicationLaunchGate(remoteLaunch, operationID: operationID, goalID: goal.id),
                      await runtime.recordHydraGoalPublicationMayLaunch(operationID: operationID) else {
                    return fail("Hydra paused publication.", "The journal did not authorize the remote write.")
                }
            } else {
                guard runtime.installHydraPublicationLaunchGate(remoteLaunch) else { return .deferred }
            }
            guard mayWriteRemote() else { return fail("Hydra paused publication.", "The goal or merge settings changed.") }
            let authorize: @Sendable () async -> Bool = { [self, runtime, projectID = project.id,
                                                          operationID = goalPublicationID, goalID = goalPublicationOwner] in
                guard await Self.hydraPublicationSnapshotIsCurrent(
                    git: git, origin: origin, target: target, targetCommit: remoteBase,
                    checkoutHead: prepared.head, selectedPaths: sorted, sourceTree: prepared.sourceTree
                ) else { return false }
                return await hydraMayWriteVerifiedRemote(runtime, projectID: projectID, repository: publicationRepository,
                                                         policy: policy, operationID: operationID, goalID: goalID)
            }
            try await git.updateRef(pendingRef, to: prepared.commit, expecting: pending)
            advance(.pushing)
            try await git.pushBranch(branch, commit: prepared.commit, expectingRemoteHead: remote, origin: origin,
                                     authorizeEffect: authorize, launchGate: remoteLaunch)
            try await git.updateRef(sentRef, to: prepared.commit, expecting: sent)

            guard mayWriteRemote() else { return fail("Hydra paused publication.", "The goal or merge settings changed.") }
            let body = mergeRequestBody(for: lead, files: prepared.files, through: Set(work.turnIDs), runtime: runtime)
            advance(.opening)
            let requestURL: URL?
            do {
                requestURL = try await createPinnedHydraRequest(
                    repository: publicationRepository, git: git, title: subject, body: body,
                    source: branch, target: target, remoteLaunch: remoteLaunch,
                    authorize: {
                        do {
                            try await git.requireHydraPublicationHead(branch, commit: prepared.commit, origin: origin)
                        } catch {
                            return false
                        }
                        return await authorize()
                    }
                )
            } catch let error as HydraMergeRequestError {
                if case .gitLabAuth = error {
                    return fail("Hydra pushed \(branch) but could not open a merge request.", error.localizedDescription)
                }
                return fail("Hydra pushed \(branch) but could not open a merge request.", "\(error.localizedDescription)\n\nThe work is in the checkout and on `\(branch)`; the next try opens the request.", retryable: true)
            } catch {
                return fail("Hydra pushed \(branch) but could not open a merge request.", "\(error.localizedDescription)\n\nThe work is in the checkout and on `\(branch)`; the next try opens the request.", retryable: true)
            }
            guard let url = requestURL, let link = MergeRequestLink(url: url),
                  Self.hydraRequest(link, belongsTo: publicationRepository) else {
                return fail("Hydra pushed \(branch) but could not open a merge request.", "The forge did not say where the request is. The next try opens it again.", retryable: true)
            }
            if let operationID = goalPublicationID {
                guard await runtime.recordHydraGoalPublicationRequest(operationID: operationID, requestURL: url) else {
                    return fail("Hydra paused publication.", "The returned request could not be bound to the goal.")
                }
            }
            guard await observeHydraPublication(link, checkout: checkout, head: prepared.commit, source: branch, target: target) == .open else {
                return fail("Hydra paused publication.", "Check that the request matches the verified branch and commit.",
                            label: link.label, url: url)
            }
            if let operationID = goalPublicationID {
                guard await runtime.markHydraGoalPublicationUncertain(operationID: operationID) else {
                    return fail("Hydra paused publication.", "Check the open request and the goal journal.", label: link.label, url: url)
                }
                goalPublicationID = nil
            }
            try? await git.updateRef(reviewRef, to: prepared.commit)
            // The supported forge merge APIs can pin a source SHA, but cannot pin the
            // base SHA in the same server-side transaction. Hand review back to the user.
            let commands = evidence.results.map(\.command.name).joined(separator: ", ")
            return fail("Hydra opened \(link.label) for review.",
                        "\(url.absoluteString)\n\n\(commands) passed for `\(candidate.commit)` against `\(candidate.targetCommit)`. Review and merge the request on the forge. The automated merge API cannot require the verified target commit.",
                        label: link.label, url: url, cue: .hydraUpdate)
        } catch GitError.staleRemoteBranch {
            return fail("Hydra paused the merge.", GitError.staleRemoteBranch.localizedDescription)
        } catch is CancellationError {
            return fail("Hydra paused publication.", "Verification, the checkout, or the target changed before publication.", retryable: !Task.isCancelled)
        } catch {
            return fail("Hydra could not merge the team's work.", "\(error.localizedDescription)\n\nThe work is in the checkout; the next try sends it again.", retryable: true)
        }
    }

    private func hydraMayWriteVerifiedRemote(
        _ runtime: ThreadRuntime, projectID: UUID, repository: URL, policy: HydraCandidateVerification.Policy,
        operationID: UUID?, goalID: UUID?
    ) -> Bool {
        guard let project = project(projectID), settings.hydraVerificationPolicy(for: project) == policy else { return false }
        return hydraMayWriteRemote(runtime, projectID: projectID, repository: repository,
                                   operationID: operationID, goalID: goalID)
    }

    nonisolated static func hydraPublicationSourceTree(
        git: Git, selectedPaths: [String], checkoutHead: String
    ) async throws -> String? {
        let staged = try await git.output(["diff", "--cached", "--name-only", "--no-renames", "-z"])
        guard Set(selectedPaths).isDisjoint(with: staged.split(separator: "\0").map(String.init)) else { return nil }
        return try await git.captureTree(paths: selectedPaths, onto: checkoutHead, from: checkoutHead)?.tree
    }

    nonisolated static func hydraPublicationSnapshotIsCurrent(
        git: Git, origin: String, target: String, targetCommit: String,
        checkoutHead: String, selectedPaths: [String], sourceTree: String
    ) async -> Bool {
        guard !Task.isCancelled else { return false }
        do {
            guard try await git.verifiedOrigin() == origin,
                  !(await git.hasOperationInProgress()),
                  try await git.commitHash() == checkoutHead,
                  let currentTree = try await hydraPublicationSourceTree(git: git, selectedPaths: selectedPaths, checkoutHead: checkoutHead),
                  currentTree == sourceTree,
                  try await git.commitHash() == checkoutHead,
                  try await git.remoteDefaultBranch(at: origin) == target,
                  try await git.remoteBranchHead(target, at: origin) == targetCommit else { return false }
            return !Task.isCancelled
        } catch {
            return false
        }
    }

    private func hydraMayWriteRemote(
        _ runtime: ThreadRuntime, projectID: UUID, repository: URL?, operationID: UUID?, goalID: UUID?
    ) -> Bool {
        guard !Task.isCancelled, settings.hydraAutoMerge, runtime.isReadyForHydraMerge,
              !hydraPublicationIsFenced(projectID: projectID, repository: repository, excluding: runtime.threadID) else { return false }
        if let operationID, let goalID {
            return runtime.hydraGoalPublicationIsAuthorized(operationID, goalID: goalID)
        }
        return runtime.hydraGoalAllowsPublication
    }

    nonisolated static func hydraPublicationRepository(_ origin: String) -> URL? {
        guard let web = Git.webURL(for: origin),
              var url = URLComponents(url: web, resolvingAgainstBaseURL: false),
              url.scheme == "https", let host = url.host, !host.isEmpty,
              url.port == nil || url.port == 443, url.query == nil, url.fragment == nil else { return nil }
        let parts = web.pathComponents.filter { $0 != "/" }
        guard parts.count >= 2, parts.allSatisfy({ part in
            part != "." && part != ".." && !part.isEmpty && part.utf8.allSatisfy {
                (45...46).contains($0) || (48...57).contains($0) || (65...90).contains($0) ||
                    $0 == 95 || (97...122).contains($0)
            }
        }) else { return nil }
        url.user = nil
        url.password = nil
        url.host = host.lowercased()
        url.port = nil
        url.path = "/" + parts.joined(separator: "/")
        return url.url
    }

    nonisolated static func hydraRequest(_ request: MergeRequestLink, belongsTo repository: URL) -> Bool {
        let url = request.url
        guard url.scheme == "https", url.host?.lowercased() == repository.host?.lowercased(),
              url.port == nil || url.port == 443, url.user == nil, url.password == nil,
              url.query == nil, url.fragment == nil, hydraPublicationForge(repository) == request.forge else { return false }
        let suffix: [String] = switch request.forge {
        case .github: ["pull", String(request.number)]
        case .gitlab: ["-", "merge_requests", String(request.number)]
        case .gitea: ["pulls", String(request.number)]
        }
        return url.pathComponents.filter { $0 != "/" } == repository.pathComponents.filter { $0 != "/" } + suffix
    }

    nonisolated private static func hydraPublicationForge(_ repository: URL) -> MergeRequestLink.Forge? {
        guard let host = repository.host?.lowercased() else { return nil }
        if host.contains("github") { return .github }
        if host.contains("gitlab") { return .gitlab }
        return nil
    }

    private func createPinnedHydraRequest(
        repository: URL, git: Git, title: String, body: String, source: String, target: String,
        remoteLaunch: HydraPublicationLaunchGate, authorize: @Sendable () async -> Bool
    ) async throws -> URL? {
        let tool: String
        let args: [String]
        let environment: [String: String]?
        let forge = Self.hydraPublicationForge(repository)
        switch forge {
        case .github:
            guard let host = repository.host else { throw GitError.unexpectedMergeTarget }
            tool = "gh"
            args = ["pr", "create", "--repo", host + repository.path, "--title", title, "--body", body,
                    "--head", source, "--base", target]
            environment = LoginEnvironment.gitHub
        case .gitlab:
            tool = "glab"
            args = ["mr", "create", "--repo", repository.absoluteString, "--title", title,
                    "--description", body, "--source-branch", source, "--target-branch", target,
                    "--yes", "--squash-before-merge"]
            environment = nil
        default:
            throw GitError.mergeNeedsManualReview
        }
        let secrets = Git.credentialSecrets(in: environment ?? [:])
        guard let executable = LoginEnvironment.which(tool) else {
            if forge == .github, repository.host?.lowercased() == "github.com",
               let token = (environment?["GH_TOKEN"] ?? environment?["GITHUB_TOKEN"] ?? GitHubAuth.resolveToken()),
               !token.isEmpty {
                let ownerRepo = repository.pathComponents.filter { $0 != "/" }.prefix(2).joined(separator: "/")
                guard await authorize(), !Task.isCancelled else { throw CancellationError() }
                let requestTask = Task {
                    try await GitHubAPI.createPullRequest(
                        ownerRepo: ownerRepo,
                        title: title,
                        body: body,
                        head: source,
                        base: target,
                        token: token
                    )
                }
                remoteLaunch.bindRevocation { requestTask.cancel() }
                try remoteLaunch.launch {}
                do {
                    return try await requestTask.value
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    throw ShellError(Git.redactedBounded(error.localizedDescription, secrets: secrets + [token]))
                }
            }
            throw ShellError("\(tool) was not found on your PATH.")
        }
        guard await authorize(), !Task.isCancelled else { throw CancellationError() }
        let result = try await Shell.run(executable, args, in: git.directory, environment: environment, timeout: 300,
                                         launchGate: remoteLaunch)
        if !result.succeeded, let existing = Git.existingRequestURL(in: result, web: repository) {
            return existing
        }
        if !result.succeeded, tool == "gh",
           (result.output + "\n" + result.errorOutput).lowercased().contains("already exist"),
           let host = repository.host {
            if let existing = await existingPinnedGitHubPR(executable: executable, repo: host + repository.path, source: source, directory: git.directory, environment: environment) {
                return existing
            }
        }
        if !result.succeeded, tool == "glab", Self.isGitLabAuthFailure(result) {
            throw HydraMergeRequestError.gitLabAuth(host: repository.host ?? "GitLab", branch: source,
                                                     detail: GitHubError.redact(result.failureMessage, secrets: secrets))
        }
        if !result.succeeded {
            throw ShellError(GitHubError.redact(result.failureMessage, secrets: secrets))
        }
        if let url = Self.hydraMergeRequestURL(from: result) {
            return url
        }
        if tool == "gh", let host = repository.host {
            return await existingPinnedGitHubPR(executable: executable, repo: host + repository.path, source: source, directory: git.directory, environment: environment)
        }
        return nil
    }

    private func existingPinnedGitHubPR(
        executable: URL,
        repo: String,
        source: String,
        directory: URL,
        environment: [String: String]?
    ) async -> URL? {
        guard let result = try? await Shell.run(
            executable,
            ["pr", "view", source, "--repo", repo, "--json", "url"],
            in: directory,
            environment: environment,
            timeout: 20
        ), result.succeeded else {
            return nil
        }
        let repoURL = URL(string: "https://\(repo)")
        struct ViewPayload: Decodable { let url: URL }
        if let decoded = try? JSONDecoder().decode(ViewPayload.self, from: result.stdout),
           MergeRequestLink(url: decoded.url)?.forge == .github,
           Git.pullRequestURL(in: decoded.url.absoluteString, matching: repoURL) != nil {
            return decoded.url
        }
        return Git.pullRequestURL(in: result.output + "\n" + result.errorOutput, matching: repoURL)
    }

    /// Read-only reconciliation. An optional known request covers a crash before its URL was recorded.
    func reconcileHydraPublication(of leadID: UUID, operationID: UUID, requestURL: URL? = nil) async -> Bool {
        guard let runtime = existingRuntime(for: leadID), await runtime.loadHydraGoal(),
              let record = runtime.persistedHydraGoal?.publications.first(where: { $0.operation.id == operationID }),
              let result = await observeHydraPublication(record, requestURL: requestURL) else { return false }
        switch result {
        case .open: return false
        case .merged(let commit):
            return await runtime.resolveHydraGoalPublication(operationID: operationID, mergeCommit: commit)
        case .closedWithoutMerge:
            // With no recorded URL, an unrelated request for the same source and SHA
            // is insufficient evidence that the interrupted operation was closed.
            guard record.requestURL != nil else { return false }
            return await runtime.resolveHydraGoalPublicationWithoutMerge(operationID: operationID)
        }
    }

    func reconcileOrphanHydraPublication(
        _ checkpoint: HydraGoalCheckpoint, operationID: UUID, requestURL: URL?
    ) async -> Bool {
        await withOrphanHydraGoal(checkpoint) { journal in
            guard let record = checkpoint.publications.first(where: { $0.operation.id == operationID }),
                  let result = await observeHydraPublication(record, requestURL: requestURL),
                  !Task.isCancelled, thread(checkpoint.leadThreadID)?.isHelper != false else { return false }
            return await journal.update(goalID: checkpoint.id) {
                guard $0 == checkpoint else { return false }
                let date = max(.now, $0.createdAt)
                switch result {
                case .open:
                    return false
                case .merged(let commit):
                    return $0.resolvePublicationRecovery(operationID: operationID, observedMergeCommit: commit, at: date)
                case .closedWithoutMerge:
                    guard record.requestURL != nil else { return false }
                    return $0.resolvePublicationWithoutMerge(operationID: operationID, at: date)
                }
            }
        }
    }

    private func observeHydraPublication(
        _ record: HydraGoalCheckpoint.Publication, requestURL: URL?
    ) async -> HydraPublicationObservation? {
        guard record.outcome == .recoveryRequired || record.outcome == .abandoned,
              let remote = record.remote, let repository = Self.hydraPublicationRepository(remote),
              let source = record.sourceBranch, let target = record.targetBranch,
              let url = record.requestURL ?? requestURL,
              let request = MergeRequestLink(url: url), Self.hydraRequest(request, belongsTo: repository),
              let checkout = project(record.projectID)?.path else { return nil }
        let result = await observeHydraPublication(request, checkout: checkout, head: record.candidateCommit,
                                                   source: source, target: target)
        guard project(record.projectID)?.path == checkout else { return nil }
        return result
    }

    private enum HydraPublicationObservation: Equatable {
        case open
        case merged(String)
        case closedWithoutMerge
    }

    private func observeHydraPublication(
        _ request: MergeRequestLink, checkout: String, head: String, source: String, target: String
    ) async -> HydraPublicationObservation? {
        let tool: String
        let arguments: [String]
        let environment: [String: String]?
        switch request.forge {
        case .github:
            tool = "gh"
            arguments = ["pr", "view", request.url.absoluteString, "--json",
                         "state,headRefOid,headRefName,baseRefName,isCrossRepository,mergeCommit"]
            environment = LoginEnvironment.gitHub
        case .gitlab:
            tool = "glab"
            arguments = ["mr", "view", request.url.absoluteString, "--output", "json"]
            environment = nil
        case .gitea:
            return nil
        }
        guard let executable = LoginEnvironment.which(tool),
              let result = try? await Shell.run(executable, arguments, in: URL(fileURLWithPath: checkout),
                                                environment: environment, timeout: 20, outputLimit: 256 * 1024),
              result.succeeded else { return nil }
        return Self.hydraPublicationObservation(result.stdout, forge: request.forge, head: head,
                                                source: source, target: target)
    }

    nonisolated static func hydraPublicationMergeOID(
        _ data: Data, forge: MergeRequestLink.Forge, head: String, source: String, target: String
    ) -> String? {
        guard case .merged(let commit)? = hydraPublicationObservation(data, forge: forge, head: head,
                                                                      source: source, target: target) else { return nil }
        return commit
    }

    nonisolated static func hydraPublicationIsClosedWithoutMerge(
        _ data: Data, forge: MergeRequestLink.Forge, head: String, source: String, target: String
    ) -> Bool {
        hydraPublicationObservation(data, forge: forge, head: head, source: source, target: target) == .closedWithoutMerge
    }

    nonisolated private static func hydraPublicationObservation(
        _ data: Data, forge: MergeRequestLink.Forge, head: String, source: String, target: String
    ) -> HydraPublicationObservation? {
        let merge: String?
        switch forge {
        case .github:
            struct Response: Decodable {
                struct Commit: Decodable { let oid: String }
                let state: String
                let headRefOid: String
                let headRefName: String
                let baseRefName: String
                let isCrossRepository: Bool
                let mergeCommit: Commit?
            }
            guard let value = try? JSONDecoder().decode(Response.self, from: data),
                  value.headRefOid == head, value.headRefName == source,
                  value.baseRefName == target, !value.isCrossRepository else { return nil }
            if value.state == "OPEN" { return .open }
            if value.state == "CLOSED", value.mergeCommit == nil { return .closedWithoutMerge }
            guard value.state == "MERGED" else { return nil }
            merge = value.mergeCommit?.oid
        case .gitlab:
            struct Response: Decodable {
                let state: String
                let sha: String
                let source_branch: String
                let target_branch: String
                let source_project_id: Int
                let target_project_id: Int
                let merge_commit_sha: String?
            }
            guard let value = try? JSONDecoder().decode(Response.self, from: data),
                  value.sha == head, value.source_branch == source,
                  value.target_branch == target, value.source_project_id == value.target_project_id else { return nil }
            if value.state == "opened" { return .open }
            if value.state == "closed", value.merge_commit_sha == nil { return .closedWithoutMerge }
            guard value.state == "merged" else { return nil }
            merge = value.merge_commit_sha
        case .gitea:
            return nil
        }
        guard let merge, [40, 64].contains(merge.utf8.count),
              merge.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else { return nil }
        return .merged(merge)
    }

    /// A retry a minute after a failure that clears by itself, rather than at the sweep
    /// five minutes on: the forge finishing its checks, a remote that moved, a push that
    /// timed out. One is pending per chat at a time.
    private func scheduleHydraMergeRetry(of leadID: UUID) {
        guard let runtime = existingRuntime(for: leadID), !runtime.hasHydraMergeRetryPending else { return }
        runtime.hasHydraMergeRetryPending = true
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(60))
            guard let self else { return }
            self.existingRuntime(for: leadID)?.hasHydraMergeRetryPending = false
            await self.autoMergeHydraWork(of: leadID)
        }
    }

    /// Whether glab's output is an authentication refusal: the 401 the merge used to fail with.
    private static func isGitLabAuthFailure(_ result: ShellResult) -> Bool {
        let text = (result.output + "\n" + result.errorOutput).lowercased()
        return text.contains("401") || text.contains("unauthorized")
            || (text.contains("authentication") && (text.contains("failed") || text.contains("expired") || text.contains("invalid") || text.contains("required")))
    }

    /// The merge request's page in forge output, prioritizing pull/merge request URLs over CLI banners.
    private static func hydraMergeRequestURL(from result: ShellResult) -> URL? {
        let text = result.output + "\n" + result.errorOutput
        if let prURL = Git.pullRequestURL(in: text) {
            return prURL
        }
        let match = text.firstMatch(of: #/https://\S+/#)
        return match.flatMap { URL(string: String($0.output)) }
    }

    /// The files a lead's job changed, gathered three ways because no one way sees them
    /// all:
    ///
    /// - the turns of this job, meaning the ones no merge has taken yet, and the paths
    ///   they reported;
    /// - the heads that worked alongside those turns: what a Swarm-run head landed, and,
    ///   for a head the provider runs inside the lead's own session, the edits its own
    ///   timeline reported. A native head works in this very checkout and lands nothing,
    ///   so without its timeline its files are simply missing and the branch goes out
    ///   half-written;
    /// - and, where the first of those turns left a checkpoint, whatever else the checkout
    ///   holds that it did not then, less whatever was already uncommitted at the time.
    ///   That catches the edits no tool reported, a head writing through a shell say, and
    ///   costs nothing for a file whose content matches HEAD anyway.
    ///
    /// Paths outside the checkout are dropped rather than passed on: a lead writes to its
    /// own memory files, and `git add -A -- <path>` on one of those fails outright and
    /// takes the whole merge with it.
    private func hydraWork(of leadID: UUID, runtime: ThreadRuntime, checkout: String, git: Git, projectID: UUID, leadCheckout: String, leadProjectID: UUID, sweepsCheckout: Bool) async -> HydraWork {
        let turns = runtime.hydraUnmergedTurns
        var reported: [String] = turns.flatMap { $0.touchedPaths ?? [] }
        // What this job's own tools and landings wrote, as opposed to what its turns saw
        // change on disk: a file another chat also claims goes out here only when this
        // job edited it itself.
        var edited: [String] = []
        var inheritedLandedPaths = Set<String>()
        let ancestors = handoffAncestors(of: leadID)
        // A head counts until a merge has taken its work (see `HydraHeadInfo.mergedAt`),
        // and only that explicit mark proves a merge took it: a lead turn's `hydraMerged`
        // flag is bookkeeping, and a turn falsely booked spent would let a timestamp
        // shortcut discard a head whose files were still in the checkout. A head from
        // before the mark existed that already went out settles below instead, where the
        // gathering finds its paths unchanged from HEAD.
        var headPaths: [(id: UUID, name: String, index: Int, task: String, paths: [String])] = []
        for head in hydraUnmergedTeam(of: leadID) {
            guard let info = head.hydra, info.mergedAt == nil,
                  info.landing?.patchPath == nil, info.landing?.error == nil else { continue }
            // The checkout the head's work landed in: the chat's own for a head in its
            // project, that project's for a head sent elsewhere. A path the head's tools
            // reported lies in its own copy of that checkout and stands for the same path
            // there; a landing path is relative to it already. Anchored at that checkout,
            // a path resolves against this pass's checkout or counts as outside it, so a
            // head's work in another project reaches that project's merge instead of
            // reading as this project's, and its copy never shows up as a stray folder.
            let headRoot = Self.hydraHeadRoot(
                for: head,
                leadCheckout: leadCheckout,
                leadProjectID: leadProjectID,
                projectPath: project(head.projectID)?.path
            )
            func anchored(_ path: String) -> String {
                Self.anchoredHydraPath(path, head: head, root: headRoot)
            }
            var own: [String] = []
            var seen = Set<String>()
            let isInheritedHead = head.parentThreadID.map { ancestors.contains($0) } == true
            func collect(_ path: String) {
                guard !path.isEmpty, let relative = TouchedPaths.relative(anchored(path), root: checkout), seen.insert(relative).inserted else { return }
                own.append(relative)
                if isInheritedHead { inheritedLandedPaths.insert(relative) }
            }
            for file in info.landing?.files ?? [] { collect(file.path) }
            reported += (info.landing?.files ?? []).map { anchored($0.path) }
            edited += (info.landing?.files ?? []).map { anchored($0.path) }
            // A head's timeline runs to megabytes. One still open is read as it is; one
            // that has gone cold is decoded off the main actor rather than brought back
            // as a runtime, which would parse the whole history on the main thread for
            // every head of the team, one after another, while the chat sits frozen.
            let items: [TimelineItem]
            if let live = existingRuntime(for: head.id) {
                items = live.entries.map(\.item)
            } else {
                let headID = head.id
                items = await Task.detached(priority: .utility) { Storage.decodeDocument(headID)?.items ?? [] }.value
            }
            for item in items {
                guard case .tool(let call) = item.content else { continue }
                reported += call.edits.map { anchored($0.path) }
                edited += call.edits.map { anchored($0.path) }
                for edit in call.edits { collect(edit.path) }
            }
            headPaths.append((head.id, HydraRoster.persona(at: info.index).name, info.index, TextCleanup.singleLine(info.task, limit: 120), own))
        }

        // The lead's own tool edits, from its timeline: a lead works in any sidebar project
        // too, and a path it wrote outside its checkout is that project's share of the merge.
        // Its turns' `touchedPaths` hold only what lies inside the checkout.
        let unmerged = Set(turns.map(\.id))
        for entry in runtime.entries where entry.item.turnID.map(unmerged.contains) == true {
            guard case .tool(let call) = entry.item.content else { continue }
            for edit in call.edits {
                let trimmed = edit.path.trimmed
                guard !trimmed.isEmpty else { continue }
                let path = trimmed.hasPrefix("/") || trimmed.hasPrefix("~") || trimmed.contains("://")
                    ? trimmed
                    : (leadCheckout as NSString).appendingPathComponent(trimmed)
                reported.append(path)
                edited.append(path)
            }
        }

        var paths = Set<String>()
        var outside = Set<String>()
        for path in reported where !path.isEmpty && !TouchedPaths.isBuildOutput(path) {
            if let relative = TouchedPaths.relative(path, root: checkout) {
                paths.insert(relative)
            } else {
                outside.insert(path)
            }
        }

        // Files another chat's team put in this same checkout that no merge has taken
        // yet: that chat's merge carries them, never this one's. Without this, the
        // sweep below took a sibling's landed files along, and the sibling's own merge
        // then found nothing left and said nothing.
        //
        // Two sets come back. Every reservation keeps the sweep off a sibling's file this
        // merge has no record of. The blocking claims are the reservations that also hold
        // this job: a file only a finished, idle sibling job ranks behind this one owns is
        // settled by the ordering instead, and this job's own record of it may go out (see
        // `siblingOwnedPaths`).
        let ownershipEvidence = hydraHeadOwnershipEvidence(
            for: leadID,
            in: checkout,
            leadCheckout: leadCheckout,
            leadProjectID: leadProjectID
        )
        let siblingFiles = siblingOwnedPaths(in: checkout, projectID: projectID, excluding: leadID)
        let siblingClaims = Set(siblingFiles.reserved.keys)
        let blockingClaims = siblingFiles.blocking
        let ownEdits = Set(edited.compactMap { TouchedPaths.relative($0, root: checkout) })
        var unverified = paths.subtracting(ownEdits).subtracting(siblingClaims)
        var baseDirtyPaths = Set<String>()
        if sweepsCheckout, let base = turns.first?.baseCheckpoint, await git.hasCommits(),
           let alreadyDirty = try? await git.changedPaths(from: "HEAD", to: base) {
            baseDirtyPaths = Set(alreadyDirty)
            let safeExemptions = inheritedLandedPaths.union(ownershipEvidence.cleanLandedPaths)
            unverified.formUnion(paths.subtracting(safeExemptions).intersection(alreadyDirty))
        }
        if sweepsCheckout, turns.first?.baseCheckpoint != nil {
            unverified.formUnion(paths.intersection(ownershipEvidence.preLandingDirtyPaths).intersection(baseDirtyPaths))
        } else {
            unverified.formUnion(paths.intersection(ownershipEvidence.preLandingDirtyPaths))
        }
        paths.formIntersection(ownEdits)
        paths.subtract(Set(blockingClaims.keys))
        paths.subtract(unverified)
        if !paths.isEmpty {
            let contended = await hasSharedSiblingContention(in: checkout, excluding: leadID)
            let resolution = HydraMergeOwnership.checkpointGroups(
                for: paths.sorted(),
                lastTurnEndCheckpoint: sweepsCheckout ? turns.last?.endCheckpoint : nil,
                lastTurnCompletedAt: sweepsCheckout ? turns.last?.completedAt : nil,
                landedHeads: ownershipEvidence.landedHeads
            )
            var checkpointVerified = Set<String>()
            if !contended {
                for (checkpoint, groupPaths) in resolution.groups where !groupPaths.isEmpty {
                    if (try? await git.hasReviewableChanges(paths: groupPaths, at: checkpoint)) == true {
                        checkpointVerified.formUnion(groupPaths)
                    }
                }
            }
            let failedPaths = paths.subtracting(checkpointVerified)
            unverified.formUnion(failedPaths)
            paths = checkpointVerified
        }
        paths = paths.filter { !TouchedPaths.isBuildOutput($0) }
        paths.subtract(await git.ignoredPaths(among: paths.sorted()))
        let tracked = await git.trackedPaths(among: paths.sorted())
        let fileManager = FileManager.default
        let checkoutURL = URL(fileURLWithPath: checkout)
        let missing = Set(paths.filter { path in
            !fileManager.fileExists(atPath: checkoutURL.appendingPathComponent(path).path) && !tracked.contains(path)
        })
        paths.subtract(missing)
        let heads = headPaths.map { entry in
            HydraMergeHead(name: entry.name, index: entry.index, task: entry.task, files: entry.paths.filter { paths.contains($0) })
        }
        // What this merge settles: every turn and head of the job. A file left to another
        // chat goes out with that chat's merge, not this one's.
        return (paths.sorted(), unverified.sorted(), turns.map(\.id), headPaths.map(\.id), outside.sorted(), heads)
    }

    /// Files another chat's team put or is still putting in this same checkout that no
    /// merge has taken yet, each mapped to the chat that holds it, split in two: every
    /// reservation, and the claims that hold this job outright. That chat's own merge
    /// carries them, never this one's, so the checkout sweep in `hydraWork` keeps every
    /// reservation out of a merge the same way.
    ///
    /// A claim holds - `blocking` - unless it is a file only a finished, idle, eligible
    /// competing job ranks behind this one owns (`hydraIsFinishedIdleEligible`,
    /// `hydraRanksAfter`): two finished jobs that recorded the same files used to hold
    /// each other for good, and nothing said so. One ordering by lead UUID settles which
    /// of them takes a contested file, so the earliest job keeps priority and every job
    /// reads the same order. Active work, a job that has not completed after an
    /// interruption, a failed head's partial work, and a pending landing keep their hold.
    ///
    /// A claim stands only while the chat that made it can still land its work
    /// (`canStillMerge`). A head left unmarked by an older merge - its lead merged again
    /// since, or the job is long over - used to go on claiming its files forever, and
    /// every chat that later touched one of them went out empty, without a word.
    private func siblingOwnedPaths(in checkout: String, projectID: UUID, excluding leadID: UUID) -> (reserved: [String: String], blocking: [String: String]) {
        let ancestors = handoffAncestors(of: leadID)
        let team = Set(hydraUnmergedTeam(of: leadID).map(\.id))
        var reserved: [String: String] = [:]
        var blocking: [String: String] = [:]
        func reserve(_ path: String, owner: String, blocks: Bool) {
            guard let relative = TouchedPaths.relative(path, root: checkout) else { return }
            reserved[relative] = owner
            if blocks { blocking[relative] = owner }
        }
        for other in threads where other.id != leadID && other.projectID == projectID && !team.contains(other.id) && !ancestors.contains(other.id) {
            if other.isHydraHead {
                if let parentID = other.parentThreadID, ancestors.contains(parentID) { continue }
                guard let info = other.hydra, info.mergedAt == nil else { continue }
                // A head still out has files coming whatever its lead is doing; a head
                // that has finished holds them only for a lead that can still land them.
                let parent = other.parentThreadID.flatMap { thread($0) }
                guard info.status == .running || parent.map(canStillMerge) == true else { continue }
                // A running head is active work and a stopped or failed one left partial
                // work behind: both hold whatever their lead is doing. Only a completed
                // head whose lead is a finished, idle, eligible competitor ranking behind
                // this job loses its hold to the ordering.
                let rankedOut = info.status == .completed
                    && parent.map { hydraRanksAfter($0, leadID) && hydraIsFinishedIdleEligible($0) } == true
                for file in info.landing?.files ?? [] {
                    reserve(file.path, owner: parent?.title ?? other.title, blocks: !rankedOut)
                }
            } else if let live = existingRuntime(for: other.id) {
                // A later completed turn finishes the resumed job, including its
                // earlier interrupted edits. Without one, readiness remains false
                // and those partial edits keep their hold.
                let rankedOut = hydraRanksAfter(other, leadID) && hydraIsFinishedIdleEligible(other)
                for turn in live.hydraUnmergedTurns where canStillMerge(other) || turn.status != .completed {
                    for path in turn.touchedPaths ?? [] {
                        reserve(path, owner: other.title, blocks: !rankedOut)
                    }
                }
            }
        }
        return (reserved, blocking)
    }

    private struct HydraHeadOwnershipEvidence {
        var cleanLandedPaths: Set<String>
        var preLandingDirtyPaths: Set<String>
        var landedHeads: [HydraMergeOwnership.LandedHeadEvidence]
    }

    private static func hydraHeadRoot(
        for head: ChatThread,
        leadCheckout: String,
        leadProjectID: UUID,
        projectPath: String?
    ) -> String {
        head.projectID == leadProjectID ? leadCheckout : (projectPath ?? leadCheckout)
    }

    private static func anchoredHydraPath(_ path: String, head: ChatThread, root: String) -> String {
        let trimmed = path.trimmed
        guard !trimmed.isEmpty else { return "" }
        if let copy = head.worktreePath, let inCopy = TouchedPaths.relative(trimmed, root: copy) {
            return (root as NSString).appendingPathComponent(inCopy)
        }
        if trimmed.hasPrefix("/") || trimmed.hasPrefix("~") || trimmed.contains("://") { return trimmed }
        return (root as NSString).appendingPathComponent(trimmed)
    }

    private func hydraHeadOwnershipEvidence(
        for leadID: UUID,
        in checkout: String,
        leadCheckout: String,
        leadProjectID: UUID
    ) -> HydraHeadOwnershipEvidence {
        let sortedHeads = hydraUnmergedTeam(of: leadID).sorted { lhs, rhs in
            let leftDate = lhs.hydra?.landing?.landedAt ?? .distantFuture
            let rightDate = rhs.hydra?.landing?.landedAt ?? .distantFuture
            if leftDate != rightDate { return leftDate < rightDate }
            return (lhs.hydra?.index ?? 0) < (rhs.hydra?.index ?? 0)
        }
        var cleanLandedPaths = Set<String>()
        var preLandingDirtyPaths = Set<String>()
        var landedHeads: [HydraMergeOwnership.LandedHeadEvidence] = []

        for head in sortedHeads {
            guard let info = head.hydra, info.mergedAt == nil,
                  let landing = info.landing, landing.patchPath == nil, landing.error == nil else { continue }
            let headRoot = Self.hydraHeadRoot(
                for: head,
                leadCheckout: leadCheckout,
                leadProjectID: leadProjectID,
                projectPath: project(head.projectID)?.path
            )
            let landedRel = landing.files.compactMap {
                TouchedPaths.relative(Self.anchoredHydraPath($0.path, head: head, root: headRoot), root: checkout)
            }
            let unexemptedPreDirty: Set<String>
            if landing.preLandingDirtyPaths == nil, landing.landedCheckpoint != nil {
                // Fail closed when a checkpointed landing has missing pre-landing dirtiness evidence.
                unexemptedPreDirty = Set(landedRel).subtracting(cleanLandedPaths)
            } else {
                let rawDirtyBeforeLanding = Set((landing.preLandingDirtyPaths ?? []).compactMap {
                    TouchedPaths.relative(Self.anchoredHydraPath($0, head: head, root: headRoot), root: checkout)
                })
                unexemptedPreDirty = rawDirtyBeforeLanding.subtracting(cleanLandedPaths)
            }
            preLandingDirtyPaths.formUnion(unexemptedPreDirty)

            let cleanPathsForHead = Set(landedRel).subtracting(unexemptedPreDirty)
            if landing.landed && landing.conflicts.isEmpty {
                cleanLandedPaths.formUnion(cleanPathsForHead)
            }
            if let checkpoint = landing.landedCheckpoint, !landedRel.isEmpty {
                landedHeads.append(
                    HydraMergeOwnership.LandedHeadEvidence(
                        files: landedRel,
                        landedCheckpoint: checkpoint,
                        landedAt: landing.landedAt,
                        cleanBasePaths: cleanPathsForHead
                    )
                )
            }
        }
        return HydraHeadOwnershipEvidence(
            cleanLandedPaths: cleanLandedPaths,
            preLandingDirtyPaths: preLandingDirtyPaths,
            landedHeads: landedHeads
        )
    }

    private func hasSharedSiblingContention(in checkout: String, excluding leadID: UUID) async -> Bool {
        let ancestors = handoffAncestors(of: leadID)
        let team = Set(hydraUnmergedTeam(of: leadID).map(\.id))
        let cutoff = Date.now.addingTimeInterval(-Self.hydraMergeWindow)
        var siblings: [HydraMergeOwnership.SiblingCheckoutActivity] = []
        var coldCandidateIDs: [(id: UUID, effectiveCheckout: String)] = []
        for other in threads where other.id != leadID && !team.contains(other.id) && !ancestors.contains(other.id) {
            let live = existingRuntime(for: other.id)
            if other.isHydraHead {
                if let parentID = other.parentThreadID, ancestors.contains(parentID) { continue }
                let parentCheckout = other.parentThreadID.flatMap { parentID -> String? in
                    guard let parent = thread(parentID) else { return nil }
                    return parent.worktreePath ?? project(parent.projectID)?.path
                }
                guard let effectiveCheckout = other.worktreePath ?? parentCheckout ?? project(other.projectID)?.path else { continue }
                let isLanding = other.hydra?.landingStartedAt != nil && other.hydra?.landingFinishedAt == nil
                let isRunningLocal = other.worktreePath == nil && (live?.isRunning ?? (other.hydra?.status == .running))
                guard isLanding || isRunningLocal else { continue }
                siblings.append(
                    HydraMergeOwnership.SiblingCheckoutActivity(
                        effectiveCheckout: isLanding ? (parentCheckout ?? effectiveCheckout) : effectiveCheckout,
                        isRunning: true,
                        hasInterruptedLocalEdits: false
                    )
                )
            } else {
                guard let effectiveCheckout = other.worktreePath ?? project(other.projectID)?.path else { continue }
                let isRunning = (live?.isRunning == true) || (live?.isHydraMerging == true) || (other.lastStatus == .running)
                let hasInterruptedLocalEdits: Bool
                if let live {
                    hasInterruptedLocalEdits = live.hydraUnmergedTurns.contains(where: { $0.status != .completed })
                } else {
                    hasInterruptedLocalEdits = false
                    if !other.isArchived, other.updatedAt > cutoff, other.lastStatus != .completed {
                        coldCandidateIDs.append((other.id, effectiveCheckout))
                    }
                }
                siblings.append(
                    HydraMergeOwnership.SiblingCheckoutActivity(
                        effectiveCheckout: effectiveCheckout,
                        isRunning: isRunning,
                        hasInterruptedLocalEdits: hasInterruptedLocalEdits
                    )
                )
            }
        }
        if HydraMergeOwnership.hasSharedCheckoutContention(checkout: checkout, siblings: siblings) {
            return true
        }
        for candidate in coldCandidateIDs {
            guard HydraMergeOwnership.hasSharedCheckoutContention(
                checkout: checkout,
                siblings: [.init(effectiveCheckout: candidate.effectiveCheckout, isRunning: true, hasInterruptedLocalEdits: true)]
            ) else { continue }
            let candidateID = candidate.id
            let hasInterruptedUnmergedTurns = await Task.detached(priority: .utility) {
                guard let doc = Storage.decodeDocument(candidateID) else { return false }
                return doc.turns.contains {
                    $0.status != .completed && !$0.hydraMerged && !($0.touchedPaths ?? []).isEmpty
                }
            }.value
            if hasInterruptedUnmergedTurns {
                return true
            }
        }
        return false
    }

    /// Whether a lead is a finished job that can still land its own work and so takes part
    /// in the ordering between competing jobs: idle and not merging, every head in, no
    /// landing still being written, its last turn completed, and unmerged work that the
    /// resume sweep can still pick up. A stopped or failed head whose work was kept as a
    /// patch keeps the whole job out, so its partial files stay protected.
    private func hydraIsFinishedIdleEligible(_ lead: ChatThread) -> Bool {
        guard hydraIsOn(lead), let live = existingRuntime(for: lead.id) else { return false }
        guard live.isReadyForHydraMerge, !live.isHydraMerging,
              !hydraHasPendingLanding(lead.id) else { return false }
        return canStillMerge(lead)
    }

    /// Whether a head's work is still on its way into the checkout: files that have not
    /// gone in cleanly, which is how a stopped or failed head keeps its partial work as a
    /// patch. A head that changed nothing carries no files and no work to wait for.
    func hydraHasPendingLanding(_ leadID: UUID) -> Bool {
        hydraTeam(of: leadID).contains { head in
            guard let info = head.hydra, info.mergedAt == nil, let landing = info.landing else { return false }
            return !landing.files.isEmpty && !landing.landed
        }
    }

    /// One stable total ordering across every project, by lead UUID: the earliest job
    /// keeps priority and every job reads the same order, so a contested file is never
    /// settled by a different winner than its neighbours.
    private func hydraRanksAfter(_ lead: ChatThread, _ other: UUID) -> Bool {
        lead.id.uuidString > other.uuidString
    }

    /// Active work keeps its claims regardless of age. Completed head landings stop
    /// reserving files when their idle lead is no longer eligible for recovery.
    private func canStillMerge(_ lead: ChatThread) -> Bool {
        let live = existingRuntime(for: lead.id)
        if let live, live.phase != .idle || live.isHydraMerging { return true }
        guard !lead.isArchived, hydraIsOn(lead),
              lead.updatedAt > Date.now.addingTimeInterval(-Self.hydraMergeWindow) else { return false }
        // Landed head work no merge has taken keeps the claim alive the same way an
        // unmerged turn does: this is the eligibility `resumeHydraMerges` uses.
        let landedHeadWork = hydraUnmergedTeam(of: lead.id).contains { $0.hydra.map { $0.mergedAt == nil && ($0.landing?.landed ?? false) } ?? false }
        guard let live else { return lead.lastStatus == .completed }
        return live.turns.last?.status == .completed && (!live.hydraUnmergedTurns.isEmpty || landedHeadWork)
    }

    func hydraWorkForTesting(of leadID: UUID) async -> HydraWork {
        guard let lead = thread(leadID), let project = project(lead.projectID) else {
            return ([], [], [], [], [], [])
        }
        let checkout = lead.worktreePath ?? project.path
        return await hydraWork(
            of: leadID,
            runtime: runtime(for: leadID),
            checkout: checkout,
            git: Git(checkout),
            projectID: project.id,
            leadCheckout: checkout,
            leadProjectID: project.id,
            sweepsCheckout: true
        )
    }

    /// The commit message: written by the text engine from the patch, like the commit
    /// sheet's, else the chat's title over the heads' tasks.
    private func commitMessage(for lead: ChatThread, files: [DiffFile], patch: String, directory: String) async -> String {
        if let engine = textEngine(preferring: lead.provider) {
            let summary = files.map { "\($0.change == .added ? "A" : ($0.change == .deleted ? "D" : "M")) \($0.path)" }.joined(separator: "\n")
            if let text = await TextGeneration.commitMessage(
                summary: summary,
                patch: patch,
                instructions: settings.commitInstructions,
                engine: engine,
                directory: URL(fileURLWithPath: directory)
            ), !text.isEmpty {
                return text
            }
        }
        var lines = [lead.title == ChatThread.untitled ? "Hydra: the team's work" : lead.title, ""]
        for head in hydraTeam(of: lead.id) {
            guard let info = head.hydra, !info.task.isEmpty else { continue }
            lines.append("- \(info.persona.name): \(TextCleanup.singleLine(info.task, limit: 100))")
        }
        return lines.joined(separator: "\n").trimmed
    }

    /// The request's description: what the team did and how the lead summed it up.
    private func mergeRequestBody(for lead: ChatThread, files: [DiffFile], through: Set<UUID>, runtime: ThreadRuntime) -> String {
        var lines = ["Opened by Ensembyte once its Hydra team finished.", ""]
        let heads = hydraTeam(of: lead.id).compactMap(\.hydra).filter { !$0.task.isEmpty }
        if !heads.isEmpty {
            lines.append("## Heads")
            for info in heads {
                var line = "- **\(info.persona.name)**: \(TextCleanup.singleLine(info.task, limit: 120))"
                if let landing = info.landing, !landing.files.isEmpty {
                    line += " (\(landing.files.count == 1 ? "1 file" : "\(landing.files.count) files"))"
                }
                lines.append(line)
            }
            lines.append("")
        }
        var replyText: String?
        if let lastEntry = runtime.entries.last(where: { entry in
            entry.kind == .assistant && entry.item.turnID.map(through.contains) == true
        }) {
            if case .assistant(let message) = lastEntry.item.content {
                replyText = message.text.trimmed
            }
        }
        if let reply = replyText, !reply.isEmpty {
            lines.append("## The lead's summary")
            lines.append(reply.count > 2_000 ? String(reply.prefix(2_000)) + "…" : reply)
            lines.append("")
        }
        lines.append("## Files")
        lines += files.map { "- `\($0.path)` (+\($0.additions) −\($0.deletions))" }
        return lines.joined(separator: "\n")
    }

    /// The chat's own branch: the same on every try, so a retry after a failed merge
    /// updates the request it opened. A fresh name per try opened a new request every
    /// five minutes for one job (ten of them, all conflicting, on September 22).
    private static func hydraBranchName(for lead: ChatThread) -> String {
        let title = lead.title == ChatThread.untitled ? "team" : lead.title
        var slug = title.lowercased().map { $0.isLetter || $0.isNumber ? String($0) : "-" }.joined()
        while slug.contains("--") { slug = slug.replacingOccurrences(of: "--", with: "-") }
        slug = slug.trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        if slug.count > 40 { slug = String(slug.prefix(40)).trimmingCharacters(in: CharacterSet(charactersIn: "-")) }
        let suffix = String(lead.id.uuidString.lowercased().prefix(6))
        return "hydra/\(slug.isEmpty ? "team" : slug)-\(suffix)"
    }

    /// The files among `paths` that hold a three-way merge's conflict markers: a line that
    /// opens with `<<<<<<< ` and one that opens with `>>>>>>> `. Read off the main actor;
    /// a file that is gone (a deletion the team made) or too large to be source is skipped.
    private nonisolated static func pathsWithConflictMarkers(_ paths: [String], in checkout: String) async -> [String] {
        await Task.detached(priority: .utility) {
            let root = URL(fileURLWithPath: checkout)
            let opening = Data("\n<<<<<<< ".utf8)
            let closing = Data("\n>>>>>>> ".utf8)
            return paths.filter { path in
                let url = root.appendingPathComponent(path)
                guard let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize, size <= 4_000_000,
                      let data = try? Data(contentsOf: url) else { return false }
                let body = Data([0x0A]) + data
                return body.range(of: opening) != nil && body.range(of: closing) != nil
            }
        }.value
    }

    private func recordHydraSettlement(leadID: UUID, runtime: ThreadRuntime) {
        guard hydraUnmergedFileCount(of: leadID) == 0 else { return }
        runtime.recordHydraMerge(HydraMergeRecord(at: .now, outcome: .settled, project: nil, label: nil, url: nil, files: 0, detail: nil))
        note(leadID, "Hydra has no files left to merge.", "The checkout has no remaining changes from this job to send. No new merge request was needed.")
    }

    func notifyHydraUpdateForTesting(leadID: UUID, title: String, body: String, cue: SoundCueKind = .hydraUpdate) {
        note(leadID, title, body, cue: cue)
    }

    /// A note from Hydra in the lead's timeline, and word of it when the chat is out of view.
    private func note(_ leadID: UUID, _ title: String, _ body: String, cue: SoundCueKind = .hydraUpdate) {
        // The note lands under the id the merging pill has been drawn with, so the timeline
        // keeps one row from the first stage to the outcome; the id is spent here, so a
        // second note in the same run would get one of its own.
        let runtime = existingRuntime(for: leadID)
        let id = runtime?.hydraMergeNoteID
        runtime?.hydraMergeNoteID = nil
        runtime?.appendHydraNote(title + "\n" + body, id: id)
        let chimed = playSoundCue(cue)
        let onScreen = selectedThreadID == leadID
        guard !(NSApp.isActive && onScreen) else { return }
        updateThread(leadID) { $0.hasUnread = true }
        updateDockBadge()
        if settings.notifyWhenFinished, thread(leadID) != nil {
            let event: ThreadNotification = cue == .error ? .failed : .hydraUpdate
            notify(threadID: leadID, event: event, sound: notificationSound(for: cue, chimed: chimed))
        }
    }
}

/// Why a Hydra merge request could not be opened on GitLab.
private enum HydraMergeRequestError: LocalizedError {
    /// glab is not signed in, or GitLab answered 401: the token is missing or expired.
    case gitLabAuth(host: String, branch: String, detail: String)

    var errorDescription: String? {
        switch self {
        case .gitLabAuth(let host, let branch, let detail):
            return "GitLab refused the login (401 Unauthorized) for \(host): the token glab signs in with is missing or expired.\n\n\(detail)\n\nSign back in with `glab auth login --hostname \(host)` (or export a valid GITLAB_TOKEN), then ask for the merge again. The branch `\(branch)` is already pushed, so the team's work is safe."
        }
    }
}
