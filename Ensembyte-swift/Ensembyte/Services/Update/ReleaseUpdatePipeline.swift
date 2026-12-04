/**
 * [INPUT]: Uses the release verifier and injected sidecar download, image download, and staging operations.
 * [OUTPUT]: Stages a fresh authenticated update and removes transient metadata and image files on all exits.
 * [POS]: Orders the release operations before AppUpdater hands a staged bundle to the installer.
 * [PROTOCOL]: Update this header on change, then check AGENTS.md
 */
import CryptoKit
import Foundation

enum ReleaseUpdatePipeline {
    @MainActor
    static func prepareFetchingMetadata(
        artifactName: String,
        trustedPublicKey: Curve25519.Signing.PublicKey?,
        requirements: @MainActor () -> ReleaseManifestVerifier.Requirements,
        now: @MainActor () -> Date = { .now },
        temporaryDirectory: URL,
        downloadSidecar: @MainActor (String, URL, Int64) async throws -> Void,
        download: @MainActor (URL, Int64) async throws -> Void,
        stage: @MainActor (URL, ReleaseManifestVerifier.VerifiedRelease) async throws -> URL
    ) async throws -> URL {
        let metadata = temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        let files = FileManager.default
        try files.createDirectory(at: metadata, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? files.removeItem(at: metadata) }

        func readSidecar(_ suffix: String, limit: Int64) async throws -> Data {
            let name = artifactName + suffix
            let destination = metadata.appending(path: name, directoryHint: .notDirectory)
            try await downloadSidecar(name, destination, limit)
            return try Data(contentsOf: destination)
        }

        let manifest = try await readSidecar(".manifest.json", limit: Int64(ReleaseManifestVerifier.maximumManifestBytes))
        let signature = try await readSidecar(".manifest.sig", limit: Int64(ReleaseManifestVerifier.signatureBytes))
        return try await prepare(
            manifest: manifest, signature: signature, trustedPublicKey: trustedPublicKey,
            requirements: requirements(), now: now(), temporaryDirectory: metadata, download: download, stage: stage
        )
    }

    /// The downloader writes only to this attempt's image. The staging operation owns
    /// its separate output directory and must finish using the image before returning.
    @MainActor
    static func prepare(
        manifest: Data,
        signature: Data,
        trustedPublicKey: Curve25519.Signing.PublicKey?,
        requirements: ReleaseManifestVerifier.Requirements,
        now: Date,
        temporaryDirectory: URL,
        download: @MainActor (URL, Int64) async throws -> Void,
        stage: @MainActor (URL, ReleaseManifestVerifier.VerifiedRelease) async throws -> URL
    ) async throws -> URL {
        try Task.checkCancellation()
        let clock = ContinuousClock()
        let started = clock.now
        let release = try ReleaseManifestVerifier.verifyManifest(
            manifest, signature: signature, trustedPublicKey: trustedPublicKey,
            requirements: requirements, now: now
        )

        let attempt = temporaryDirectory.appending(path: "EnsembyteUpdate-\(UUID())", directoryHint: .isDirectory)
        let files = FileManager.default
        try files.createDirectory(at: attempt, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? files.removeItem(at: attempt) }

        let image = attempt.appending(path: release.artifactName, directoryHint: .notDirectory)
        try await download(image, release.byteLength)
        try await verifyDownloadedImage(image, release: release)
        try Task.checkCancellation()
        let elapsed = started.duration(to: clock.now).components
        let seconds = Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18
        guard now.addingTimeInterval(seconds) < release.expiresAt else {
            throw ReleaseManifestVerifier.VerificationError.invalidTimeWindow
        }
        return try await stage(image, release)
    }

    @concurrent
    private static func verifyDownloadedImage(
        _ url: URL, release: ReleaseManifestVerifier.VerifiedRelease
    ) async throws {
        try ReleaseManifestVerifier.verifyArtifact(at: url, release: release)
    }
}
