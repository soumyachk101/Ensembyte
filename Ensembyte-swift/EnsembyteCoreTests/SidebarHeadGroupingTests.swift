/**
 * [INPUT]: Builds synthetic Hydra head threads and temporary preference suites.
 * [OUTPUT]: Tests provider grouping, connector end flags, and bounded fold persistence.
 * [POS]: Covers the sidebar's thread-mode head groups without a SwiftUI host.
 * [PROTOCOL]: Update this header on change, then check AGENTS.md
 */

import Foundation
import XCTest
@testable import Ensembyte

final class SidebarHeadGroupingTests: XCTestCase {
    private let projectID = UUID()

    func testGroupsHeadsByProviderInOrderedHeadOrder() {
        let codexRunning = head(provider: .codex, status: .running, created: 30)
        let claudeRunning = head(provider: .claude, status: .running, created: 20)
        let codexFinished = head(provider: .codex, status: .completed, created: 40)
        let claudeFinished = head(provider: .claude, status: .completed, created: 10)
        let groups = SidebarHeadGrouping.groups(in: [claudeFinished, codexFinished, claudeRunning, codexRunning])

        XCTAssertEqual(groups.map(\.provider), [.codex, .claude])
        XCTAssertEqual(groups[0].heads.map(\.id), [codexRunning.id, codexFinished.id])
        XCTAssertEqual(groups[1].heads.map(\.id), [claudeRunning.id, claudeFinished.id])
    }

    func testConnectorEndsOnTheLastRowStillShown() {
        let plain = head(provider: .codex, status: .completed, created: 1)
        var plainHelper = plain
        plainHelper.hydra = nil
        let codexRunning = head(provider: .codex, status: .running, created: 30)
        let claudeRunning = head(provider: .claude, status: .running, created: 20)
        let codexFinished = head(provider: .codex, status: .completed, created: 40)
        let heads = [codexRunning, claudeRunning, codexFinished]

        let open = SidebarHeadGrouping.threadModeRows(plain: [plainHelper], heads: heads) { _ in false }
        XCTAssertEqual(open, [
            .plain(plainHelper.id, isLast: false),
            .group(provider: .codex, count: 2, endsConnector: false),
            .head(codexRunning.id, isLast: false),
            .head(codexFinished.id, isLast: false),
            .group(provider: .claude, count: 1, endsConnector: false),
            .head(claudeRunning.id, isLast: true),
        ])

        let claudeFolded = SidebarHeadGrouping.threadModeRows(plain: [plainHelper], heads: heads) { $0 == .claude }
        XCTAssertEqual(claudeFolded, [
            .plain(plainHelper.id, isLast: false),
            .group(provider: .codex, count: 2, endsConnector: false),
            .head(codexRunning.id, isLast: false),
            .head(codexFinished.id, isLast: false),
            .group(provider: .claude, count: 1, endsConnector: true),
        ])

        let bothFolded = SidebarHeadGrouping.threadModeRows(plain: [plainHelper], heads: heads) { _ in true }
        XCTAssertEqual(bothFolded.compactMap { headID($0) }, [])
        XCTAssertEqual(endingRows(in: bothFolded).count, 1)
        guard case .group(provider: .claude, count: 1, endsConnector: true) = bothFolded.last else {
            return XCTFail("A folded tail group ends the connector on its header")
        }
    }

    func testPlainHelperWithNoHeadsEndsTheConnector() {
        let plain = head(provider: .grok, status: .completed, created: 1)
        var helper = plain
        helper.hydra = nil
        XCTAssertEqual(
            SidebarHeadGrouping.threadModeRows(plain: [helper], heads: []) { _ in false },
            [.plain(helper.id, isLast: true)]
        )
    }

    func testItemIDIsStablePerParentAndProvider() {
        let parent = UUID()
        XCTAssertEqual(
            SidebarHeadGrouping.itemID(parent: parent, provider: .codex),
            "head-group-\(parent.uuidString)-codex"
        )
        XCTAssertNotEqual(
            SidebarHeadGrouping.itemID(parent: parent, provider: .codex),
            SidebarHeadGrouping.itemID(parent: parent, provider: .claude)
        )
        XCTAssertNotEqual(
            SidebarHeadGrouping.itemID(parent: parent, provider: .codex),
            SidebarHeadGrouping.itemID(parent: UUID(), provider: .codex)
        )
    }

    func testLargeHeadListOmitsAFoldedProviderAndKeepsOneConnectorEnd() {
        let providers: [ProviderKind] = [.codex, .claude, .grok, .cursor]
        let heads = (0..<2_500).map { index in
            head(
                provider: providers[index % providers.count],
                status: index.isMultiple(of: 5) ? .running : .completed,
                created: TimeInterval(index)
            )
        }
        let groups = SidebarHeadGrouping.groups(in: heads)
        XCTAssertEqual(groups.flatMap(\.heads).count, heads.count)
        XCTAssertEqual(Set(groups.map(\.provider)), Set(providers))

        let rows = SidebarHeadGrouping.threadModeRows(plain: [], heads: heads) { $0 == .grok }
        let shown = Set(rows.compactMap { headID($0) })
        let grok = Set(heads.filter { $0.provider == .grok }.map(\.id))
        XCTAssertTrue(shown.isDisjoint(with: grok))
        XCTAssertEqual(shown.count, heads.count - grok.count)
        XCTAssertEqual(rows.filter { row in
            if case .group(let provider, _, _) = row { return provider == .grok }
            return false
        }.count, 1)
        XCTAssertEqual(endingRows(in: rows).count, 1)
    }

    func testRepeatedGroupingKeepsEveryHead() {
        let providers = Array(ProviderKind.allCases)
        let heads = (0..<200).map { index in
            head(
                provider: providers[index % providers.count],
                status: index.isMultiple(of: 3) ? .running : .stopped,
                created: TimeInterval(index)
            )
        }
        let expected = Set(heads.map(\.id))
        // One thread: the head array is a value, and grouping it from several
        // queues at once races the copy it makes as it sorts.
        for _ in 0..<64 {
            let groups = SidebarHeadGrouping.groups(in: heads)
            let ids = groups.flatMap(\.heads).map(\.id)
            XCTAssertEqual(ids.count, heads.count)
            XCTAssertEqual(Set(ids), expected)
        }
    }

    @MainActor
    func testCollapsedGroupPersistsAcrossANewSettingsInstance() throws {
        let suite = "sidebar-groups-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let parent = UUID()
        let settings = AppSettings(defaults: defaults)
        XCTAssertFalse(settings.isSidebarGroupCollapsed(parent: parent, provider: .claude))

        settings.toggleSidebarGroupCollapsed(parent: parent, provider: .claude)
        XCTAssertTrue(settings.isSidebarGroupCollapsed(parent: parent, provider: .claude))
        XCTAssertFalse(settings.isSidebarGroupCollapsed(parent: parent, provider: .codex))
        XCTAssertTrue(AppSettings(defaults: defaults).isSidebarGroupCollapsed(parent: parent, provider: .claude))

        settings.toggleSidebarGroupCollapsed(parent: parent, provider: .claude)
        XCTAssertFalse(AppSettings(defaults: defaults).isSidebarGroupCollapsed(parent: parent, provider: .claude))
    }

    @MainActor
    func testStoredGroupKeysDropJunkNormalizeAndCap() throws {
        let suite = "sidebar-groups-junk-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let parent = UUID()
        let valid = AppSettings.sidebarGroupKey(parent: parent, provider: .grok)
        let junk = [
            "nope",
            "\(parent.uuidString.lowercased())|grok",
            "\(UUID().uuidString)|not-a-provider",
            valid,
        ]
        defaults.set(try JSONEncoder().encode(junk), forKey: "collapsedSidebarGroups")

        let settings = AppSettings(defaults: defaults)
        XCTAssertTrue(settings.isSidebarGroupCollapsed(parent: parent, provider: .grok))
        XCTAssertEqual(settings.collapsedSidebarGroups, Set([valid]))
        let stored = try JSONDecoder().decode([String].self, from: try XCTUnwrap(defaults.data(forKey: "collapsedSidebarGroups")))
        XCTAssertEqual(stored, [valid])

        defaults.set(Data(count: 70_000), forKey: "collapsedSidebarGroups")
        let cleared = AppSettings(defaults: defaults)
        XCTAssertTrue(cleared.collapsedSidebarGroups.isEmpty)
        XCTAssertLessThanOrEqual(try XCTUnwrap(defaults.data(forKey: "collapsedSidebarGroups")).count, 64)

        var parents: [UUID] = []
        var keys: [String] = []
        for _ in 0..<513 {
            let id = UUID()
            parents.append(id)
            keys.append(AppSettings.sidebarGroupKey(parent: id, provider: .codex))
        }
        defaults.set(try JSONEncoder().encode(keys), forKey: "collapsedSidebarGroups")
        let capped = AppSettings(defaults: defaults)
        XCTAssertEqual(capped.collapsedSidebarGroups.count, 512)
        XCTAssertTrue(capped.isSidebarGroupCollapsed(parent: parents[0], provider: .codex))
        XCTAssertFalse(capped.isSidebarGroupCollapsed(parent: parents[512], provider: .codex))

        let extra = UUID()
        capped.toggleSidebarGroupCollapsed(parent: extra, provider: .claude)
        XCTAssertTrue(capped.isSidebarGroupCollapsed(parent: extra, provider: .claude))
        XCTAssertEqual(capped.collapsedSidebarGroups.count, 512)
    }

    private func head(provider: ProviderKind, status: HydraHeadInfo.Status, created: TimeInterval) -> ChatThread {
        var thread = ChatThread(
            projectID: projectID,
            provider: provider,
            model: nil,
            effort: nil,
            runtimeMode: .supervised
        )
        thread.createdAt = Date(timeIntervalSince1970: created)
        var info = HydraHeadInfo(index: 0, task: "task", kind: .ensembyte, origin: .delegated)
        info.status = status
        thread.hydra = info
        return thread
    }

    private func headID(_ row: SidebarHeadRow) -> UUID? {
        if case .head(let id, _) = row { return id }
        return nil
    }

    private func endingRows(in rows: [SidebarHeadRow]) -> [SidebarHeadRow] {
        rows.filter { row in
            switch row {
            case .plain(_, let isLast), .head(_, let isLast):
                return isLast
            case .group(_, _, let endsConnector):
                return endsConnector
            }
        }
    }
}
