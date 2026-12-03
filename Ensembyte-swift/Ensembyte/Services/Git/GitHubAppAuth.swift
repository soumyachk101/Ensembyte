/**
 * [INPUT]: Uses the saved Ensembyte App key, Security signing, CryptoKit hashing, and GitHubAPI.
 * [OUTPUT]: Lists app installations and mints, expires, and removes key-scoped installation tokens.
 * [POS]: Owns App credential storage beneath GitHubConnection and the GitHub views.
 * [PROTOCOL]: Update this header on change, then check AGENTS.md
 */
import CryptoKit
import Foundation
import Security

@MainActor
final class GitHubAppAuth {
    static let keychainKeyAccount = "GitHub Bot App Key"
    private static let botTokenAccount = "GitHub Bot App Token v2"

    private let storage: GitHubCredentialStorage
    private let api: GitHubAPI
    private let now: () -> Date
    private let sign: @MainActor (String, Date) -> String?
    private var keyGeneration = UUID()
    private var discardCachedInstallations = false
    private var installationGenerations: [Int: UUID] = [:]

    init(storage: GitHubCredentialStorage, api: GitHubAPI, now: @escaping () -> Date = Date.init,
         sign: @escaping @MainActor (String, Date) -> String? = GitHubAppAuth.appJWT) {
        self.storage = storage
        self.api = api
        self.now = now
        self.sign = sign
    }

    func hasStoredKey() throws -> Bool {
        try storage.read(Self.keychainKeyAccount) != nil
    }

    func setKeychainKey(_ pem: String?) throws {
        let trimmed = pem?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let trimmed, sign(trimmed, now()) == nil { throw GitHubError.appKeyInvalid }
        // Clear the derived store before swapping keys so re-adding the same key starts empty.
        try storage.write(Self.botTokenAccount, nil)
        try storage.write(Self.keychainKeyAccount, trimmed)
        keyGeneration = UUID()
        installationGenerations = [:]
        discardCachedInstallations = false
    }

    func listInstallations() async throws -> [GitHubAppInstallation] {
        let key = try configuredKey()
        let generation = keyGeneration
        var installations: [GitHubAppInstallation] = []
        for page in 1...50 {
            let url = URL(string: "https://api.github.com/app/installations?per_page=100&page=\(page)")!
            let batch: [GitHubAppInstallation]
            do {
                batch = try await api.request(url, token: jwt(for: key))
            } catch GitHubError.unauthorized {
                try checkCurrent(key: key, generation: generation)
                // A rejected App credential invalidates every token it minted.
                keyGeneration = UUID()
                installationGenerations = [:]
                discardCachedInstallations = true
                try storage.write(Self.botTokenAccount, nil)
                throw GitHubError.unauthorized
            }
            try checkCurrent(key: key, generation: generation)
            installations.append(contentsOf: batch)
            if batch.count < 100 { break }
        }
        return installations
    }

    func installationAccessToken(id: Int) async throws -> GitHubAccessToken {
        guard id > 0 else { throw GitHubError.notFound }
        let key = try configuredKey()
        let fingerprint = keyFingerprint(key)
        let store = try botTokenStore(fingerprint: fingerprint)
        let cached = store.byInstallation[id]
        if let entry = store.activeEntry(id: id, now: now().timeIntervalSince1970) {
            return entry.credential
        }
        let generation = keyGeneration
        let installationGeneration = installationGenerations[id]
        let jwt = try jwt(for: key)
        let response: TokenResponse
        do {
            response = try await api.request(
                URL(string: "https://api.github.com/app/installations/\(id)/access_tokens")!,
                token: jwt, form: [:])
        } catch {
            try checkCurrent(key: key, generation: generation, id: id, installationGeneration: installationGeneration)
            let current = try botTokenStore(fingerprint: fingerprint).byInstallation[id]
            if let failure = error as? GitHubError, case .network = failure,
               let current, current.credential.isUsable(at: now()) {
                return current.credential
            }
            if error as? GitHubError == .unauthorized, let cached, current == cached {
                try removeBotToken(id: id)
            }
            throw error
        }
        try checkCurrent(key: key, generation: generation, id: id, installationGeneration: installationGeneration)
        let entry = BotTokenCache(token: response.token, expiresAt: response.expires_at.timeIntervalSince1970)
        guard entry.credential.isUsable(at: now()) else { throw GitHubError.credentialExpired }

        var current = try botTokenStore(fingerprint: fingerprint)
        if let replacement = current.byInstallation[id], replacement != cached, replacement.credential.isUsable(at: now()) {
            return replacement.credential
        }
        current.upsert(entry, id: id)
        try persistBotTokenStore(current)
        return entry.credential
    }

    func removeBotToken(id: Int) throws {
        installationGenerations[id] = UUID()
        guard let key = try storage.read(Self.keychainKeyAccount) else { return }
        var store = try botTokenStore(fingerprint: keyFingerprint(key))
        guard store.byInstallation[id] != nil else { return }
        store.upsert(nil, id: id)
        try persistBotTokenStore(store)
    }

    private struct TokenResponse: Decodable {
        let token: String
        let expires_at: Date
    }

    struct BotTokenCache: Codable, Equatable, Sendable {
        let token: String
        let expiresAt: Double

        var credential: GitHubAccessToken {
            GitHubAccessToken(value: token, expiresAt: Date(timeIntervalSince1970: expiresAt))
        }
    }

    struct BotTokenStore: Codable {
        var fingerprint: String?
        var byInstallation: [Int: BotTokenCache] = [:]

        func activeEntry(id: Int, now: TimeInterval = Date().timeIntervalSince1970) -> BotTokenCache? {
            guard let entry = byInstallation[id], !entry.token.isEmpty, now < entry.expiresAt - 300 else { return nil }
            return entry
        }

        mutating func upsert(_ entry: BotTokenCache?, id: Int) {
            byInstallation[id] = entry
        }
    }

    private func configuredKey() throws -> String {
        guard let key = try storage.read(Self.keychainKeyAccount) else { throw GitHubError.appKeyMissing }
        return key
    }

    private func checkCurrent(key: String, generation: UUID, id: Int? = nil, installationGeneration: UUID? = nil) throws {
        try Task.checkCancellation()
        guard generation == keyGeneration,
              id.map({ installationGenerations[$0] == installationGeneration }) ?? true,
              try storage.read(Self.keychainKeyAccount) == key else { throw GitHubError.credentialChanged }
    }

    private func keyFingerprint(_ key: String) -> String {
        Data(SHA256.hash(data: Data(key.utf8))).base64EncodedString()
    }

    private func botTokenStore(fingerprint: String) throws -> BotTokenStore {
        if !discardCachedInstallations,
           let raw = try storage.read(Self.botTokenAccount),
           let store = try? JSONDecoder().decode(BotTokenStore.self, from: Data(raw.utf8)),
           store.fingerprint == fingerprint {
            return store
        }
        return BotTokenStore(fingerprint: fingerprint)
    }

    private func persistBotTokenStore(_ store: BotTokenStore) throws {
        let raw = try JSONEncoder().encode(store)
        try storage.write(Self.botTokenAccount, String(decoding: raw, as: UTF8.self))
        discardCachedInstallations = false
    }

    private func jwt(for key: String) throws -> String {
        guard let jwt = sign(key, now()) else { throw GitHubError.appKeyInvalid }
        return jwt
    }

    /// RS256 with the configured App ID, a one-minute issuance skew, and a nine-minute lifetime.
    private static func appJWT(_ pem: String, _ date: Date) -> String? {
        let body = pem
            .replacingOccurrences(of: "-----BEGIN RSA PRIVATE KEY-----", with: "")
            .replacingOccurrences(of: "-----END RSA PRIVATE KEY-----", with: "")
            .replacingOccurrences(of: "-----BEGIN PRIVATE KEY-----", with: "")
            .replacingOccurrences(of: "-----END PRIVATE KEY-----", with: "")
            .filter { !$0.isWhitespace }
        guard let der = Data(base64Encoded: body) else { return nil }
        let attributes: [CFString: Any] = [
            kSecAttrKeyType: kSecAttrKeyTypeRSA,
            kSecAttrKeyClass: kSecAttrKeyClassPrivate,
        ]
        guard let key = SecKeyCreateWithData(der as CFData, attributes as CFDictionary, nil) else { return nil }
        let now = Int(date.timeIntervalSince1970)
        let claims: [String: Any] = ["iat": now - 60, "exp": now + 540, "iss": "\(GitHubAppIdentity.appId)"]
        guard let headerJSON = try? JSONSerialization.data(withJSONObject: ["alg": "RS256", "typ": "JWT"]),
              let claimsJSON = try? JSONSerialization.data(withJSONObject: claims) else { return nil }
        let signingInput = base64url(headerJSON) + "." + base64url(claimsJSON)
        guard let signature = SecKeyCreateSignature(
            key, .rsaSignatureMessagePKCS1v15SHA256,
            Data(signingInput.utf8) as CFData, nil) else { return nil }
        return signingInput + "." + base64url(signature as Data)
    }

    private static func base64url(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}
