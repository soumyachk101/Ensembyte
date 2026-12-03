/**
 * [INPUT]: Uses MCP proxy admission policy with synthetic route and HTTP metadata.
 * [OUTPUT]: Covers token expiry, route scope, revocation, and upstream redirect policy.
 * [POS]: Tests authorization before any network request.
 * [PROTOCOL]: Update this header on change, then check AGENTS.md
 */
import Foundation
import XCTest

@testable import Ensembyte

final class MCPProxyPolicyTests: XCTestCase {
    func testAuthorizationIsScopedToARouteAndSession() {
        let session = UUID()
        let other = UUID()
        let issued = Date(timeIntervalSince1970: 100)
        var policy = MCPProxyPolicy()
        let token = policy.issue(session: session, routes: ["fixture-oauth"], now: issued)
        XCTAssertTrue(policy.authorizes(token, route: "fixture-oauth", now: issued))
        XCTAssertFalse(policy.authorizes(token, route: "fixture-other", now: issued))
        policy.revoke(session: other)
        XCTAssertTrue(policy.authorizes(token, route: "fixture-oauth", now: issued))
        policy.revoke(session: session)
        XCTAssertFalse(policy.authorizes(token, route: "fixture-oauth", now: issued))
    }

    func testIssuingAgainRevokesPreviousSessionTokenAndExpiryFailsClosed() {
        let session = UUID()
        let issued = Date(timeIntervalSince1970: 100)
        var policy = MCPProxyPolicy()
        let first = policy.issue(session: session, routes: ["fixture"], now: issued)
        let second = policy.issue(session: session, routes: ["fixture"], now: issued)
        XCTAssertFalse(policy.authorizes(first, route: "fixture", now: issued))
        XCTAssertTrue(policy.authorizes(second, route: "fixture", now: issued))
        XCTAssertFalse(policy.authorizes(second, route: "fixture", now: issued.addingTimeInterval(24 * 60 * 60)))
        XCTAssertFalse(policy.authorizes("", route: "fixture", now: issued))
    }

    func testCredentialRedirectRequiresSameExactHTTPSOrigin() throws {
        let origin = try XCTUnwrap(URL(string: "https://mcp.example.invalid/mcp"))
        let allowed = try XCTUnwrap(URL(string: "https://mcp.example.invalid/updated"))
        let refused = [
            "http://mcp.example.invalid/mcp",
            "https://mcp.example.invalid:8443/mcp",
            "https://other.example.invalid/mcp",
            "https://account@mcp.example.invalid/mcp",
        ]
        XCTAssertTrue(MCPProxyPolicy.allowsRedirect(from: origin, to: allowed))
        for text in refused {
            XCTAssertFalse(MCPProxyPolicy.allowsRedirect(from: origin, to: try XCTUnwrap(URL(string: text))))
        }
    }
}
