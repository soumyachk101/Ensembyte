# Swift release checklist

<!--
[INPUT]: Uses the pinned Swift project settings, test receipts, and local release artifacts.
[OUTPUT]: Records evidence for an exact candidate and a local publication dry run.
[POS]: Links native qualification to the release trust and owner approval policy.
[PROTOCOL]: Update this header on change, then check AGENTS.md
-->

Use one clean Swift checkout at one full commit SHA for [issue #79](https://github.com/soumyachk101/Ensembyte/issues/79). Run the commands from `Ensembyte-swift/`. Keep logs and artifacts outside the checkout. Record Pass, Fail, or Pending with the evidence path or reason for each gate. A different SHA, a rebuilt DMG, or regenerated sidecars require new evidence for the affected checks. [PR #98](https://github.com/soumyachk101/Ensembyte/pull/98) provides historical fixture evidence only.

| Candidate | Evidence |
| --- | --- |
| Full SHA, clean checkout, and release-scope issue or PR links | |
| Operator and UTC date | |
| Mac model, Apple silicon chip, and architecture | |
| macOS version and build | |
| Xcode version and build, selected developer directory, macOS SDK, and Swift | |
| Python and OpenSSL versions | |
| Marketing version, bundle build number, and proposed `vX.Y.Z` tag | |

The committed project baseline is Apple silicon `arm64`, minimum macOS 26.0, Swift 6, and app version `1.1.32` build `16`. Use Xcode 26.6 or later with the macOS SDK 26 or later, Python 3.9 or later, and OpenSSL 3 for signing fixtures. The [security support policy](SECURITY.md#supported-versions) lists `1.1.x` and `1.0.x` as supported. Use the pinned project's marketing version for the intended tag. Check the destination for an existing tag and release before production qualification. If that version already points to another SHA, select a new version through the release workflow and qualify its new SHA. A fixture-only dry run can use the existing version when the receipt records that it is already published.

## Native and hosted evidence

Set `release_sha` to the approved full SHA and `ENSEMBYTE_OPENSSL` to an absolute OpenSSL 3 path. Stop if the checkout differs from the pin or the runner reports local changes. Keep the toolchain output, Python log, `Verification.txt`, and `Test.xcresult`.

```sh
git rev-parse HEAD
test "$(git rev-parse HEAD)" = "$release_sha"
/usr/sbin/sysctl hw.model machdep.cpu.brand_string
uname -m
sw_vers
xcode-select -p
xcodebuild -version
xcrun --sdk macosx --show-sdk-version
swift --version
python3 --version
"$ENSEMBYTE_OPENSSL" version

test_results="$(mktemp -d "${TMPDIR:-/tmp}/ensembyte-swift-tests.XXXXXX")"
PYTHONDONTWRITEBYTECODE=1 ENSEMBYTE_OPENSSL="$ENSEMBYTE_OPENSSL" \
  python3 -m unittest discover -s scripts -p 'test_*.py'
scripts/test_swift.sh "$test_results"
```

- [ ] Python helper tests. Record counts, failures, and skips. Confirm the OpenSSL-backed signing tests ran. Evidence ____
- [ ] Isolated XCTest on the pinned SHA. Record counts, failures, and opt-in skips. Confirm `Verification.txt` reports a clean checkout and the unsigned Debug host built. Evidence ____
- [ ] Credential scans of Swift source, the Git index, and the Debug bundle. Record all three results from `test_swift.sh`. Keep diagnostics redacted. Evidence ____
- [ ] [Swift CI](https://github.com/soumyachk101/Ensembyte/actions/workflows/swift-macos.yml). Record the run URL, actual checkout SHA, completed `Build and test macOS App` outcome, and `swift-xctest-results` link. The dependency review job runs on PRs. Evidence ____
- [ ] [Swift CodeQL](https://github.com/soumyachk101/Ensembyte/actions/workflows/codeql.yml). Record the run URL, actual checkout SHA, completed `CodeQL Analysis (Swift)` outcome, and alert disposition. Evidence ____

The baseline hosted workflows select Xcode 26.6 on the arm64 macOS 26 runner. Confirm the selected runner and Xcode at the pinned SHA. Swift CodeQL uses a traced build with Rosetta 2 and the Metal component. Record an absent, queued, cancelled, or different-SHA run as Pending until a completed run for the candidate is available. A failed run stays Fail. See the [native verification instructions](README.md#native-tests-and-ci).

## Unsigned Release and local DMG

Use fresh derived data and pinned package resolution. Set `release_version` to the candidate's marketing version. Stage a copy so packaging leaves the built app untouched while verifying its signature inside the staging folder.

```sh
release_root="$(mktemp -d "${TMPDIR:-/tmp}/ensembyte-swift-release.XXXXXX")"
xcodebuild -project Ensembyte.xcodeproj -scheme Ensembyte -configuration Release \
  -destination 'platform=macOS,arch=arm64' -derivedDataPath "$release_root" \
  -onlyUsePackageVersionsFromResolvedFile ARCHS=arm64 CODE_SIGNING_ALLOWED=NO build

release_app="$release_root/Build/Products/Release/Ensembyte.app"
python3 scripts/check_swift_credentials.py --bundle "$release_app"
mkdir "$release_root/stage"
ditto "$release_app" "$release_root/stage/Ensembyte.app"
dmg="$release_root/Ensembyte-$release_version-arm64.dmg"
scripts/package_dmg.sh --app "$release_root/stage/Ensembyte.app" --output "$dmg"
hdiutil verify "$dmg"

mount_path="$(mktemp -d "${TMPDIR:-/tmp}/ensembyte-swift-mount.XXXXXX")"
hdiutil attach "$dmg" -readonly -nobrowse -noautoopen -mountpoint "$mount_path"
mounted_app="$mount_path/Ensembyte.app"
diskutil info "$mount_path"
ls -la "$mount_path"
readlink "$mount_path/Applications"
plutil -p "$mounted_app/Contents/Info.plist"
lipo -archs "$mounted_app/Contents/MacOS/Ensembyte"
codesign -dv --verbose=4 "$mounted_app"
codesign --verify --deep --strict --verbose=2 "$mounted_app"
python3 scripts/check_swift_credentials.py --bundle "$mounted_app"
python3 scripts/check_swift_release_bundle.py --app "$mounted_app" --root .
cmp Ensembyte/Resources/ReleaseSigningPublicKey.txt \
  "$mounted_app/Contents/Resources/ReleaseSigningPublicKey.txt"
otool -L "$mounted_app/Contents/MacOS/Ensembyte"
ls -la "$mounted_app/Contents/Resources"
# Inspect the dependency and license inventory below before detaching.
hdiutil detach "$mount_path"
stat -f %z "$dmg"
shasum -a 256 "$dmg"
```

- [ ] Release build log and built bundle scan. Confirm arm64 and `CODE_SIGNING_ALLOWED=NO`. Evidence ____
- [ ] Verified, read-only DMG inspection. Record volume name `Ensembyte`, `Ensembyte.app`, `Applications` pointing to `/Applications`, `.background.tiff`, `.DS_Store`, `.VolumeIcon.icns`, and mounted bundle scan. Confirm `org.ensembyte.desktop`, the expected short version and build, `LSMinimumSystemVersion` 26.0, arm64 executable, and the pinned public-key resource. Record observed Apple code signature and successful detach. Confirm `package_dmg.sh` and mounted `codesign --verify --deep --strict` pass without suppressed errors. Evidence ____
- [ ] Dependency and license inventory. Retain the pinned `Package.resolved`, app linkage and bundle inventory. Confirm the app's MIT `LICENSE` and full pinned SwiftTerm MIT notice in `Contents/Resources/THIRD_PARTY_NOTICES.md`. Baseline pins are SwiftTerm `1.20.0` (`5d14406844143538cd8f8851d2d8a67c1fe443e5`, linked into the app) and Swift Argument Parser `1.8.2` (`6a52f3251125d74daf04fcbd5e6f08a75d074382`, Apache-2.0 with Swift runtime exception, resolved for SwiftTerm's separate Termcast executable). Confirm actual shipped contents and record any additional components and notices. Evidence ____ [SwiftTerm license](https://github.com/migueldeicaza/SwiftTerm/blob/5d14406844143538cd8f8851d2d8a67c1fe443e5/LICENSE), [Swift Argument Parser license](https://github.com/apple/swift-argument-parser/blob/6a52f3251125d74daf04fcbd5e6f08a75d074382/LICENSE.txt).
- [ ] Final DMG exact filename, byte length, SHA-256, and evidence path ____

## Exact Ed25519 evidence and publication dry run

Sign the final DMG locally with a disposable fixture key, using the existing helper. The app retains the committed release public pin. Supply the fixture pin separately to the helper and use the native verifier fixtures for the updater path. Ed25519 authenticates the exact manifest and binds the DMG before the updater mounts it. Apple code signing validates the app bundle. Ad-hoc signing supplies no Developer ID, and the Ed25519 sidecars grant no notarization or Gatekeeper approval.

```sh
fixture_keys="$(mktemp -d "${TMPDIR:-/tmp}/ensembyte-swift-fixture-keys.XXXXXX")"
dry_run="$(mktemp -d "${TMPDIR:-/tmp}/ensembyte-swift-dry-run.XXXXXX")"
(umask 077
 "$ENSEMBYTE_OPENSSL" genpkey -algorithm ED25519 -out "$fixture_keys/key.pem"
 "$ENSEMBYTE_OPENSSL" pkey -in "$fixture_keys/key.pem" -pubout -outform DER \
   -out "$fixture_keys/public.der"
 tail -c 32 "$fixture_keys/public.der" | base64 > "$fixture_keys/pin.txt")

python3 scripts/sign_swift_release.py \
  --artifact "$dmg" --version "$release_version" \
  --private-key "$fixture_keys/key.pem" --public-key-pin "$fixture_keys/pin.txt" \
  --output-directory "$dry_run" --valid-days 30 --openssl "$ENSEMBYTE_OPENSSL"
manifest="$dry_run/$(basename "$dmg").manifest.json"
signature="$dry_run/$(basename "$dmg").manifest.sig"
"$ENSEMBYTE_OPENSSL" pkeyutl -verify -pubin -keyform DER \
  -inkey "$fixture_keys/public.der" -rawin -in "$manifest" -sigfile "$signature"
test "$(stat -f %z "$signature")" -eq 64
stat -f '%z %N' "$dmg" "$manifest" "$signature"
shasum -a 256 "$dmg" "$manifest" "$signature"
cat "$manifest"
```

- [ ] Verify the raw 64-byte signature over the original JSON bytes, including its trailing newline. Confirm schema `1`, the tag's version without `v`, platform `macos`, architecture `arm64`, exact DMG filename, byte length, and SHA-256. Record the UTC verification time and the manifest's `issuedAt` and `expiresAt` Unix seconds. Require `issuedAt ≤ now < expiresAt`. The helper defaults to 30 days and accepts 1–90 days. Retain the original bytes and public verification evidence. Evidence ____
- [ ] Record a local publication receipt for the intended SHA and tag `v<release_version>` with the documented destination `soumyachk101/Ensembyte`. List the exact three files `Ensembyte-<release_version>-arm64.dmg`, `Ensembyte-<release_version>-arm64.dmg.manifest.json`, and `Ensembyte-<release_version>-arm64.dmg.manifest.sig`, with each exact path, size, and SHA-256. Record the release notes path, whether the destination already has the tag, and the planned website version and changelog update. Use fixture credentials only. Leave tags and GitHub records untouched and keep the receipt and artifacts local. Receipt ____

The [README packaging example](README.md#packaging-the-macos-dmg) uses the versioned filename required by the signer. The legacy `scripts/publish_release.sh` creates a tag and uploads an image without the required Ed25519 sidecars. The legacy `scripts/release.sh` uses Apple signing and notarization. Use the local commands above for this qualification and the paired metadata contract in [SECURITY.md](SECURITY.md#swift-release-signing) when planning an authorized publication.

## Updater fixtures and smoke matrix

Use the isolated suite above. Attach the relevant test cases from `Test.xcresult`, with a result for each row.

| Fixture | Expected evidence | Result and link |
| --- | --- | --- |
| `ReleaseManifestTests` and `ReleaseUpdatePipelineTests` happy path | Correct signed bytes and DMG pass, then staging runs and temporary files are removed. | |
| `ReleaseDiscoveryTests` and metadata fetch failures | The signed path requires both canonical sidecars. Existing digest-only releases can use a valid published SHA-256. If a selected sidecar fetch fails, the pipeline stops and cleans partial files. Always publish both signed sidecars for new releases. | |
| `ReleaseManifestTests` and `ReleaseUpdatePipelineTests` rejection cases | Expired or invalid windows, wrong key, altered manifest or signature, wrong asset binding, and changed DMG bytes including equal-size changes fail closed. Pipeline failures stop before staging. | |
| `ReleaseManifestTests` and `ReleaseRollbackTests` | Stale updates fail the installed-version floor. A failed replacement after the original moves restores it, preserves recovery files and workspace, and cleans staging. | |

| Smoke check | Required evidence | Status and evidence |
| --- | --- | --- |
| Offline manual bootstrap verification | Rehearse on the local DMG. Get the expected digest via an independently authenticated channel and compare it with `shasum -a 256` before mounting. Confirm the mounted public pin matches the independently approved pin. Record channel, digest match, and public fingerprint. Fixture signing exercises the local mechanics. Production bootstrap requires the owner's independently authenticated digest and pin. | ____ |
| First install, launch, and manual or inline update | Explicit owner permission and an isolated Apple silicon Mac profile. Record macOS version including whether 26.0 was exercised, Gatekeeper behavior, launch, and update outcome. | Pending if authorization or hardware is unavailable ____ |
| Visible Finder and app smoke | Explicit permission and a graphical session. Record installer styling, startup, one local workspace flow, and the visible update state. | Pending if authorization or graphical session is unavailable ____ |
| Real provider and GitHub account smoke | Explicit permission and authorized test accounts. Record provider/CLI version and auth mode, one real turn/cancel or GitHub operation, and compatibility limits by provider. Local mocks cover only fixture behavior. | Pending for unavailable or unauthorized providers/accounts ____ |

## Owner gates before production distribution

- [ ] Confirm release-key custody privately. Record owner approval, public fingerprint and pin match, approved signing host, and authenticated media/transfer. Keep the private key on the offline machine or owner-controlled encrypted storage, with owner-only access, outside the checkout, build inputs, CI, logs, and release assets. On a separately authorized production run, follow the [offline signing procedure](SECURITY.md#offline-signing). Compare the approved DMG hash before and after transfer, and verify both exact sidecars with the approved public pin before staging the three files together. Approval reference ____
- [ ] Confirm private credential incident maintenance. Record the owner's disposition through the private security channel, including applicable revocation, authorized rotation, review of logs and permissions, inventory of historical source and distributed assets, and scanner evidence for any replacement. Require explicit authorization before rewriting history or replacing past release assets. Private approval reference ____
- [ ] Confirm the [bootstrap and rotation plan](SECURITY.md#bootstrap-rotation-and-revocation). For a new or replacement key, authenticate its public fingerprint independently and distribute a separately verified bootstrap build containing the new pin before devices can trust updates signed by it. If compromise is suspected, stop distribution under that key and use the independently authenticated channel to direct users to the replacement bootstrap. Record owner approval and any pending install or smoke checks before any publication decision. Approval reference ____
