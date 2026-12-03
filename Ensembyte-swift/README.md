# Ensembyte for macOS

[![License: MIT](https://img.shields.io/badge/License-MIT-blue.svg)](LICENSE)
[![Swift](https://img.shields.io/badge/Swift-6.0-orange.svg?logo=swift)](project.yml)
[![macOS](https://img.shields.io/badge/macOS-Apple%20Silicon%20(macOS%2026%2B)-black.svg?logo=apple)]()
[![Releases](https://img.shields.io/badge/DMG-Ensembyte-blue)](https://github.com/soumyachk101/Ensembyte/releases)

**Ensembyte for macOS** is the official native macOS desktop client for AI coding agents, handcrafted in **Swift 6 and SwiftUI** using Apple's **Liquid Glass** design language.

It connects directly to local coding agent CLIs (Claude Code, Codex, Cursor, Grok, Pi, Devin, Hermes, DeepSeek, Antigravity, and more) — running purely on your own hardware and existing subscriptions with zero middleware and zero telemetry.

> **Platform Scope:** Ensembyte-swift is **exclusively engineered for macOS** (Apple silicon / macOS 26+).
> For Windows and Linux, please use the companion Rust/GPUI client: **[Ensembyte-rust](../Ensembyte-rust)**.

---

## Highlights

- **Pure SwiftUI & Liquid Glass:** Crafted with genuine Apple AppKit and SwiftUI components, delivering responsive glass surfaces, smooth translucent vibrancy, and 26 bespoke color themes.
- **Hydra Multi-Agent Orchestration:** One lead agent plans and delegates work to up to 8 parallel heads, each operating in an isolated git worktree, automatically merged upon completion.
- **Direct GitHub Repository Cloning:** Single-click repository cloning directly from the Welcome screen, the Sidebar's "Add project" menu, and `File › Clone from GitHub…`.
- **Precision Effort Slider & Thinking Block:** 28pt rounded-rect track layout with pearl-white elevated puck, live reasoning tier gradients, and animated thinking shader orbs with real-time duration tracking.
- **Realtime Voice Agent Mode & Local Dictation:** Hands-free voice interactions with interactive Orb visualizer, Codex voice host, and private on-device dictation via SpeechAnalyzer.
- **AppZoom Interface Scaling:** Direct keyboard shortcuts (`⌘+`, `⌘-`, `⌘0`) in the Window menu to scale the entire application proportionally.
- **Interactive Pro Diff Review & Split Inspector:** Side-by-side split and unified diff review, intra-line word-level highlights, inline code commenting, and per-file accept/revert actions with instant cache invalidation.
- **Local Credential Security:** Seamless integration with the macOS Keychain for API keys, multi-account configurations, and GitHub tokens.
- **MCP Integration:** Model Context Protocol client with preconfigured developer, filesystem, and browser tools.

---

## Installation

The Apple silicon (`arm64`) `.dmg` is available from the releases page. Check the release notes for its signing status.
👉 **[Ensembyte Releases](https://github.com/soumyachk101/Ensembyte/releases)**

1. Download **`Ensembyte.dmg`** (or the architecture-specific image for your Mac).
2. Mount the disk image and drag **Ensembyte.app** into `/Applications`.
3. Launch Ensembyte from your Applications folder or Spotlight.

---

## Architecture

The macOS client strictly enforces a **four-layer, one-way dependency model**:

```
Ensembyte/
├── Core/          Models, state primitives, pure support (no dependencies on upper layers)
├── Services/      Git, persistence stores, provider adapters (depends only on Core)
├── UI/            Chrome, themes, Markdown renderer, audio, common views (depends only on Core)
└── App/           Application lifecycle, windowing, feature views, coordinators (depends on all)
```

**Rule:** A file in `Core` never reaches into `Services`, `UI`, or `App`. New capabilities are added to the lowest layer whose dependencies satisfy the requirements.

---

## Building from Source

### Requirements

- Apple silicon Mac with macOS 26 or later.
- Xcode 26.6 or later with the macOS SDK 26 or later.
- Python 3.9 or later for test isolation and credential checks.

Open the checked-in `Ensembyte.xcodeproj` and select the **Ensembyte** scheme.
From `Ensembyte-swift/`, use this command to build without a Developer ID certificate.

```sh
xcodebuild -project Ensembyte.xcodeproj -scheme Ensembyte -configuration Debug \
  CODE_SIGNING_ALLOWED=NO build
```

### Native tests and CI

From `Ensembyte-swift/`, run the native verification gate on Apple silicon.

```sh
PYTHONDONTWRITEBYTECODE=1 python3 -m unittest discover -s scripts -p 'test_*.py'
scripts/test_swift.sh
```

The helper suite uses OpenSSL 3 to exercise signing with disposable fixture
keys. The native runner prints its output directory and writes
`Verification.txt` and `Test.xcresult`. Give each run a new, empty directory
if you choose the output path yourself. `Verification.txt` records the
source revision, working-tree state, and native toolchain.

The shared XCTest scheme builds an unsigned Debug host. The runner gives it a
fresh home and supplies the absolute Git executable from the selected Xcode
toolchain. Before launching XCTest, the runner scans the source tree and
checks the real Git index from the command-line verification process. This
keeps linked-worktree metadata access out of the app host. XCTest checks
source and bundle contents and uses local Git fixture repositories.
The isolated test host skips interactive startup and uses synthetic
fixtures. Building and running this gate requires no Apple Developer account
or provider credentials.

For Release qualification, use a separate, empty derived-data path and scan the
built app before staging it.

```sh
release_root="$(mktemp -d "${TMPDIR:-/tmp}/ensembyte-swift-release.XXXXXX")"
xcodebuild -project Ensembyte.xcodeproj -scheme Ensembyte -configuration Release \
  -destination 'platform=macOS,arch=arm64' -derivedDataPath "$release_root" \
  -onlyUsePackageVersionsFromResolvedFile ARCHS=arm64 CODE_SIGNING_ALLOWED=NO build
python3 scripts/check_swift_credentials.py --bundle "$release_root/Build/Products/Release/Ensembyte.app"
```

Swift CI and Swift CodeQL select Xcode 26.6 on the arm64 macOS 26 runner.
Both authorize the reviewed SwiftTerm plugin against the checked-in pin and
keep the project's deployment target. Swift CodeQL uses a traced build with
Rosetta 2. The workflow provisions the optional Metal toolchain when the compiler
is unavailable in either architecture and checks it again before building.
SwiftTerm uses it to compile shaders. Local Xcode 27 development builds have
separate results because the traced scanner requires the older toolchain.
[GitHub's CodeQL toolchain guidance](https://blog.github.com/changelog/2026-10-19-codeql-changes-for-macos-27-xcode-27-and-swift-6-4/)

Use the run SHA to match GitHub evidence to the revision under review. The
native workflow uploads its result bundle and verification record.
A pending or queued run has no result. A cancelled run can be superseded by
another run in its concurrency group. Require a completed result for the
intended SHA before calling that hosted check verified.
[macOS workflow](https://github.com/soumyachk101/Ensembyte/actions/workflows/swift-macos.yml)
[CodeQL workflow](https://github.com/soumyachk101/Ensembyte/actions/workflows/codeql.yml)

## Packaging the macOS DMG

From the Swift worktree, build and package the arm64 macOS app.

```sh
xcodebuild -project Ensembyte.xcodeproj -scheme Ensembyte -configuration Release \
  -destination 'platform=macOS,arch=arm64' -derivedDataPath build.noindex/release \
  CODE_SIGNING_ALLOWED=NO build
scripts/package_dmg.sh --app build.noindex/release/Build/Products/Release/Ensembyte.app \
  --output build.noindex/Ensembyte.dmg
```

Use the [release workflow](../AGENTS.md#releases) for publication.

## Contributing

1. Check open issues or start a discussion for substantial changes.
2. Follow the four-layer architecture strictly.
3. Run `scripts/test_swift.sh` from the Swift worktree.
4. Open a pull request against `main`.

See the umbrella [Contributing Guidelines](../CONTRIBUTING.md) and [Code of Conduct](../CODE_OF_CONDUCT.md).

---

## License

Licensed under the **MIT License**. See [LICENSE](LICENSE) for terms.

Built with pride by [Soumya Chakraborty](https://github.com/soumyachk101).
