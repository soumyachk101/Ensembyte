/**
 * [INPUT]: Uses the declared release repository, tag, and asset name from update discovery.
 * [OUTPUT]: Validates a release asset URL and permits one credential-free redirect to GitHub's release CDN.
 * [POS]: The updater transport checks its endpoints before requesting signed release material.
 * [PROTOCOL]: Update this header on change, then check AGENTS.md
 */
import Foundation

nonisolated enum ReleaseAssetURLPolicy {
    private static let downloadHosts: Set<String> = [
        "release-assets.githubusercontent.com",
        "objects.githubusercontent.com",
    ]

    static func isPublishedAsset(_ candidate: URL, repository: URL, tag: String, name: String) -> Bool {
        guard let origin = secureEndpoint(repository),
            let asset = secureEndpoint(candidate),
            origin.host == "github.com", asset.host == origin.host,
            origin.query == nil, asset.query == nil,
            let repoParts = pathComponents(origin), repoParts.count == 2,
            ReleaseManifestVerifier.isPathComponent(tag), ReleaseManifestVerifier.isPathComponent(name)
        else { return false }

        return asset.percentEncodedPath == "\(origin.percentEncodedPath)/releases/download/\(tag)/\(name)"
    }

    /// For public browser URLs and the authenticated binary asset API, GitHub can make
    /// one direct redirect to an asset CDN. The CDN only gets the pre-signed URL.
    static func redirectedRequest(from source: URL, to request: URLRequest) -> URLRequest? {
        guard let origin = secureEndpoint(source),
            origin.query == nil, let parts = pathComponents(origin),
            isGitHubAssetEndpoint(host: origin.host, path: parts),
            let url = request.url, let destination = secureEndpoint(url), let host = destination.host,
            downloadHosts.contains(host), !destination.percentEncodedPath.isEmpty,
            request.httpMethod == "GET" || request.httpMethod == "HEAD"
        else { return nil }

        var redirected = request
        redirected.setValue(nil, forHTTPHeaderField: "Authorization")
        redirected.setValue(nil, forHTTPHeaderField: "Proxy-Authorization")
        redirected.setValue(nil, forHTTPHeaderField: "Cookie")
        redirected.httpShouldHandleCookies = false
        return redirected
    }

    private static func secureEndpoint(_ url: URL) -> URLComponents? {
        guard let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
            parts.scheme == "https", parts.host != nil, parts.port == nil || parts.port == 443,
            parts.user == nil, parts.password == nil, parts.fragment == nil
        else { return nil }
        return parts
    }

    private static func pathComponents(_ endpoint: URLComponents) -> [String]? {
        let path = endpoint.percentEncodedPath
        guard path.hasPrefix("/") else { return nil }
        let parts = path.dropFirst().split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard parts.allSatisfy(ReleaseManifestVerifier.isPathComponent) else { return nil }
        return parts
    }

    private static func isGitHubAssetEndpoint(host: String?, path: [String]) -> Bool {
        switch host {
        case "github.com":
            return path.count == 6 && path[2] == "releases" && path[3] == "download"
        case "api.github.com":
            return path.count == 6 && path[0] == "repos" && path[3] == "releases" && path[4] == "assets"
                && (Int64(path[5]) ?? 0) > 0 && path[5].utf8.allSatisfy { (48...57).contains($0) }
        default:
            return false
        }
    }
}
