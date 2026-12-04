/**
 * [INPUT]: Uses ProviderRegistry, account homes, a manual clock, and a synthetic Codex CLI.
 * [OUTPUT]: Tests separate observations, supersession, removal, selection, and bounded history.
 * [POS]: Covers observation publication through the registry and the Codex account environment.
 * [PROTOCOL]: Update this header on change, then check AGENTS.md
 */
import Foundation
import XCTest

@testable import Ensembyte

final class ProviderAccountUsageTests: XCTestCase {
    @MainActor
    func testRefreshReadsEachAccountFromItsOwnCLIHome() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let registry = fixture.registry
        let auth = try XCTUnwrap(registry.beginAccountRead(fixture.first, kind: .auth))
        registry.recordAccountAuth(.signedOut, from: auth)
        let firstAuthTime = fixture.clock.now
        fixture.clock.advance(by: 10)

        await registry.refreshAccount(fixture.second)
        let second = registry.accountState(fixture.second.id)
        XCTAssertEqual(second.auth, .signedIn(nil))
        XCTAssertEqual(second.peakPercent, 82)
        XCTAssertEqual(second.limits?.windows.first?.resetsAt, Fixture.reset)
        XCTAssertEqual(second.history.last?.windows.first?.percent, 82)

        let first = registry.accountState(fixture.first.id)
        XCTAssertEqual(first.auth, .signedOut)
        XCTAssertEqual(first.authObservedAt, firstAuthTime)
        XCTAssertNil(first.usageObservedAt)
        XCTAssertNil(first.peakPercent)

        fixture.clock.advance(by: 10)
        await registry.refreshAccount(fixture.first)
        XCTAssertEqual(registry.accountState(fixture.first.id).peakPercent, 31)
        XCTAssertEqual(registry.accountState(fixture.second.id), second)
    }

    @MainActor
    func testSupersededReadsAndMismatchedAccountCannotPublish() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let registry = fixture.registry
        let oldAuth = try XCTUnwrap(registry.beginAccountRead(fixture.first, kind: .auth))
        let oldUsage = try XCTUnwrap(registry.beginAccountRead(fixture.first, kind: .usage))
        let auth = try XCTUnwrap(registry.beginAccountRead(fixture.first, kind: .auth))
        let usage = try XCTUnwrap(registry.beginAccountRead(fixture.first, kind: .usage))
        registry.recordAccountAuth(.signedIn("fixture-login"), from: auth)
        let authTime = fixture.clock.now
        fixture.clock.advance(by: 10)
        registry.recordAccountUsage(Fixture.limits(17), from: usage)
        let usageTime = fixture.clock.now
        fixture.clock.advance(by: 10)
        registry.recordAccountAuth(.signedOut, from: oldAuth)
        registry.recordAccountUsage(Fixture.limits(99), from: oldUsage)

        let state = registry.accountState(fixture.first.id)
        XCTAssertEqual(state.auth, .signedIn("fixture-login"))
        XCTAssertEqual(state.authObservedAt, authTime)
        XCTAssertEqual(state.usageObservedAt, usageTime)
        XCTAssertEqual(state.peakPercent, 17)
        XCTAssertEqual(state.history.count, 2)
        XCTAssertEqual(state.history.last?.auth, .signedIn)
        var mismatched = fixture.first
        mismatched.home = fixture.second.home
        XCTAssertNil(registry.beginAccountRead(mismatched, kind: .usage))
    }

    @MainActor
    func testRemovalDuringRefreshRejectsBothResults() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let registry = fixture.registry
        let auth = try XCTUnwrap(registry.beginAccountRead(fixture.second, kind: .auth))
        let usage = try XCTUnwrap(registry.beginAccountRead(fixture.second, kind: .usage))
        await registry.removeAccount(fixture.second)
        registry.recordAccountAuth(.signedIn("removed-login"), from: auth)
        registry.recordAccountUsage(Fixture.limits(99), from: usage)

        XCTAssertNil(registry.accounts.account(fixture.second.id))
        XCTAssertNil(registry.beginAccountRead(fixture.second, kind: .usage))
        XCTAssertEqual(registry.accountState(fixture.second.id), ProviderAccountState())
    }

    @MainActor
    func testSelectionKeepsTheSelectedAccountsOriginalFreshness() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let registry = fixture.registry
        registry.accounts.select(fixture.first.id)
        let first = try XCTUnwrap(registry.beginAccountRead(fixture.first, kind: .usage))
        let second = try XCTUnwrap(registry.beginAccountRead(fixture.second, kind: .usage))
        let firstTime = fixture.clock.now
        registry.recordAccountUsage(Fixture.limits(31), from: first)
        fixture.clock.advance(by: 90)
        let secondTime = fixture.clock.now
        registry.recordAccountUsage(Fixture.limits(82), from: second)
        XCTAssertEqual(registry.planLimits[.codex], Fixture.limits(31))
        XCTAssertEqual(registry.planLimitsObservedAt(for: .codex), firstTime)

        fixture.clock.advance(by: 90)
        registry.accounts.select(fixture.second.id)
        XCTAssertEqual(registry.planLimits[.codex], Fixture.limits(82))
        XCTAssertEqual(registry.planLimitsObservedAt(for: .codex), secondTime)
        XCTAssertEqual(registry.accountState(fixture.second.id).history.count, 1)

        let inactive = try XCTUnwrap(registry.beginAccountRead(fixture.first, kind: .usage))
        registry.recordAccountUsage(Fixture.limits(45), from: inactive)
        XCTAssertEqual(registry.accountState(fixture.first.id).peakPercent, 45)
        XCTAssertEqual(registry.planLimits[.codex], Fixture.limits(82))
        XCTAssertEqual(registry.planLimitsObservedAt(for: .codex), secondTime)
    }

    @MainActor
    func testHistoryRetainsOnlyTheLatest24Changes() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let registry = fixture.registry
        for percent in 0..<30 {
            let read = try XCTUnwrap(registry.beginAccountRead(fixture.first, kind: .usage))
            registry.recordAccountUsage(Fixture.limits(Double(percent)), from: read)
            fixture.clock.advance(by: 1)
        }
        let history = registry.accountState(fixture.first.id).history
        XCTAssertEqual(history.count, 24)
        XCTAssertEqual(history.first?.windows.first?.percent, 6)
        XCTAssertEqual(history.last?.windows.first?.percent, 29)
        XCTAssertEqual(history.last?.windows.first?.resetsAt, Fixture.reset)

        let duplicate = try XCTUnwrap(registry.beginAccountRead(fixture.first, kind: .usage))
        registry.recordAccountUsage(Fixture.limits(29), from: duplicate)
        XCTAssertEqual(registry.accountState(fixture.first.id).history, history)
        XCTAssertEqual(registry.accountState(fixture.first.id).usageObservedAt, fixture.clock.now)

        fixture.clock.advance(by: 1)
        var resetChanged = Fixture.limits(29)
        let nextReset = Fixture.reset.addingTimeInterval(3600)
        resetChanged.windows[0].resetsAt = nextReset
        let resetRead = try XCTUnwrap(registry.beginAccountRead(fixture.first, kind: .usage))
        registry.recordAccountUsage(resetChanged, from: resetRead)
        let updated = registry.accountState(fixture.first.id).history
        XCTAssertEqual(updated.count, 24)
        XCTAssertEqual(updated.first?.windows.first?.percent, 7)
        XCTAssertEqual(updated.last?.windows.first?.resetsAt, nextReset)
        XCTAssertTrue(registry.accountState(fixture.second.id).history.isEmpty)
    }

    @MainActor
    private final class Fixture {
        static let reset = Date(timeIntervalSince1970: 1_800_003_600)
        let clock: TestClock
        let registry: ProviderRegistry
        let first: ProviderAccount
        let second: ProviderAccount
        private let workspace: TemporaryTestWorkspace
        private let savedSelection: UUID?

        init() throws {
            let environment = ProcessInfo.processInfo.environment
            guard EnsembyteApp.isUnitTestHost, let home = environment["CFFIXED_USER_HOME"],
                  environment["HOME"] == home,
                  FileManager.default.homeDirectoryForCurrentUser.resolvingSymlinksInPath().path
                    == URL(fileURLWithPath: home).resolvingSymlinksInPath().path else {
                throw XCTSkip("Account tests require the isolated Swift test home.")
            }
            let workspace = try TemporaryTestWorkspace()
            let clock = TestClock()
            var added: [ProviderAccount] = []
            var cleanupRegistry: ProviderRegistry?
            do {
                let executable = try workspace.writeCLI(Self.cli)
                let registry = ProviderRegistry(settings: Settings(executable: executable), accountObservationNow: { clock.now })
                cleanupRegistry = registry
                let savedSelection = registry.accounts.activeAccount(for: .codex)?.id
                let emptyHome = workspace.directory.appending(path: "empty-account-home").path
                for percent in [31, 82] {
                    let account = try XCTUnwrap(registry.accounts.addAccount(.codex, environment: ["CODEX_HOME": emptyHome]))
                    added.append(account)
                    let home = try XCTUnwrap(account.home)
                    let marker = URL(fileURLWithPath: home).appending(path: ".fixture-usage")
                    try Data("\(percent)\n".utf8).write(to: marker)
                }
                self.clock = clock
                self.registry = registry
                self.workspace = workspace
                self.savedSelection = savedSelection
                first = added[0]
                second = added[1]
            } catch {
                for account in added { cleanupRegistry?.accounts.remove(account.id) }
                workspace.cleanUp()
                throw error
            }
        }

        func cleanUp() {
            if let savedSelection { registry.accounts.select(savedSelection) }
            registry.accounts.remove(first.id)
            registry.accounts.remove(second.id)
            workspace.cleanUp()
        }

        static func limits(_ percent: Double) -> PlanLimits {
            PlanLimits(planName: nil, windows: [
                .init(id: "fixture", title: "5-hour limit", percent: percent, resetsAt: reset)
            ])
        }

        private static let cli = #"""
        #!/bin/sh
        case "$1" in
            logout) exit 0 ;;
            --version) printf '1.0.0\n'; exit 0 ;;
        esac
        IFS= read -r percent < "${CODEX_HOME:?}/.fixture-usage" || exit 2
        if [ "$1 $2" = 'login status' ]; then
            printf 'Logged in\n'
            exit 0
        fi
        [ "$1" = app-server ] || exit 3
        while IFS= read -r request; do
            case "$request" in
                *'"method":"initialize"'*) result='{}' ;;
                *'"method":"initialized"'*) continue ;;
                *'"method":"account/rateLimits/read"'*)
                    result=$(printf '{"rateLimits":{"primary":{"usedPercent":%s,"windowDurationMins":300,"resetsAt":1800003600}}}' "$percent") ;;
                *) exit 4 ;;
            esac
            request_id=$(printf '%s\n' "$request" | /usr/bin/sed -nE 's/.*"id":([[:digit:]]+)[,}].*/\1/p')
            [ -n "$request_id" ] || exit 5
            printf '{"id":%s,"result":%s}\n' "$request_id" "$result"
        done
        """#
    }

    @MainActor
    private final class Settings: ProviderSettings {
        private let executable: URL

        init(executable: URL) { self.executable = executable }

        func isEnabled(_ provider: ProviderKind) -> Bool { provider == .codex }
        func monitorsUpdates(_ provider: ProviderKind) -> Bool { false }
        func binaryPath(for provider: ProviderKind) -> String { provider == .codex ? executable.path : "" }
        func lastModel(for provider: ProviderKind) -> String? { nil }
        func apiKey(for provider: ProviderKind) -> String { "" }
    }
}
