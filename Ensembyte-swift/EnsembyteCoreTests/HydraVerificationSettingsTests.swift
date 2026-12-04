/**
 * [INPUT]: Uses temporary preference suites and synthetic project and command policies.
 * [OUTPUT]: Tests approval persistence, project binding, and revocation.
 * [POS]: Exercises the app-level opt-in for candidate verification without running a command.
 * [PROTOCOL]: Update this header on change, then check AGENTS.md
 */

import Foundation
import XCTest
@testable import Ensembyte

final class HydraVerificationSettingsTests: XCTestCase {
    @MainActor
    func testOnlyExplicitlyApprovedProjectPolicyPersists() throws {
        try withDefaults { defaults in
            let settings = AppSettings(defaults: defaults)
            let workspace = try TemporaryTestWorkspace()
            defer { workspace.cleanUp() }
            let project = Project(name: "Fixture", path: workspace.directory.path)
            let other = Project(name: "Other", path: project.path)
            let command = try HydraCandidateVerification.Command(name: "Fixture check", executable: "/usr/bin/true", arguments: [])

            XCTAssertNil(settings.hydraVerificationPolicy(for: project))
            try settings.approveHydraVerification(for: project, commands: [command])

            XCTAssertEqual(settings.hydraVerificationPolicy(for: project)?.commands, [command])
            XCTAssertNil(settings.hydraVerificationPolicy(for: other))
            XCTAssertEqual(AppSettings(defaults: defaults).hydraVerificationPolicy(for: project)?.commands, [command])

            var moved = project
            moved.path = workspace.directory.appendingPathComponent("changed").path
            XCTAssertNil(settings.hydraVerificationPolicy(for: moved))
        }
    }

    @MainActor
    func testInvalidReplacementPreservesApprovalAndRevocationPersists() throws {
        try withDefaults { defaults in
            let settings = AppSettings(defaults: defaults)
            let workspace = try TemporaryTestWorkspace()
            defer { workspace.cleanUp() }
            let project = Project(name: "Fixture", path: workspace.directory.path)
            let command = try HydraCandidateVerification.Command(name: "Fixture check", executable: "/usr/bin/true", arguments: [])
            try settings.approveHydraVerification(for: project, commands: [command])

            XCTAssertThrowsError(try settings.approveHydraVerification(for: project, commands: []))
            XCTAssertEqual(settings.hydraVerificationPolicy(for: project)?.commands, [command])

            settings.revokeHydraVerification(for: project)
            XCTAssertNil(settings.hydraVerificationPolicy(for: project))
            XCTAssertNil(AppSettings(defaults: defaults).hydraVerificationPolicy(for: project))
        }
    }

    @MainActor
    func testChangingOrRevokingApprovalRevokesInFlightLaunchGates() throws {
        try withDefaults { defaults in
            let settings = AppSettings(defaults: defaults)
            settings.hydraAutoMerge = true
            let workspace = try TemporaryTestWorkspace()
            defer { workspace.cleanUp() }
            let project = Project(name: "Fixture", path: workspace.directory.path)
            let first = try HydraCandidateVerification.Command(name: "First check", executable: "/usr/bin/true", arguments: [])
            let revised = try HydraCandidateVerification.Command(name: "Revised check", executable: "/usr/bin/true", arguments: [])
            try settings.approveHydraVerification(for: project, commands: [first])
            let changed = HydraPublicationLaunchGate()
            XCTAssertTrue(settings.registerHydraPublication(changed))
            try settings.approveHydraVerification(for: project, commands: [revised])
            XCTAssertThrowsError(try changed.launch { XCTFail("An outdated approval must not launch.") })

            let revoked = HydraPublicationLaunchGate()
            XCTAssertTrue(settings.registerHydraPublication(revoked))
            settings.revokeHydraVerification(for: project)
            XCTAssertThrowsError(try revoked.launch { XCTFail("A revoked approval must not launch.") })
        }
    }

    @MainActor
    private func withDefaults(_ operation: (UserDefaults) throws -> Void) throws {
        let suite = "hydra-verification-test-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        try operation(defaults)
    }
}
