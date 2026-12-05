/**
 * [INPUT]: Uses AppModel navigation, isolated defaults, and temporary project folders.
 * [OUTPUT]: Checks per-project selection, launch precedence, and fallback after library or workspace changes.
 * [POS]: Exercises the workspace selection entry points in the native test host.
 * [PROTOCOL]: Update this header on change, then check AGENTS.md
 */
import Foundation
import XCTest
@testable import Ensembyte

@MainActor
final class ProjectWindowRestorationTests: XCTestCase {
    func testProjectSwitchRestoresEachExplicitSelection() async throws {
        try await withProjects { model, defaults, first, second in
            let olderFirst = addThread(to: first, in: model, timestamp: 10)
            addThread(to: first, in: model, timestamp: 20)
            let olderSecond = addThread(to: second, in: model, timestamp: 30)
            let newerSecond = addThread(to: second, in: model, timestamp: 40)

            model.selectedThreadID = olderFirst.id
            model.navigateToWorkspaceProject(second.id)
            XCTAssertEqual(model.selectedThreadID, newerSecond.id)
            XCTAssertNil(model.settings.lastThreadID(in: second.id))
            XCTAssertTrue(model.navigateToWorkspaceThread(olderSecond.id, in: second.id))

            model.navigateToWorkspaceProject(first.id)
            XCTAssertEqual(model.selectedThreadID, olderFirst.id)
            model.navigateToWorkspaceProject(second.id)
            XCTAssertEqual(model.selectedThreadID, olderSecond.id)

            let reopenedSettings = AppSettings(defaults: defaults)
            XCTAssertEqual(reopenedSettings.lastThreadID(in: first.id), olderFirst.id)
            XCTAssertEqual(reopenedSettings.lastThreadID(in: second.id), olderSecond.id)
            XCTAssertTrue(model.liveRuntimes.isEmpty)
        }
    }

    func testLaunchPrefersMostRecentInterruptedTopLevelChatThenRestoresSavedChat() async throws {
        try await withProjects { model, _, first, second in
            let saved = addThread(to: first, in: model, timestamp: 10)
            let olderInterrupted = addThread(to: first, in: model, timestamp: 20) { $0.lastStatus = .interrupted }
            let interrupted = addThread(to: first, in: model, timestamp: 30) { $0.lastStatus = .interrupted }
            addThread(to: first, in: model, timestamp: 40)
            addThread(to: first, in: model, timestamp: 50) {
                $0.lastStatus = .interrupted
                $0.parentThreadID = saved.id
            }
            addThread(to: second, in: model, timestamp: 60) { $0.lastStatus = .interrupted }
            model.selectedThreadID = saved.id
            model.selectedThreadID = nil

            model.openThreadOnLaunch()
            XCTAssertEqual(model.selectedThreadID, interrupted.id)
            XCTAssertEqual(model.settings.lastThreadID(in: first.id), saved.id)

            model.updateThread(interrupted.id) { $0.lastStatus = nil }
            model.updateThread(olderInterrupted.id) { $0.lastStatus = nil }
            model.selectedThreadID = nil
            model.openThreadOnLaunch()
            XCTAssertEqual(model.selectedThreadID, saved.id)
        }
    }

    func testInvalidSavedIDsUseExistingProjectAndLaunchFallbacks() async throws {
        try await withProjects { model, _, first, second in
            let sidebarFirst = addThread(to: first, in: model, timestamp: 10) { $0.isPinned = true }
            let latest = addThread(to: first, in: model, timestamp: 20)
            let archived = addThread(to: first, in: model, timestamp: 30) { $0.isArchived = true }
            let helper = addThread(to: first, in: model, timestamp: 40) { $0.parentThreadID = latest.id }
            let panel = addThread(to: first, in: model, timestamp: 50) { $0.isInPanel = true }
            let foreign = addThread(to: second, in: model, timestamp: 60)

            for invalidID in [UUID(), archived.id, helper.id, panel.id, foreign.id] {
                model.settings.rememberProjectThread(invalidID, in: first.id)
                model.navigateToWorkspaceProject(second.id)
                model.navigateToWorkspaceProject(first.id)
                XCTAssertEqual(model.selectedThreadID, sidebarFirst.id, "Saved ID \(invalidID)")
                XCTAssertNil(model.settings.lastThreadID(in: first.id), "Stale saved ID \(invalidID) should be pruned")

                model.selectedThreadID = nil
                model.openThreadOnLaunch()
                XCTAssertEqual(model.selectedThreadID, latest.id, "Saved ID \(invalidID)")
            }
        }
    }

    func testUnavailableWorktreeUsesExistingFallbacks() async throws {
        try await withProjects { model, _, first, second in
            let saved = addThread(to: first, in: model, timestamp: 30) {
                $0.worktreePath = URL(fileURLWithPath: first.path).appending(path: "missing").path
            }
            let fallback = addThread(to: first, in: model, timestamp: 20)
            model.selectedThreadID = saved.id
            model.navigateToWorkspaceProject(second.id)
            model.navigateToWorkspaceProject(first.id)
            XCTAssertEqual(model.selectedThreadID, fallback.id)

            model.selectedThreadID = nil
            model.openThreadOnLaunch()
            XCTAssertEqual(model.selectedThreadID, fallback.id)
        }
    }

    func testProjectDeletionClearsOnlyThatProjectsSavedChat() async throws {
        try await withProjects { model, defaults, first, second in
            let kept = addThread(to: second, in: model, timestamp: 10)
            let removed = addThread(to: first, in: model, timestamp: 20)
            model.selectedThreadID = kept.id
            model.selectedThreadID = removed.id

            model.removeProject(first)

            let reopenedSettings = AppSettings(defaults: defaults)
            XCTAssertNil(reopenedSettings.lastThreadID(in: first.id))
            XCTAssertEqual(reopenedSettings.lastThreadID(in: second.id), kept.id)
            XCTAssertNil(model.selectedThreadID)
        }
    }

    func testLegacyDefaultsRestoreLastProjectsLatestChatAfterLoad() async throws {
        let workspace = try TemporaryTestWorkspace()
        defer { workspace.cleanUp() }
        let suite = "ProjectWindowRestorationTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = AppModel(settings: AppSettings(defaults: defaults))
        let project = model.addProject(at: workspace.directory)
        addThread(to: project, in: model, timestamp: 10) { $0.isPinned = true }
        let recent = addThread(to: project, in: model, timestamp: 20)
        defaults.set(project.id.uuidString, forKey: "lastProjectID")
        let legacySettings = AppSettings(defaults: defaults)
        XCTAssertEqual(legacySettings.lastProjectID, project.id)
        XCTAssertNil(legacySettings.lastThreadID(in: project.id))
        model.settings.lastProjectID = legacySettings.lastProjectID
        model.openThreadOnLaunch()
        XCTAssertNil(model.selectedThreadID)

        let loaded = await model.loadLocalLibrary()
        XCTAssertTrue(loaded)
        XCTAssertEqual(model.selectedThreadID, recent.id)
        XCTAssertNil(model.settings.lastThreadID(in: project.id))
    }

    func testPendingNotificationOpensBeforeLaunchRestoration() async throws {
        let workspace = try TemporaryTestWorkspace()
        defer { workspace.cleanUp() }
        let suite = "ProjectWindowRestorationTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = AppModel(settings: AppSettings(defaults: defaults))
        let project = model.addProject(at: workspace.directory)
        let saved = addThread(to: project, in: model, timestamp: 10)
        let destination = addThread(to: project, in: model, timestamp: 20)
        addThread(to: project, in: model, timestamp: 30) { $0.lastStatus = .running }
        model.settings.rememberProjectThread(saved.id, in: project.id)
        model.settings.lastProjectID = project.id
        model.openThreadOnLaunch()
        model.navigateFromThreadNotification(destination.id)

        let loaded = await model.loadLocalLibrary()
        XCTAssertTrue(loaded)
        XCTAssertEqual(model.selectedThreadID, destination.id)
        XCTAssertTrue(model.liveRuntimes.isEmpty)
    }

    func testPendingNotificationDismissesSettingsOnColdLaunch() async throws {
        let workspace = try TemporaryTestWorkspace()
        defer { workspace.cleanUp() }
        let suite = "ProjectWindowRestorationTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = AppModel(settings: AppSettings(defaults: defaults))
        let project = model.addProject(at: workspace.directory)
        let destination = addThread(to: project, in: model, timestamp: 20)
        SettingsNavigation.shared.present(page: .about)
        defer { SettingsNavigation.shared.dismiss() }
        XCTAssertTrue(SettingsNavigation.shared.isPresented)

        model.navigateFromThreadNotification(destination.id)
        let loaded = await model.loadLocalLibrary()
        XCTAssertTrue(loaded)
        XCTAssertEqual(model.selectedThreadID, destination.id)
        XCTAssertFalse(SettingsNavigation.shared.isPresented)
    }

    func testCandidateEvaluationDoesNotMutateSavedThreadPreference() async throws {
        try await withProjects { model, _, first, second in
            let saved = addThread(to: first, in: model, timestamp: 10)
            let archived = addThread(to: first, in: model, timestamp: 20) { $0.isArchived = true }
            let helper = addThread(to: first, in: model, timestamp: 30) { $0.parentThreadID = saved.id }
            let foreign = addThread(to: second, in: model, timestamp: 40)
            model.settings.rememberProjectThread(saved.id, in: first.id)

            for candidate in [UUID(), archived.id, helper.id, foreign.id] {
                XCTAssertNil(model.restoredProjectThreadID(candidate, in: first))
                XCTAssertEqual(model.settings.lastThreadID(in: first.id), saved.id)
            }
            XCTAssertEqual(model.restoredProjectThreadID(saved.id, in: first), saved.id)
        }
    }

    func testNavigateToWorkspaceProjectFallbackSkipsOrphanHelpersAndInaccessibleWorktrees() async throws {
        try await withProjects { model, _, first, second in
            let missingWorktree = URL(fileURLWithPath: first.path).appending(path: "missing-wt").path
            let inaccessible = addThread(to: first, in: model, timestamp: 30) {
                $0.isPinned = true
                $0.worktreePath = missingWorktree
            }
            let orphanHelper = addThread(to: first, in: model, timestamp: 40) {
                $0.isPinned = true
                $0.parentThreadID = UUID()
            }
            let accessible = addThread(to: first, in: model, timestamp: 10)

            model.navigateToWorkspaceProject(second.id)
            model.navigateToWorkspaceProject(first.id)
            XCTAssertNotEqual(model.selectedThreadID, inaccessible.id)
            XCTAssertNotEqual(model.selectedThreadID, orphanHelper.id)
            XCTAssertEqual(model.selectedThreadID, accessible.id)
        }
    }

    func testOpenThreadOnLaunchFallbackRejectsInaccessibleProjectRoot() async throws {
        let workspace = try TemporaryTestWorkspace()
        let suite = "ProjectWindowRestorationTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer {
            defaults.removePersistentDomain(forName: suite)
            workspace.cleanUp()
        }
        let model = AppModel(settings: AppSettings(defaults: defaults))
        let loaded = await model.loadLocalLibrary()
        XCTAssertTrue(loaded)
        let project = model.addProject(at: workspace.directory)
        addThread(to: project, in: model, timestamp: 10)
        model.settings.lastProjectID = project.id
        workspace.cleanUp()

        model.openThreadOnLaunch()
        XCTAssertNil(model.selectedThreadID)
    }

    func testDeletingThreadNeighborSelectionSkipsHelpersAndInaccessibleWorkspaces() async throws {
        try await withProjects { model, _, first, _ in
            let accessibleFirst = addThread(to: first, in: model, timestamp: 10)
            let current = addThread(to: first, in: model, timestamp: 20)
            _ = addThread(to: first, in: model, timestamp: 30) {
                $0.parentThreadID = UUID()
            }
            _ = addThread(to: first, in: model, timestamp: 40) {
                $0.worktreePath = URL(fileURLWithPath: first.path).appending(path: "missing-neighbor").path
            }

            model.selectedThreadID = current.id
            model.delete(current.id)
            XCTAssertEqual(model.selectedThreadID, accessibleFirst.id)
        }
    }

    func testWakeNotificationReconcilesOnlyLoadedLibraryAfterWake() async throws {
        let workspace = try TemporaryTestWorkspace()
        defer { workspace.cleanUp() }
        let suite = "ProjectWindowRestorationTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let model = AppModel(settings: AppSettings(defaults: defaults))
        let delegate = AppDelegate()
        delegate.model = model
        let center = NotificationCenter()
        var calls: [([UUID], Bool)] = []
        delegate.onWakeReconcile = { ids, afterWake in
            calls.append((ids, afterWake))
        }
        let observer = delegate.observeWakeNotifications(in: center)
        defer { center.removeObserver(observer) }

        center.post(name: NSWorkspace.didWakeNotification, object: nil)
        await Task.yield()
        XCTAssertTrue(calls.isEmpty)

        let loaded = await model.loadLocalLibrary()
        XCTAssertTrue(loaded)
        let project = model.addProject(at: workspace.directory)
        let thread = addThread(to: project, in: model, timestamp: 10)
        center.post(name: NSWorkspace.didWakeNotification, object: nil)
        for _ in 0..<20 where calls.isEmpty {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(calls.count, 1)
        XCTAssertEqual(calls.first?.0, model.threads.map(\.id))
        XCTAssertTrue(calls.first?.0.contains(thread.id) == true)
        XCTAssertEqual(calls.first?.1, true)
    }

    func testDefaultsKeepOnlyTheMostRecentlySelectedProjects() throws {
        let suite = "ProjectWindowRestorationTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = AppSettings(defaults: defaults)
        let projects = (0...128).map { _ in UUID() }
        let chat = UUID()
        for project in projects.dropLast() { settings.rememberProjectThread(chat, in: project) }
        let replacement = UUID()
        settings.rememberProjectThread(replacement, in: projects[0])
        settings.rememberProjectThread(chat, in: projects[128])

        let reopened = AppSettings(defaults: defaults)
        XCTAssertEqual(reopened.lastThreadID(in: projects[0]), replacement)
        XCTAssertNil(reopened.lastThreadID(in: projects[1]))
        XCTAssertEqual(reopened.lastThreadID(in: projects[128]), chat)
    }

    func testLaunchSkipsInterruptedThreadWithUnavailableWorktree() async throws {
        try await withProjects { model, _, first, _ in
            let fallback = addThread(to: first, in: model, timestamp: 10)
            let saved = addThread(to: first, in: model, timestamp: 20)
            let missing = URL(fileURLWithPath: first.path).appending(path: "missing-interrupted").path
            addThread(to: first, in: model, timestamp: 50) {
                $0.lastStatus = .interrupted
                $0.worktreePath = missing
            }

            model.selectedThreadID = saved.id
            model.selectedThreadID = nil
            model.openThreadOnLaunch()
            XCTAssertEqual(model.selectedThreadID, saved.id)

            model.updateThread(saved.id) { $0.worktreePath = missing }
            model.selectedThreadID = nil
            model.openThreadOnLaunch()
            XCTAssertEqual(model.selectedThreadID, fallback.id)
        }
    }

    func testDeletingOrArchivingSavedChatClearsProjectSelection() async throws {
        try await withProjects { model, defaults, first, second in
            let firstChat = addThread(to: first, in: model, timestamp: 10)
            let firstFallback = addThread(to: first, in: model, timestamp: 20)
            let secondChat = addThread(to: second, in: model, timestamp: 30)

            model.selectedThreadID = firstChat.id
            model.delete(firstChat.id)
            XCTAssertNil(model.settings.lastThreadID(in: first.id))
            XCTAssertNotEqual(model.selectedThreadID, firstChat.id)
            XCTAssertNotNil(model.selectedThreadID)

            model.selectedThreadID = secondChat.id
            model.archive(secondChat.id)
            XCTAssertNil(model.settings.lastThreadID(in: second.id))
            model.navigateToWorkspaceProject(first.id)
            XCTAssertEqual(model.selectedThreadID, firstFallback.id)

            let reopened = AppSettings(defaults: defaults)
            XCTAssertNil(reopened.lastThreadID(in: first.id))
            XCTAssertNil(reopened.lastThreadID(in: second.id))
        }
    }

    func testDefaultsDeduplicateCorruptedProjectEntriesOnLoad() throws {
        let suite = "ProjectWindowRestorationTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let projectA = UUID()
        let firstSelection = UUID()
        let duplicateSelection = UUID()
        var entries: [[String: String]] = [["projectID": projectA.uuidString, "threadID": firstSelection.uuidString]]
        for _ in 0..<130 {
            entries.append(["projectID": projectA.uuidString, "threadID": duplicateSelection.uuidString])
        }
        let projectB = UUID()
        let survivingB = UUID()
        entries.append(["projectID": projectB.uuidString, "threadID": survivingB.uuidString])
        defaults.set(try JSONSerialization.data(withJSONObject: entries), forKey: "projectThreadSelections")

        let settings = AppSettings(defaults: defaults)
        XCTAssertEqual(settings.lastThreadID(in: projectA), firstSelection)
        XCTAssertEqual(settings.lastThreadID(in: projectB), survivingB)
    }

    func testSettingsAccessibilityLabelsAndZoomResetHiding() {
        XCTAssertEqual(SettingsAccessibility.backdropOpacityLabel, "Window opacity")
        XCTAssertEqual(SettingsAccessibility.backdropOpacityResetLabel, "Reset window opacity")
        XCTAssertEqual(SettingsAccessibility.backdropOpacityValue(0.0), "0%")
        XCTAssertEqual(SettingsAccessibility.backdropOpacityValue(0.65), "65%")
        XCTAssertEqual(SettingsAccessibility.backdropOpacityValue(1.5), "100%")
        XCTAssertTrue(SettingsAccessibility.hidesZoomReset(percent: 100))
        XCTAssertFalse(SettingsAccessibility.hidesZoomReset(percent: 110))
    }

    func testHighConcurrencyProjectSwitchingAndPersistenceStaysBoundedAndIsolated() async throws {
        let suite = "ProjectWindowRestorationTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let model = AppModel(settings: AppSettings(defaults: defaults))
        let loaded = await model.loadLocalLibrary()
        XCTAssertTrue(loaded)

        let workspace = try TemporaryTestWorkspace()
        defer { workspace.cleanUp() }

        var projects: [Project] = []
        var projectChats: [UUID: [ChatThread]] = [:]
        for index in 0..<180 {
            let folder = workspace.directory.appending(path: "project-\(index)", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            let project = model.addProject(at: folder)
            projects.append(project)
            let older = addThread(to: project, in: model, timestamp: TimeInterval(index * 2))
            let newer = addThread(to: project, in: model, timestamp: TimeInterval(index * 2 + 1))
            projectChats[project.id] = [older, newer]
        }

        let firstProjectID = projects[0].id
        let readerTask = Self.startConcurrentDefaultsReaders(suiteName: suite, firstProjectID: firstProjectID)
        for step in 0..<600 {
            let project = projects[step % projects.count]
            let chats = try XCTUnwrap(projectChats[project.id])
            model.selectedThreadID = chats[step % 2].id
            let neighbor = projects[(step + 1) % projects.count]
            model.navigateToWorkspaceProject(neighbor.id)
            if step % 15 == 0 {
                model.navigateToWorkspaceProject(project.id)
                XCTAssertEqual(model.selectedThreadID, chats[step % 2].id)
            }
            if step % 100 == 0 {
                await Task.yield()
            }
        }
        try await readerTask.value

        let encoded = try XCTUnwrap(defaults.data(forKey: "projectThreadSelections"))
        let decoded = try JSONSerialization.jsonObject(with: encoded) as? [[String: String]]
        XCTAssertLessThanOrEqual(decoded?.count ?? 0, 128)
        XCTAssertLessThanOrEqual(encoded.count, 32 * 1_024)
        XCTAssertTrue(model.liveRuntimes.isEmpty)
    }

    nonisolated private static func startConcurrentDefaultsReaders(
        suiteName: String,
        firstProjectID: UUID
    ) -> Task<Void, any Error> {
        Task.detached {
            try await withThrowingTaskGroup(of: Void.self) { group in
                for _ in 0..<8 {
                    group.addTask {
                        let readerDefaults = UserDefaults(suiteName: suiteName)
                        for _ in 0..<150 {
                            if let raw = readerDefaults?.data(forKey: "projectThreadSelections") {
                                XCTAssertLessThanOrEqual(raw.count, 32 * 1_024)
                            }
                            _ = await MainActor.run {
                                guard let reopened = UserDefaults(suiteName: suiteName) else { return nil as UUID? }
                                return AppSettings(defaults: reopened).lastThreadID(in: firstProjectID)
                            }
                            try await Task.sleep(for: .microseconds(100))
                        }
                    }
                }
                try await group.waitForAll()
            }
        }
    }

    private func withProjects(
        _ exercise: (AppModel, UserDefaults, Project, Project) throws -> Void
    ) async throws {
        let first = try TemporaryTestWorkspace()
        defer { first.cleanUp() }
        let second = try TemporaryTestWorkspace()
        defer { second.cleanUp() }
        let suite = "ProjectWindowRestorationTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = AppModel(settings: AppSettings(defaults: defaults))
        let loaded = await model.loadLocalLibrary()
        XCTAssertTrue(loaded)
        let firstProject = model.addProject(at: first.directory)
        let secondProject = model.addProject(at: second.directory)
        try exercise(model, defaults, firstProject, secondProject)
    }

    @discardableResult
    private func addThread(
        to project: Project, in model: AppModel, timestamp: TimeInterval,
        configure: (inout ChatThread) -> Void = { _ in }
    ) -> ChatThread {
        var thread = ChatThread(projectID: project.id, provider: .codex, model: nil, effort: nil, runtimeMode: .supervised)
        thread.createdAt = Date(timeIntervalSince1970: timestamp)
        thread.updatedAt = thread.createdAt
        configure(&thread)
        model.insertThread(thread)
        return thread
    }
}
