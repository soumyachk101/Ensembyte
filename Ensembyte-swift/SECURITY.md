# Ensembyte Security Policy

## Supported Versions

| Version | Supported          |
| ------- | ------------------ |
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

## Dependency Security

We monitor dependencies for known vulnerabilities via CI. See `.github/workflows/` for the audit pipeline.
