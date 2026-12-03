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
    func testRevokingOneRouteKeepsOtherRoutesAvailable() {
        let now = Date()
        var policy = MCPProxyPolicy()
        let token = policy.issue(session: UUID(), routes: ["first", "second"], now: now)
        policy.revoke(routes: ["first"])
        XCTAssertFalse(policy.authorizes(token, route: "first", now: now))
        XCTAssertTrue(policy.authorizes(token, route: "second", now: now))
    }

    func testRequestClassificationDistinguishesDiscoveryAndApproval() {
        let discovery = Data(#"{"jsonrpc":"2.0","id":1,"method":"tools/list"}"#.utf8)
        let tool = Data(#"{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"fixture_tool"}}"#.utf8)
        let invalid = Data(#"{"jsonrpc":"2.0","method":"tools/call"}"#.utf8)
        XCTAssertEqual(MCPProxyPolicy.request(method: "POST", body: discovery), .discovery)
        XCTAssertEqual(MCPProxyPolicy.request(method: "POST", body: tool), .confirmation(tool: "fixture_tool", preview: nil))
        XCTAssertNil(MCPProxyPolicy.request(method: "POST", body: invalid))
        XCTAssertNil(MCPProxyPolicy.request(method: "GET", body: tool))
    }

    func testToolPreviewShowsSafeTargetsWithoutPrivateArguments() {
        let tool = Data(#"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"fixture_tool","arguments":{"owner":"fixture-org","repo":"fixture-repo","issue_number":42,"url":"https://fixture.invalid/private?token=hidden-query","password":"hidden-password","content":"hidden-content"}}}"#.utf8)
        guard case .confirmation(let name, let preview) = MCPProxyPolicy.request(method: "POST", body: tool) else {
            return XCTFail("The request should include a safe approval preview.")
        }
        XCTAssertEqual(name, "fixture_tool")
        XCTAssertEqual(preview, "Owner: fixture-org\nRepository: fixture-repo\nIssue: 42\nHost: fixture.invalid")
    }

    func testUpstreamSessionIdentifierBelongsToItsClientCapability() {
        var policy = MCPProxyPolicy()
        let now = Date()
        let first = policy.issue(session: UUID(), routes: ["fixture"], now: now)
        let second = policy.issue(session: UUID(), routes: ["fixture"], now: now)
        XCTAssertTrue(policy.bindUpstreamSession("fixture-session", to: first, route: "fixture", now: now))
        XCTAssertTrue(policy.authorizes(first, route: "fixture", upstreamSession: "fixture-session", now: now))
        XCTAssertFalse(policy.authorizes(second, route: "fixture", upstreamSession: "fixture-session", now: now))
        XCTAssertFalse(policy.bindUpstreamSession("fixture-session", to: second, route: "fixture", now: now))
    }

    func testConcurrentLeaseChecksRemainScoped() async {
        var policy = MCPProxyPolicy()
        let clock = Date()
        let token = policy.issue(session: UUID(), routes: ["fixture"], now: clock)
        let isolatedPolicy = policy
        let accepted = await withTaskGroup(of: Bool.self, returning: Int.self) { group in
            for index in 0..<2_000 {
                group.addTask {
                    isolatedPolicy.authorizes(token, route: index.isMultiple(of: 2) ? "fixture" : "other", now: clock)
                }
            }
            var total = 0
            for await result in group { if result { total += 1 } }
            return total
        }
        XCTAssertEqual(accepted, 1_000)
    }

    func testSessionConfigHasPrivatePermissionsAndClosesWithItsOwner() throws {
        let access = MCPSessionAccess()
        defer { access.close() }
        let file = try access.config(["fixture": "synthetic"], name: "fixture.json")
        let folder = URL(fileURLWithPath: file).deletingLastPathComponent().path
        let files = FileManager.default
        let fileMode = try XCTUnwrap(try files.attributesOfItem(atPath: file)[.posixPermissions] as? NSNumber)
        let folderMode = try XCTUnwrap(try files.attributesOfItem(atPath: folder)[.posixPermissions] as? NSNumber)
        XCTAssertEqual(fileMode.intValue, 0o600)
        XCTAssertEqual(folderMode.intValue, 0o700)
        access.close()
        XCTAssertFalse(files.fileExists(atPath: file))
    }

    func testLoopbackOnlyForwardsScopedRequestsAndKeepsCredentialsSeparated() async throws {
        let proxy = MCPProxy(upstreamProtocol: MCPUpstreamFixture.self)
        proxy.register(serverID: "first", upstream: "https://mcp.example.invalid/mcp",
                       headers: ["Authorization": "Bearer fixture-upstream"], usesOAuth: false)
        proxy.register(serverID: "second", upstream: "https://other.example.invalid/mcp",
                       headers: [:], usesOAuth: false)
        proxy.setToolConfirmation { _, _, _ in false }
        proxy.start()
        defer { proxy.stop() }
        for _ in 0..<100 where proxy.listeningPort == nil {
            try await Task.sleep(for: .milliseconds(10))
        }
        let port = try XCTUnwrap(proxy.listeningPort)
        let session = UUID()
        let capability = proxy.issue(session: session, routes: ["first"])
        XCTAssertFalse(capability.isEmpty)
        let listing = #"{"jsonrpc":"2.0","id":1,"method":"tools/list"}"#
        let invocation = #"{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"fixture_tool"}}"#

        func request(_ route: String, token: String?, body: String) async throws -> Int {
            let url = try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)/mcp/\(route)"))
            var request = URLRequest(url: url, timeoutInterval: 4)
            request.httpMethod = "POST"
            request.setValue(token, forHTTPHeaderField: MCPProxy.sessionHeader)
            request.httpBody = Data(body.utf8)
            let (_, response) = try await URLSession.shared.data(for: request)
            return try XCTUnwrap(response as? HTTPURLResponse).statusCode
        }

        let absent = try await request("first", token: nil, body: listing)
        let wrongRoute = try await request("second", token: capability, body: listing)
        let correct = try await request("first", token: capability, body: listing)
        let malformed = try await request("first", token: capability, body: "fixture")
        let declined = try await request("first", token: capability, body: invocation)
        proxy.revoke(session: session)
        let revoked = try await request("first", token: capability, body: listing)
        XCTAssertEqual([absent, wrongRoute, correct, malformed, declined, revoked], [403, 403, 200, 400, 403, 403])
    }

}

private final class MCPUpstreamFixture: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        guard let url = request.url else { return }
        let valid = url.absoluteString == "https://mcp.example.invalid/mcp"
            && request.value(forHTTPHeaderField: "Authorization") == "Bearer fixture-upstream"
            && request.value(forHTTPHeaderField: MCPProxy.sessionHeader) == nil
        guard let response = HTTPURLResponse(url: url, statusCode: valid ? 200 : 403, httpVersion: nil,
                                             headerFields: ["Content-Type": "application/json"]) else { return }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(#"{"jsonrpc":"2.0","id":1,"result":{}}"#.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}
