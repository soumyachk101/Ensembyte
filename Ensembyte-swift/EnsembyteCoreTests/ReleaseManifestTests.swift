/**
 * [INPUT]: Uses ephemeral CryptoKit signing keys and temporary synthetic release files.
 * [OUTPUT]: Checks manifest trust, release binding, freshness, artifact integrity, and sidecar failure isolation.
 * [POS]: Verifies the trust boundary before the macOS updater opens any release image.
 * [PROTOCOL]: Update this header on change, then check AGENTS.md
 */
import CryptoKit
import Foundation
import XCTest

@testable import Ensembyte

final class ReleaseManifestTests: XCTestCase {
    func testAuthenticatesExactManifestBytesAndMatchingArtifact() throws {
        let fixture = ReleaseFixture()
        let release = try fixture.authenticate(fixture.manifest())
        try fixture.withArtifact(fixture.artifact) { url in
            try ReleaseManifestVerifier.verifyArtifact(at: url, release: release)
        }
    }

    func testNoTrustedKeyFailsClosed() throws {
        let fixture = ReleaseFixture()
        let data = try fixture.manifest()
        XCTAssertThrowsError(
            try ReleaseManifestVerifier.verifyManifest(
                data, signature: fixture.key.signature(for: data), trustedPublicKey: nil,
                requirements: fixture.requirements(), now: fixture.now
            )
        )
    }

    func testSignatureMustMatchBytesAndTrustedKey() throws {
        let fixture = ReleaseFixture()
        let data = try fixture.manifest()
        let signature = try fixture.key.signature(for: data)
        let unknownKey = Curve25519.Signing.PrivateKey()

        XCTAssertThrowsError(try fixture.authenticate(data, signature: unknownKey.signature(for: data)))
        XCTAssertThrowsError(try fixture.authenticate(data, signature: Data(signature.dropLast())))
        XCTAssertThrowsError(try fixture.authenticate(data + Data([0x20]), signature: signature))
    }

    func testManifestMustMatchRequestedReleasePlatformArchitectureAndAsset() throws {
        let fixture = ReleaseFixture()
        let mismatches: [(String, Any)] = [
            ("version", "2.3.5"),
            ("platform", "linux"),
            ("architecture", "x86_64"),
            ("artifactName", "Ensembyte-2.3.4-x86_64.dmg"),
            ("artifactName", "../Ensembyte-2.3.4-arm64.dmg"),
        ]
        for (field, value) in mismatches {
            XCTAssertThrowsError(
                try fixture.authenticate(fixture.manifest(overrides: [field: value])), field
            )
        }
    }

    func testInstalledVersionAndPreviouslyInstalledFloorPreventRollbackAndReplay() throws {
        let fixture = ReleaseFixture()
        let data = try fixture.manifest()

        XCTAssertThrowsError(try fixture.authenticate(data, requirements: fixture.requirements(installedVersion: "2.3.4")))
        XCTAssertThrowsError(try fixture.authenticate(data, requirements: fixture.requirements(installedVersion: "2.4.0")))
        XCTAssertThrowsError(
            try fixture.authenticate(
                data, requirements: fixture.requirements(installedVersion: "2.3.0", lastInstalledVersion: "2.3.5")
            )
        )
    }

    func testExpiredFutureAndInvalidTimeWindowFailClosed() throws {
        let fixture = ReleaseFixture()
        let now = Int64(fixture.now.timeIntervalSince1970)
        let invalidWindows: [[String: Any]] = [
            ["expiresAt": now],
            ["expiresAt": now - 1],
            ["issuedAt": now + 86_400, "expiresAt": now + 90_000],
            ["issuedAt": now - 60, "expiresAt": now - 61],
        ]
        for overrides in invalidWindows {
            XCTAssertThrowsError(try fixture.authenticate(fixture.manifest(overrides: overrides)))
        }
    }

    func testMalformedManifestUnknownSchemaAndInvalidBoundSizesFailClosed() throws {
        let fixture = ReleaseFixture()
        let invalidFields: [(String, Any)] = [
            ("schemaVersion", 2),
            ("version", "2.3.4-preview"),
            ("sha256", String(repeating: "g", count: 64)),
            ("sha256", String(repeating: "0", count: 63)),
            ("byteLength", 0),
            ("byteLength", -1),
            ("byteLength", 1.5),
            ("byteLength", ReleaseFixture.maximumArtifactBytes + 1),
        ]
        for (field, value) in invalidFields {
            XCTAssertThrowsError(
                try fixture.authenticate(fixture.manifest(overrides: [field: value])), field
            )
        }
        XCTAssertThrowsError(try fixture.authenticate(fixture.manifest(removing: "byteLength")))
        XCTAssertThrowsError(try fixture.authenticate(Data("invalid JSON".utf8)))
        XCTAssertThrowsError(
            try fixture.authenticate(fixture.manifest() + Data(repeating: 0x20, count: 256 * 1024))
        )
    }

    func testSignedDigestMustMatchEqualLengthFile() throws {
        let fixture = ReleaseFixture()
        let release = try fixture.authenticate(fixture.manifest())
        var altered = fixture.artifact
        altered[altered.startIndex] ^= 1
        XCTAssertEqual(altered.count, fixture.artifact.count)
        try fixture.withArtifact(altered) { url in
            XCTAssertThrowsError(try ReleaseManifestVerifier.verifyArtifact(at: url, release: release))
        }
    }

    func testArtifactShortReadAndExtraBytesAreRejected() throws {
        let fixture = ReleaseFixture()
        let release = try fixture.authenticate(fixture.manifest())
        let sizes = [Data(fixture.artifact.dropLast()), fixture.artifact + Data([0])]
        for bytes in sizes {
            try fixture.withArtifact(bytes) { url in
                XCTAssertThrowsError(try ReleaseManifestVerifier.verifyArtifact(at: url, release: release))
            }
        }
    }
}

final class ReleaseVerificationStressTests: XCTestCase {
    func testVerifiesTwoThousandSyntheticReleaseRequests() async throws {
        let fixture = ReleaseFixture()
        let manifest = try fixture.manifest()
        let signature = try fixture.key.signature(for: manifest)
        let publicKey = fixture.key.publicKey
        let requirements = fixture.requirements()
        let now = fixture.now
        let results = await withTaskGroup(of: Int.self) { group in
            for worker in 0..<32 {
                group.addTask {
                    var successful = 0
                    for index in stride(from: worker, to: 2_000, by: 32) {
                        let result = try? ReleaseManifestVerifier.verifyManifest(
                            manifest, signature: index.isMultiple(of: 2) ? signature : Data(repeating: 0, count: 64),
                            trustedPublicKey: publicKey, requirements: requirements, now: now
                        )
                        if (result != nil) == index.isMultiple(of: 2) { successful += 1 }
                    }
                    return successful
                }
            }
            var total = 0
            for await value in group { total += value }
            return total
        }
        XCTAssertEqual(results, 2_000)
    }
}

private struct ReleaseFixture {
    static let maximumArtifactBytes: Int64 = 1_024
    let key = Curve25519.Signing.PrivateKey()
    let artifact = Data("Synthetic release image for the updater trust boundary.".utf8)
    let now = Date(timeIntervalSince1970: 1_795_000_100)
    let version = "2.3.4"
    let assetName = "Ensembyte-2.3.4-arm64.dmg"

    func requirements(
        installedVersion: String = "2.3.3", lastInstalledVersion: String? = nil
    ) -> ReleaseManifestVerifier.Requirements {
        .init(
            expectedVersion: version, installedVersion: installedVersion,
            lastInstalledVersion: lastInstalledVersion, architecture: "arm64",
            artifactName: assetName, maximumArtifactBytes: Self.maximumArtifactBytes
        )
    }

    func manifest(overrides: [String: Any] = [:], removing key: String? = nil) throws -> Data {
        let digest = SHA256.hash(data: artifact).map { String(format: "%02x", $0) }.joined()
        var fields: [String: Any] = [
            "schemaVersion": 1,
            "version": version,
            "platform": "macos",
            "architecture": "arm64",
            "artifactName": assetName,
            "byteLength": artifact.count,
            "sha256": digest,
            "issuedAt": 1_795_000_000,
            "expiresAt": 1_795_003_600,
        ]
        fields.merge(overrides) { _, override in override }
        if let key { fields.removeValue(forKey: key) }
        return try JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys])
    }

    func authenticate(
        _ data: Data, signature: Data? = nil,
        requirements: ReleaseManifestVerifier.Requirements? = nil
    ) throws -> ReleaseManifestVerifier.VerifiedRelease {
        try ReleaseManifestVerifier.verifyManifest(
            data, signature: signature ?? key.signature(for: data), trustedPublicKey: key.publicKey,
            requirements: requirements ?? self.requirements(), now: now
        )
    }

    func withArtifact(_ bytes: Data, _ body: (URL) throws -> Void) throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700]
        )
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appending(path: assetName)
        try bytes.write(to: url)
        try body(url)
    }
}

final class ReleaseUpdatePipelineTests: XCTestCase {
    @MainActor
    func testManifestFetchFailureRemovesPartialMetadataAndStopsUpdate() async throws {
        let inputs = try PipelineFixture()
        defer { inputs.cleanUp() }
        let fixture = inputs.release
        let manifestName = fixture.assetName + ".manifest.json"
        let manifest = try fixture.manifest()
        var requests: [String] = []

        do {
            _ = try await ReleaseUpdatePipeline.prepareFetchingMetadata(
                artifactName: fixture.assetName, trustedPublicKey: fixture.key.publicKey,
                requirements: { fixture.requirements() }, now: { fixture.now }, temporaryDirectory: inputs.root,
                downloadSidecar: { name, destination, limit in
                    requests.append(name)
                    XCTAssertEqual(limit, 65_536)
                    try Data(manifest.prefix(16)).write(to: destination)
                    throw URLError(.networkConnectionLost)
                },
                download: { _, _ in XCTFail("A failed manifest fetch started the artifact download.") },
                stage: { _, _ in
                    XCTFail("A failed manifest fetch reached staging.")
                    return inputs.staged
                }
            )
            XCTFail("The update succeeded after the manifest fetch failed.")
        } catch {
            XCTAssertEqual((error as? URLError)?.code, .networkConnectionLost)
        }
        XCTAssertEqual(requests, [manifestName])
        try inputs.assertInstalledFilesPreserved()
        XCTAssertEqual(try Set(FileManager.default.contentsOfDirectory(atPath: inputs.root.path)), ["installed", "workspace"])
    }

    @MainActor
    func testSignatureFetchFailureRemovesManifestAndPartialSignatureAndStopsUpdate() async throws {
        let inputs = try PipelineFixture()
        defer { inputs.cleanUp() }
        let fixture = inputs.release
        let manifestName = fixture.assetName + ".manifest.json"
        let signatureName = fixture.assetName + ".manifest.sig"
        let manifest = try fixture.manifest()
        let signature = try fixture.key.signature(for: manifest)
        var requests: [String] = []

        do {
            _ = try await ReleaseUpdatePipeline.prepareFetchingMetadata(
                artifactName: fixture.assetName, trustedPublicKey: fixture.key.publicKey,
                requirements: { fixture.requirements() }, now: { fixture.now }, temporaryDirectory: inputs.root,
                downloadSidecar: { name, destination, limit in
                    requests.append(name)
                    if name == manifestName {
                        XCTAssertEqual(limit, 65_536)
                        try manifest.write(to: destination)
                        return
                    }
                    XCTAssertEqual(name, signatureName)
                    XCTAssertEqual(limit, 64)
                    try Data(signature.prefix(16)).write(to: destination)
                    throw URLError(.timedOut)
                },
                download: { _, _ in XCTFail("A failed signature fetch started the artifact download.") },
                stage: { _, _ in
                    XCTFail("A failed signature fetch reached staging.")
                    return inputs.staged
                }
            )
            XCTFail("The update succeeded after the signature fetch failed.")
        } catch {
            XCTAssertEqual((error as? URLError)?.code, .timedOut)
        }
        XCTAssertEqual(requests, [manifestName, signatureName])
        try inputs.assertInstalledFilesPreserved()
        XCTAssertEqual(try Set(FileManager.default.contentsOfDirectory(atPath: inputs.root.path)), ["installed", "workspace"])
    }

    @MainActor
    func testVerifiedDownloadStagesAndRemovesTemporaryImage() async throws {
        let fixture = ReleaseFixture()
        let inputs = try PipelineFixture(release: fixture)
        defer { inputs.cleanUp() }
        let manifest = try fixture.manifest()
        let signature = try fixture.key.signature(for: manifest)
        var verifiedFile: URL?
        var phases: [String] = []
        let result = try await ReleaseUpdatePipeline.prepareFetchingMetadata(
            artifactName: fixture.assetName, trustedPublicKey: fixture.key.publicKey,
            requirements: { fixture.requirements() }, now: { fixture.now }, temporaryDirectory: inputs.root,
            downloadSidecar: { name, destination, _ in
                phases.append(name)
                switch name {
                case fixture.assetName + ".manifest.json": try manifest.write(to: destination)
                case fixture.assetName + ".manifest.sig": try signature.write(to: destination)
                default: XCTFail("Unexpected release sidecar.")
                }
            },
            download: { url, size in
                phases.append("artifact")
                XCTAssertEqual(size, Int64(fixture.artifact.count))
                try fixture.artifact.write(to: url)
            },
            stage: { url, _ in
                phases.append("stage")
                XCTAssertEqual(try Data(contentsOf: url), fixture.artifact)
                verifiedFile = url
                return inputs.staged
            }
        )
        XCTAssertEqual(result, inputs.staged)
        XCTAssertEqual(phases, [fixture.assetName + ".manifest.json", fixture.assetName + ".manifest.sig",
                                "artifact", "stage"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: try XCTUnwrap(verifiedFile).path))
        try inputs.assertInstalledFilesPreserved()
        XCTAssertEqual(try Set(FileManager.default.contentsOfDirectory(atPath: inputs.root.path)), ["installed", "workspace"])
    }

    @MainActor
    func testInvalidSignatureStopsBeforeDownloadOrStaging() async throws {
        let inputs = try PipelineFixture()
        defer { inputs.cleanUp() }
        do {
            _ = try await inputs.prepare(
                signature: Data(repeating: 0, count: 64),
                download: { _, _ in XCTFail("Unauthenticated manifest started a download.") },
                stage: { _, _ in
                    XCTFail("Unauthenticated manifest reached staging.")
                    return inputs.staged
                }
            )
            XCTFail("Unauthenticated manifest succeeded.")
        } catch {
            try inputs.assertInstalledFilesPreserved()
        }
    }

    @MainActor
    func testInterruptedDownloadCleansPartialImageWithoutStaging() async throws {
        let inputs = try PipelineFixture()
        defer { inputs.cleanUp() }
        var attemptedDownload: URL?
        do {
            _ = try await inputs.prepare(
                download: { url, _ in
                    attemptedDownload = url
                    try Data("partial download".utf8).write(to: url)
                    throw URLError(.networkConnectionLost)
                },
                stage: { _, _ in
                    XCTFail("Interrupted download reached staging.")
                    return inputs.staged
                }
            )
            XCTFail("Interrupted download succeeded.")
        } catch {
            XCTAssertFalse(FileManager.default.fileExists(atPath: try XCTUnwrap(attemptedDownload).path))
            try inputs.assertInstalledFilesPreserved()
        }
    }

    @MainActor
    func testDigestFailureStopsStagingAndCleansImage() async throws {
        let inputs = try PipelineFixture()
        defer { inputs.cleanUp() }
        var attemptedDownload: URL?
        do {
            _ = try await inputs.prepare(
                download: { url, size in
                    attemptedDownload = url
                    try Data(repeating: 0, count: Int(exactly: size) ?? 0).write(to: url)
                },
                stage: { _, _ in
                    XCTFail("A digest mismatch reached staging.")
                    return inputs.staged
                }
            )
            XCTFail("A digest mismatch succeeded.")
        } catch {
            XCTAssertFalse(FileManager.default.fileExists(atPath: try XCTUnwrap(attemptedDownload).path))
            try inputs.assertInstalledFilesPreserved()
        }
    }
}

private struct PipelineFixture {
    let release: ReleaseFixture
    let root: URL
    let installed: URL
    let workspace: URL
    let staged: URL

    init(release: ReleaseFixture = ReleaseFixture()) throws {
        self.release = release
        root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        installed = root.appending(path: "installed")
        workspace = root.appending(path: "workspace")
        staged = root.appending(path: "staged")
        try FileManager.default.createDirectory(
            at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700]
        )
        try Data("current app".utf8).write(to: installed)
        try Data("user workspace".utf8).write(to: workspace)
    }

    @MainActor
    func prepare(
        signature: Data? = nil,
        download: @MainActor (URL, Int64) async throws -> Void,
        stage: @MainActor (URL, ReleaseManifestVerifier.VerifiedRelease) async throws -> URL
    ) async throws -> URL {
        let data = try release.manifest()
        return try await ReleaseUpdatePipeline.prepare(
            manifest: data, signature: signature ?? release.key.signature(for: data),
            trustedPublicKey: release.key.publicKey, requirements: release.requirements(),
            now: release.now, temporaryDirectory: root, download: download, stage: stage
        )
    }

    func assertInstalledFilesPreserved() throws {
        XCTAssertEqual(try String(contentsOf: installed, encoding: .utf8), "current app")
        XCTAssertEqual(try String(contentsOf: workspace, encoding: .utf8), "user workspace")
    }

    func cleanUp() { try? FileManager.default.removeItem(at: root) }
}

final class ReleaseAssetURLPolicyTests: XCTestCase {
    func testOnlyExpectedPublishedAssetIsAccepted() throws {
        let repository = try url("https://github.com/example-org/fixture")
        let asset = "Ensembyte-2.3.4-arm64.dmg"
        let canonical = "https://github.com/example-org/fixture/releases/download/v2.3.4/\(asset)"
        XCTAssertTrue(
            ReleaseAssetURLPolicy.isPublishedAsset(
                try url(canonical), repository: repository, tag: "v2.3.4", name: asset
            )
        )
        let otherURLs = [
            "https://github.com/example-org/another/releases/download/v2.3.4/\(asset)",
            "https://github.com/example-org/fixture/releases/download/v2.3.3/\(asset)",
            "https://github.com/example-org/fixture/releases/download/v2.3.4/Ensembyte.dmg",
            "http://github.com/example-org/fixture/releases/download/v2.3.4/\(asset)",
            "https://example.invalid/example-org/fixture/releases/download/v2.3.4/\(asset)",
        ]
        for other in otherURLs {
            XCTAssertFalse(
                ReleaseAssetURLPolicy.isPublishedAsset(
                    try url(other), repository: repository, tag: "v2.3.4", name: asset
                )
            )
        }
    }

    func testAssetRedirectUsesHTTPSAndDoesNotForwardAuthorizationAcrossHosts() throws {
        let source = try url("https://api.github.com/repos/example-org/fixture/releases/assets/123")
        var githubAssetRequest = URLRequest(
            url: try url("https://release-assets.githubusercontent.com/synthetic/123?token=example")
        )
        githubAssetRequest.setValue("Bearer fixture-token", forHTTPHeaderField: "Authorization")
        let redirected = try XCTUnwrap(
            ReleaseAssetURLPolicy.redirectedRequest(from: source, to: githubAssetRequest)
        )
        XCTAssertEqual(redirected.url, githubAssetRequest.url)
        XCTAssertNil(redirected.value(forHTTPHeaderField: "Authorization"))

        for destination in [
            "http://release-assets.githubusercontent.com/synthetic/123",
            "https://unexpected.example.invalid/synthetic/123",
        ] {
            XCTAssertNil(
                ReleaseAssetURLPolicy.redirectedRequest(
                    from: source, to: URLRequest(url: try url(destination))
                )
            )
        }
    }

    private func url(_ value: String) throws -> URL {
        try XCTUnwrap(URL(string: value))
    }
}


@MainActor
final class ReleaseDiscoveryTests: XCTestCase {
    func testInlineInstallRequiresBothCanonicalSignedSidecars() throws {
        let root = "https://github.com/soumyachk101/Ensembyte/releases/download/v2.3.4/"
        let name = "Ensembyte-2.3.4.dmg"
        let image = asset(name, url: root + name)
        let manifest = asset(name + ".manifest.json", url: root + name + ".manifest.json")
        let signature = asset(name + ".manifest.sig", url: root + name + ".manifest.sig", size: 64)
        let legacy = try release([image, manifest])
        XCTAssertEqual(UpdateChecker.newestRelease(in: [legacy])?.hasSignedManifest, false)
        let signed = try release([image, manifest, signature])
        XCTAssertEqual(UpdateChecker.newestRelease(in: [signed])?.hasSignedManifest, true)
        let mismatched = asset(name + ".manifest.sig", url: root + "another.dmg.manifest.sig", size: 64)
        let unbound = try release([image, manifest, mismatched])
        XCTAssertEqual(UpdateChecker.newestRelease(in: [unbound])?.hasSignedManifest, false)
    }

    private func asset(_ name: String, url: String, size: Int = 1_000) -> [String: Any] {
        ["id": 5, "name": name, "browser_download_url": url, "size": size]
    }

    private func release(_ assets: [[String: Any]]) throws -> GitHubRelease {
        let payload: [String: Any] = ["tag_name": "v2.3.4", "draft": false, "prerelease": false, "assets": assets]
        return try JSONDecoder().decode(GitHubRelease.self, from: JSONSerialization.data(withJSONObject: payload))
    }
}
