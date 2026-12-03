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
        let routes: Set<String>
        let expiresAt: Date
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

    func authorizes(_ token: String, route: String, now: Date) -> Bool {
        guard token.utf8.count == 44,
              let decoded = Data(base64Encoded: token), decoded.count == 32,
              let lease = leases[SHA256.hash(data: decoded)], lease.expiresAt > now else { return false }
        return lease.routes.contains(route)
    }

    mutating func revoke(session: UUID) {
        leases = leases.filter { $0.value.session != session }
    }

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
