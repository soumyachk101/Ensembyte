/**
 * [INPUT]: Uses TestFixtures with EnsembyteApp, Shell, StdioFramer, and GitHubAPI.
 * [OUTPUT]: Verifies a fixture CLI, isolated test host, and time-controlled HTTP requests.
 * [POS]: Exercises shared test fixtures through production entry points.
 * [PROTOCOL]: Update this header on change, then check AGENTS.md
 */
import Foundation
import XCTest

@testable import Ensembyte

final class TestFixtureIntegrationTests: XCTestCase {
  @MainActor
  func testRunnerStartsIsolatedHost() {
    XCTAssertTrue(EnsembyteApp.isUnitTestHost)
    let environment = ProcessInfo.processInfo.environment
    XCTAssertEqual(environment["HOME"], environment["CFFIXED_USER_HOME"])
    XCTAssertEqual(environment["HOME"], environment["ZDOTDIR"])
    XCTAssertNotEqual(environment["HOME"], nil)
  }

  func testFakeCLIStreamsFramesWithinTemporaryWorkspace() async throws {
    let workspace = try TemporaryTestWorkspace()
    defer { workspace.cleanUp() }
    let executable = try workspace.writeCLI(
      """
      #!/bin/sh
      test -e .fixture-workspace || exit 2
      printf '%s\\n' '{"type":"started"}' '{"type":"finished"}'
      printf '%s\\n' 'fixture stderr' >&2
      """
    )

    let result = try await Shell.run(
      executable,
      [],
      in: workspace.directory,
      environment: workspace.environment,
      timeout: 5
    )

    XCTAssertTrue(result.succeeded)
    var framer = StdioFramer(framing: .lines)
    let frames = try framer.append(result.stdout)
    XCTAssertEqual(
      frames.map { String(decoding: $0, as: UTF8.self) },
      [
        #"{"type":"started"}"#, #"{"type":"finished"}"#,
      ])
    XCTAssertEqual(result.errorOutput, "fixture stderr\n")
  }

  @MainActor
  func testHTTPFixtureSeesOnlyAnUnexpiredRequest() async throws {
    let clock = TestClock()
    let fixture = TestHTTP()
    let url = try XCTUnwrap(URL(string: "https://api.github.com/user"))
    fixture.respond(to: url, with: #"{"id":123,"login":"fixture-user"}"#)
    let api = GitHubAPI(now: { clock.now }, transport: fixture.send)
    let token = GitHubAccessToken(
      value: "fixture-user-token", expiresAt: clock.now.addingTimeInterval(1))

    let user = try await api.user(token: token)
    XCTAssertEqual(user.login, "fixture-user")
    clock.advance(by: 1)
    do {
      _ = try await api.user(token: token)
      XCTFail("An expired token must fail before transport.")
    } catch {
      XCTAssertEqual(error as? GitHubError, .credentialExpired)
    }
    XCTAssertEqual(fixture.requestedURLs, [url])
  }
}
