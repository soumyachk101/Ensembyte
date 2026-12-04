# Ensembyte Security Policy

## Supported Versions

| Version | Supported          |
| ------- | ------------------ |
| 1.1.x   | :white_check_mark: |
| 1.0.x   | :white_check_mark: |
| < 1.0   | :x:                |

## Reporting a Vulnerability

Please report security vulnerabilities privately — do not open a public issue.

- **GitHub Security Advisory:** Use the "Security" tab on GitHub to privately report a vulnerability
- **Email:** soumya.chk101@gmail.com (security-only, monitored weekly)

We will acknowledge your report within 48 hours and provide a detailed response within 7 days, including a timeline for a fix.

## Security Best Practices for Contributors

- Use synthetic credentials in fixtures. Keep real credentials out of the repository, build inputs, and test results.
- All credential handling must go through secure storage mechanisms (e.g., system keychain), never in plaintext
- Network calls must use HTTPS and validate certificates
- All user-supplied input must be sanitized and validated before processing
- Process spawning and command execution must sanitize all inputs

## Swift GitHub credentials

Connect GitHub through browser sign-in, a personal token, or your GitHub CLI login. Ensembyte stores its own GitHub credentials in Keychain. Bot mode requires an explicitly configured key for the Ensembyte GitHub App in Source Control settings. The app checks token expiry when it starts an app-owned GitHub operation. General subprocesses use the user's login environment. Disconnect clears app credentials for future operations. A running GitHub operation retains the credentials supplied at launch. Revoke the credential at GitHub to invalidate it for running operations.

From `Ensembyte-swift/`, run the source and artifact checks with Python 3.9 or later.

```sh
python3 scripts/check_swift_credentials.py --source Ensembyte
python3 scripts/check_swift_credentials.py --bundle "/path/to/Ensembyte.app"
python3 -m unittest discover -s scripts -p 'test_check_swift_credentials.py'
```

The DMG packager runs the bundle check before signing or staging the app. The scanner detects known GitHub token prefixes and private-key indicators. It reports counts and scan failures without printing matching content or file names.

Keep any credential incident and its evidence in the private security channel. The repository owner should revoke the affected credentials, rotate authorized keys where needed, and review logs and permissions. The owner should also inventory historical source and distributed artifacts, coordinate cleanup, and confirm that replacement artifacts pass the checks. Obtain explicit authorization before rewriting Git history or replacing released artifacts.

## Swift release signing

Production Swift builds pin the Ed25519 public key in
`Ensembyte/Resources/ReleaseSigningPublicKey.txt`. The update manifest binds the
release version, macOS architecture, exact DMG name, byte length, SHA-256, and
validity window. The updater checks the detached signature and downloaded
image before mounting. This signature verifies the origin of the release
and does not change Gatekeeper policy or grant Apple notarization.

### Offline signing

1. Build and package the final arm64 DMG on the release machine. Use a stable
   versioned name such as `Ensembyte-2.3.4.dmg` or
   `Ensembyte-2.3.4-arm64.dmg`. Record its SHA-256 before transfer.
2. Transfer the image and a separately authenticated copy of the public pin
   onto the offline signing machine using owner-controlled media. Confirm the
   image digest after transfer. Keep the private key on the offline machine
   or owner-controlled encrypted storage. Restrict its file permissions to
   the owner. Keep it outside the repository and out of logs, build inputs,
   upload folders, CI, and release assets.
3. Run the helper with Python 3.9 or later and OpenSSL 3. Set the required
   paths for that machine. The existing output directory must allow writes
   only by its owner.

```sh
python3 scripts/sign_swift_release.py \
  --artifact /transfer/Ensembyte-2.3.4-arm64.dmg \
  --version 2.3.4 \
  --private-key /offline/keys/release-ed25519.pem \
  --public-key-pin /transfer/ReleaseSigningPublicKey.txt \
  --output-directory /transfer/signed-metadata \
  --valid-days 30
```

The helper creates `<DMG name>.manifest.json` and
`<DMG name>.manifest.sig`. The signature is a raw 64-byte Ed25519 signature
over the exact JSON bytes, including the trailing newline. Keep the signed
file bytes and filenames unchanged. The helper verifies the detached signature
locally and preserves any existing sidecars. It only writes local files.

Transfer the two sidecars back to the release machine. Confirm the approved
image still matches the signed digest and has the exact filename from the
manifest. Publish the image and both sidecars together under its matching
`vX.Y.Z` release tag through the separately authorized release workflow.

### Bootstrap, rotation, and revocation

- Distribute the first app build that contains the pin through a separately
  authenticated release channel. Give users the trusted image digest through
  that channel so they can verify the manual download before installing.
- For rotation, provision the next key offline. Verify its public fingerprint
  independently and distribute a fresh bootstrap build with the new pin.
  Users must have the new pinned build before its key can authenticate updates.
- If the private key is suspected to be compromised, stop distributing
  updates signed with that key. Notify users through the independently authenticated
  release channel and direct them to a separately verified bootstrap build
  with a replacement pin. Installed copies trust their embedded key, so
  changing the public resource in the repository cannot revoke an older
  build's pin.

## Dependency Security

We monitor dependencies for known vulnerabilities via CI. See `.github/workflows/` for the audit pipeline.
