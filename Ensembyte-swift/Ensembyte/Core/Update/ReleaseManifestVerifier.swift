/**
 * [INPUT]: Uses CryptoKit, the installed version floor, an embedded public key, and an update artifact.
 * [OUTPUT]: Authenticates signed manifests or GitHub release digests and validates bounded reads of the actual artifact.
 * [POS]: The release trust policy runs before any disk image mount or app staging.
 * [PROTOCOL]: Update this header on change, then check AGENTS.md
 */
import CryptoKit
import Darwin
import Foundation

nonisolated enum ReleaseManifestVerifier {
    static let maximumManifestBytes = 64 * 1024
    static let signatureBytes = 64
    static let maximumValiditySeconds: Int64 = 90 * 24 * 60 * 60
    private static let readChunkBytes = 128 * 1024
    private static let latestUnixSeconds: Int64 = 253_402_300_799

    struct Requirements: Sendable {
        let expectedVersion: String
        let installedVersion: String
        let lastInstalledVersion: String?
        let architecture: String
        let artifactName: String
        let maximumArtifactBytes: Int64
    }

    struct VerifiedRelease: Sendable {
        let version: String
        let architecture: String
        let artifactName: String
        let byteLength: Int64
        let expiresAt: Date?
        fileprivate let sha256: String

        fileprivate init(manifest: Manifest, expiresAt: Date) {
            version = manifest.version
            architecture = manifest.architecture
            artifactName = manifest.artifactName
            byteLength = manifest.byteLength
            sha256 = manifest.sha256
            self.expiresAt = expiresAt
        }

        fileprivate init(version: String, architecture: String, artifactName: String, byteLength: Int64, sha256: String) {
            self.version = version
            self.architecture = architecture
            self.artifactName = artifactName
            self.byteLength = byteLength
            self.sha256 = sha256
            expiresAt = nil
        }
    }

    fileprivate struct Manifest: Decodable {
        let schemaVersion: Int
        let version: String
        let platform: String
        let architecture: String
        let artifactName: String
        let byteLength: Int64
        let sha256: String
        let issuedAt: Int64
        let expiresAt: Int64
    }

    enum VerificationError: LocalizedError {
        case noTrustedKey
        case invalidSignature
        case invalidManifest
        case unmatchedRelease
        case staleRelease
        case invalidTimeWindow
        case invalidArtifactSize
        case unreadableArtifact
        case artifactDigestMismatch

        var errorDescription: String? {
            switch self {
            case .noTrustedKey: "This build has no trusted release update key."
            case .invalidSignature: "The release manifest signature could not be verified."
            case .invalidManifest: "The release manifest format is invalid or unsupported."
            case .unmatchedRelease: "The manifest does not describe the requested macOS release."
            case .staleRelease: "The release must be newer than the installed update."
            case .invalidTimeWindow: "The release manifest is expired or has an invalid validity window."
            case .invalidArtifactSize: "The update image size does not match the signed release."
            case .unreadableArtifact: "The update image is not a readable regular file."
            case .artifactDigestMismatch: "The update image does not match the signed SHA-256 digest."
            }
        }
    }

    static func isValidSHA256Hex(_ value: String) -> Bool {
        value.utf8.count == 64
            && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    static func normalizedSHA256Hex(fromAssetDigest raw: String?) -> String? {
        guard let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines) else { return nil }
        let prefix = "sha256:"
        guard raw.count == prefix.count + 64,
              raw.prefix(prefix.count).caseInsensitiveCompare(prefix) == .orderedSame else { return nil }
        let hex = String(raw.dropFirst(prefix.count)).lowercased()
        return isValidSHA256Hex(hex) ? hex : nil
    }

    @discardableResult
    static func verifyVersionFloor(
        expectedVersion: String,
        installedVersion: String,
        lastInstalledVersion: String?
    ) throws -> AppVersion {
        guard let version = AppVersion(expectedVersion),
              expectedVersion == AppVersion.text(ofTag: expectedVersion) else {
            throw VerificationError.unmatchedRelease
        }
        guard let installed = AppVersion(installedVersion), version > installed else {
            throw VerificationError.staleRelease
        }
        if let floor = lastInstalledVersion {
            guard let lastInstalled = AppVersion(floor), version > lastInstalled else {
                throw VerificationError.staleRelease
            }
        }
        return version
    }

    static func verifyPublishedDigest(
        _ sha256Hex: String?,
        byteLength: Int64?,
        artifactName: String,
        requirements: Requirements
    ) throws -> VerifiedRelease {
        guard let sha256Hex = sha256Hex?.lowercased(), isValidSHA256Hex(sha256Hex) else {
            throw VerificationError.invalidManifest
        }
        guard requirements.architecture == "arm64" || requirements.architecture == "x86_64",
              artifactName == requirements.artifactName,
              artifactName.hasSuffix(".dmg"),
              isPathComponent(artifactName) else {
            throw VerificationError.unmatchedRelease
        }
        _ = try verifyVersionFloor(
            expectedVersion: requirements.expectedVersion,
            installedVersion: requirements.installedVersion,
            lastInstalledVersion: requirements.lastInstalledVersion
        )
        guard let byteLength, byteLength > 0, byteLength <= requirements.maximumArtifactBytes else {
            throw VerificationError.invalidArtifactSize
        }
        return VerifiedRelease(
            version: requirements.expectedVersion,
            architecture: requirements.architecture,
            artifactName: artifactName,
            byteLength: byteLength,
            sha256: sha256Hex
        )
    }

    static func verifyManifest(
        _ payload: Data,
        signature: Data,
        trustedPublicKey: Curve25519.Signing.PublicKey?,
        requirements: Requirements,
        now: Date
    ) throws -> VerifiedRelease {
        guard let trustedPublicKey else { throw VerificationError.noTrustedKey }
        guard !payload.isEmpty, payload.count <= maximumManifestBytes else {
            throw VerificationError.invalidManifest
        }
        guard signature.count == signatureBytes, trustedPublicKey.isValidSignature(signature, for: payload)
        else { throw VerificationError.invalidSignature }

        guard let manifest = try? JSONDecoder().decode(Manifest.self, from: payload),
            manifest.schemaVersion == 1,
            isValidSHA256Hex(manifest.sha256)
        else { throw VerificationError.invalidManifest }

        guard manifest.version == requirements.expectedVersion,
            manifest.platform == "macos",
            manifest.architecture == requirements.architecture,
            manifest.architecture == "arm64" || manifest.architecture == "x86_64",
            manifest.artifactName == requirements.artifactName,
            manifest.artifactName.hasSuffix(".dmg"),
            isPathComponent(manifest.artifactName)
        else { throw VerificationError.unmatchedRelease }

        _ = try verifyVersionFloor(
            expectedVersion: manifest.version,
            installedVersion: requirements.installedVersion,
            lastInstalledVersion: requirements.lastInstalledVersion
        )

        guard manifest.byteLength > 0, manifest.byteLength <= requirements.maximumArtifactBytes else {
            throw VerificationError.invalidArtifactSize
        }
        guard manifest.issuedAt > 0, manifest.expiresAt <= latestUnixSeconds,
            manifest.expiresAt > manifest.issuedAt,
            manifest.expiresAt - manifest.issuedAt <= maximumValiditySeconds
        else { throw VerificationError.invalidTimeWindow }
        let issued = Date(timeIntervalSince1970: TimeInterval(manifest.issuedAt))
        let expires = Date(timeIntervalSince1970: TimeInterval(manifest.expiresAt))
        guard now >= issued, now < expires else { throw VerificationError.invalidTimeWindow }

        return VerifiedRelease(manifest: manifest, expiresAt: expires)
    }

    /// Checks the opened descriptor before reading. A symlink, directory or special file
    /// cannot substitute for the downloaded image, and an oversized image is never read.
    static func verifyArtifact(at url: URL, release: VerifiedRelease) throws {
        try verifyArtifact(at: url, expectedByteLength: release.byteLength, expectedSHA256: release.sha256)
    }

    static func verifyArtifact(at url: URL, expectedByteLength: Int64, expectedSHA256: String) throws {
        try Task.checkCancellation()
        guard url.isFileURL else { throw VerificationError.unreadableArtifact }
        let descriptor = url.withUnsafeFileSystemRepresentation { path in
            guard let path else { return Int32(-1) }
            return Darwin.open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        }
        guard descriptor >= 0 else { throw VerificationError.unreadableArtifact }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? handle.close() }

        var information = stat()
        guard fstat(descriptor, &information) == 0,
            (information.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG)
        else { throw VerificationError.unreadableArtifact }
        guard information.st_size == expectedByteLength else { throw VerificationError.invalidArtifactSize }

        var remaining = expectedByteLength
        var hasher = SHA256()
        while remaining > 0 {
            try Task.checkCancellation()
            let count = Int(min(remaining, Int64(readChunkBytes)))
            guard let bytes = try handle.read(upToCount: count), !bytes.isEmpty else {
                throw VerificationError.invalidArtifactSize
            }
            remaining -= Int64(bytes.count)
            hasher.update(data: bytes)
        }
        try Task.checkCancellation()
        guard (try handle.read(upToCount: 1))?.isEmpty != false else {
            throw VerificationError.invalidArtifactSize
        }
        let digest = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        guard digest == expectedSHA256 else { throw VerificationError.artifactDigestMismatch }
    }

    /// Release paths comprise bounded, single-component ASCII names.
    static func isPathComponent(_ value: String) -> Bool {
        let bytes = value.utf8
        guard !bytes.isEmpty, bytes.count <= 255, value != ".", value != ".." else { return false }
        return bytes.allSatisfy {
            (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0)
                || $0 == 45 || $0 == 46 || $0 == 95
        }
    }
}
