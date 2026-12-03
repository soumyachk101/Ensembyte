/**
 * [INPUT]: Uses session identities, route IDs, times, and HTTPS endpoints.
 * [OUTPUT]: Issues bounded scoped capabilities and checks upstream credential redirects.
 * [POS]: Supplies admission rules to the MCP proxy before forwarding requests.
 * [PROTOCOL]: Update this header on change, then check AGENTS.md
 */
import CryptoKit
import Foundation
import Security

nonisolated struct MCPProxyPolicy: Sendable {
    private struct Lease: Sendable {
        let session: UUID
        var routes: Set<String>
        let expiresAt: Date
        var upstreamSessions: [String: Set<String>] = [:]
    }

    private static let maximumSessions = 256
    private static let lifetime: TimeInterval = 8 * 60 * 60
    private var leases: [SHA256.Digest: Lease] = [:]

    mutating func issue(session: UUID, routes: Set<String>, now: Date) -> String {
        leases = leases.filter { $0.value.expiresAt > now && $0.value.session != session }
        guard !routes.isEmpty, leases.count < Self.maximumSessions else { return "" }
        var random = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, random.count, &random) == errSecSuccess else { return "" }
        let token = Data(random).base64EncodedString()
        let key = SHA256.hash(data: Data(random))
        leases[key] = Lease(session: session, routes: routes, expiresAt: now.addingTimeInterval(Self.lifetime))
        return token
    }

    private func key(for token: String) -> SHA256.Digest? {
        guard token.utf8.count == 44, let decoded = Data(base64Encoded: token), decoded.count == 32 else { return nil }
        return SHA256.hash(data: decoded)
    }

    func authorizes(_ token: String, route: String, upstreamSession: String? = nil, now: Date) -> Bool {
        guard let key = key(for: token), let lease = leases[key], lease.expiresAt > now, lease.routes.contains(route) else { return false }
        guard let upstreamSession else { return true }
        return lease.upstreamSessions[route]?.contains(upstreamSession) == true
    }

    mutating func bindUpstreamSession(_ upstreamSession: String, to token: String, route: String, now: Date) -> Bool {
        guard !upstreamSession.isEmpty, upstreamSession.utf8.count <= 256,
              upstreamSession.utf8.allSatisfy({ (33...126).contains($0) }),
              let key = key(for: token), var lease = leases[key], lease.expiresAt > now,
              lease.routes.contains(route) else { return false }
        if lease.upstreamSessions[route]?.contains(upstreamSession) == true { return true }
        guard !leases.contains(where: {
            $0.key != key && $0.value.expiresAt > now && $0.value.upstreamSessions[route]?.contains(upstreamSession) == true
        }), lease.upstreamSessions[route, default: []].count < 8 else { return false }
        lease.upstreamSessions[route, default: []].insert(upstreamSession)
        leases[key] = lease
        return true
    }

    mutating func revoke(session: UUID) {
        leases = leases.filter { $0.value.session != session }
    }

    mutating func revoke(routes: Set<String>) {
        for key in Array(leases.keys) {
            leases[key]?.routes.subtract(routes)
            for route in routes { leases[key]?.upstreamSessions[route] = nil }
            if leases[key]?.routes.isEmpty == true { leases[key] = nil }
        }
    }

    enum Request: Equatable, Sendable {
        case discovery
        case confirmation(tool: String, preview: String?)
    }

    static func request(method: String, body: Data) -> Request? {
        if method == "GET" || method == "DELETE" { return body.isEmpty ? .discovery : nil }
        guard method == "POST", let payload = JSONValue.parse(body), payload.object != nil,
              payload["jsonrpc"]?.string == "2.0" else { return nil }
        if let operation = payload["method"]?.string {
            switch operation {
            case "initialize", "ping", "notifications/initialized", "notifications/cancelled",
                 "tools/list", "resources/list", "resources/templates/list", "prompts/list",
                 "completion/complete", "resources/read", "resources/subscribe", "resources/unsubscribe", "prompts/get":
                return .discovery
            case "tools/call":
                guard let id = payload["id"], id != .null,
                      let name = payload["params"]?["name"]?.string, !name.isEmpty, name.utf8.count <= 200,
                      name.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) }) else { return nil }
                return .confirmation(tool: name, preview: targetPreview(payload["params"]?["arguments"]))
            default:
                return nil
            }
        }
        if payload["id"] != nil, payload["result"] != nil || payload["error"] != nil { return .discovery }
        return nil
    }

    private static func targetPreview(_ arguments: JSONValue?) -> String? {
        guard let arguments = arguments?.object else { return nil }
        var lines: [String] = []
        for (key, label) in [("owner", "Owner"), ("repo", "Repository"), ("repository", "Repository")] {
            guard let value = arguments[key]?.string, (1...80).contains(value.utf8.count),
                  value.utf8.allSatisfy({
                      (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) ||
                          $0 == 45 || $0 == 95 || $0 == 46 || $0 == 47
                  }), GitHubError.redact(value) == value else { continue }
            lines.append("\(label): \(value)")
        }
        for (key, label) in [("issue_number", "Issue"), ("pull_number", "Pull request"), ("number", "Number"), ("id", "ID")] {
            guard case .int(let number) = arguments[key], number >= 0 else { continue }
            lines.append("\(label): \(number)")
        }
        if let text = arguments["url"]?.string, text.utf8.count <= 2_048, let url = URL(string: text),
           let origin = httpsOrigin(url), origin.host.utf8.count <= 120 {
            lines.append("Host: \(origin.host)")
        }
        return lines.isEmpty ? nil : lines.prefix(5).joined(separator: "\n")
    }

    static func routeID(_ path: String) -> String? {
        guard path.hasPrefix("/mcp/") else { return nil }
        let id = path.dropFirst(5)
        guard !id.isEmpty, id.utf8.count <= 160,
              id.utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0) ||
                  (97...122).contains($0) || $0 == 45 || $0 == 95 || $0 == 46 }) else { return nil }
        return String(id)
    }

    static func validatesUpstream(_ url: URL) -> Bool { httpsOrigin(url) != nil }

    static func allowsRedirect(from source: URL, to destination: URL) -> Bool {
        guard let initial = httpsOrigin(source), let redirected = httpsOrigin(destination) else { return false }
        return initial == redirected
    }

    private static func httpsOrigin(_ url: URL) -> (host: String, port: Int)? {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              components.scheme?.lowercased() == "https",
              let host = components.host?.lowercased(), !host.isEmpty,
              components.user == nil, components.password == nil, components.fragment == nil else { return nil }
        let port = components.port ?? 443
        guard (1...65_535).contains(port) else { return nil }
        return (host, port)
    }
}
