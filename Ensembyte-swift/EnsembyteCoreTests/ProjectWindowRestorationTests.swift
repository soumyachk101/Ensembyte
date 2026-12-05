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
