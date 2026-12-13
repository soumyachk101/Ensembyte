# Ensembyte for macOS

[![License: MIT](https://img.shields.io/badge/License-MIT-blue.svg)](LICENSE)
[![Swift](https://img.shields.io/badge/Swift-6.0-orange.svg?logo=swift)](Ensembyte.xcodeproj/project.pbxproj)
[![macOS](https://img.shields.io/badge/macOS-Apple%20Silicon%20(macOS%2026%2B)-black.svg?logo=apple)]()
[![Releases](https://img.shields.io/badge/DMG-Ensembyte-blue)](https://github.com/soumyachk101/Ensembyte/releases)

**Ensembyte for macOS** is the official native macOS desktop client for AI coding agents, handcrafted in **Swift 6 and SwiftUI** using Apple's **Liquid Glass** design language.

It connects directly to local coding agent CLIs (Claude Code, Codex, Cursor, Grok, Pi, Devin, Hermes, DeepSeek, Antigravity, and more) — running purely on your own hardware and existing subscriptions with zero middleware and zero telemetry.

> **Platform Scope:** Ensembyte-swift is **exclusively engineered for macOS** (Apple silicon / macOS 26+).
> For Windows and Linux, please use the companion Rust/GPUI client: **[Ensembyte-rust](../Ensembyte-rust)**.

---

## Highlights

- **Pure SwiftUI & Liquid Glass:** Crafted with genuine Apple AppKit and SwiftUI components, delivering responsive glass surfaces, smooth translucent vibrancy, interactive Licenses contact buttons, and 26 bespoke color themes.
- **Hydra Multi-Agent Orchestration & Ownership Verification:** One lead agent plans and delegates work to up to 8 parallel heads, each operating in an isolated git worktree, recording pre-landing baselines and post-landing checkpoints (`HydraMergeOwnership`) for verified checkout testing and auto-publication across local checkouts, post-turn landings, and multi-repository edits (with remote-bound direct PR merging in chat).
- **Play / Pause & Exact Auto-Resume:** Pause running turns cleanly and resume from the exact stopping point with preserved context, attachments, and held follow-ups, backed by opt-in automatic account failover on usage limits.
- **Distinct Semantic Event Sound Cues:** Synthesized audio cues play automatically for turn completion, errors, approvals, quota ceilings, account switches, Hydra updates, and thread settlement, controlled by clean **Event sound effects** and **Sound when settling** switches.
- **Direct GitHub Repository Cloning & Branch-Safe Pull Requests:** Single-click repository cloning from the Welcome screen, Sidebar, and `File › Clone from GitHub…`, plus branch-safe `Create pull request` support (`gh` CLI and direct HTTPS REST API fallback with automatic PR branching from `main` or detached `HEAD`).
- **Effort slider.** Drag the glowing waveform, click a level or use the arrow keys. The composer and Models settings share each model’s native levels. Models with fewer than two levels offer Guided effort. Quick and Thorough add a short preference to ordinary prompts. Balanced leaves the prompt unchanged. Reduce Motion and Performance Mode keep the track still.
- **Realtime Voice Agent Mode & Local Dictation:** Hands-free voice interactions with interactive Orb visualizer, Codex voice host, and private on-device dictation via SpeechAnalyzer.
- **AppZoom Interface Scaling:** Direct keyboard shortcuts (`⌘+`, `⌘-`, `⌘0`) in the Window menu to scale the entire application proportionally.
- **Interactive Pro Diff Review & Split Inspector:** Side-by-side split and unified diff review, intra-line word-level highlights, inline code commenting, and per-file accept/revert actions with instant cache invalidation.
- **Local Credential Security:** Seamless integration with the macOS Keychain for API keys, multi-account configurations, and GitHub tokens.
- **MCP Integration:** Model Context Protocol client with preconfigured developer, filesystem, and browser tools.

---

## Local content search

Open the command palette and select **Search Content** to search saved conversation text and workspace-relative Markdown and text artifacts recorded in those conversations. Filter by project, navigate results with the arrow keys, and press Return to open the conversation or artifact.

Search uses a private, rebuildable SQLite cache. It indexes completed assistant prose and eligible user messages after credential redaction. It checks live workspace membership and artifact revisions before opening results. Known credential patterns, hidden files, and sensitive artifact paths are excluded. Search applies limits to large transcripts, artifacts, and result pages. The **Search Index** menu can delete or rebuild the cache while preserving the source files and transcripts.

## Local language servers

In the IDE, choose **Configure Language Server**. Select a trusted local executable, review its exact arguments, and save approval for the current project and workspace. Choose **Start** each time you want to use it. Ensembyte leaves installation and updates to you and stops the session when you close the IDE or switch workspaces. Stop or revoke the executable from the same pane.

The client uses stdio LSP with UTF-16 positions. Known file extensions map to their LSP language identifiers, including Swift, TypeScript, JavaScript, Python, and JSON. The capabilities advertised by your selected server determine which editor actions appear. Built-in syntax highlighting and line navigation remain available without a server.

The editor accepts diagnostics with a matching document version. Definitions open only authorized workspace files. Completion shows a preview before inserting a single supported edit into the current buffer through normal undo. Additional or workspace edits remain preview-only. Snippets and server-initiated workspace changes are unsupported. The approved executable runs with your macOS user privileges and a restricted environment. Ensembyte limits protocol traffic, document size, and request duration.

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
Rosetta 2. The workflow provisions Apple's Metal component and copies its
signed tools into the hosted runner's selected Xcode toolchain so the traced
build can compile SwiftTerm's shaders. Local Xcode 27 development builds have
separate results because the traced scanner requires the older toolchain.
[GitHub's CodeQL toolchain guidance](https://blog.github.com/changelog/2026-10-19-codeql-changes-for-macos-27-xcode-27-and-swift-6-4/)

Use the run SHA to match GitHub evidence to the revision under review. The
native workflow uploads its result bundle and verification record.
A pending or queued run has no result. A cancelled run can be superseded by
another run in its concurrency group. Require a completed result for the
intended SHA before calling that hosted check verified.
[macOS workflow](https://github.com/soumyachk101/Ensembyte/actions/workflows/swift-macos.yml)
[CodeQL workflow](https://github.com/soumyachk101/Ensembyte/actions/workflows/codeql.yml)

### Mock provider benchmark

From `Ensembyte-swift/`, generate seeded inventory fixtures and time a
local batch of fake provider processes.

```sh
workload="$(mktemp -d "${TMPDIR:-/tmp}/ensembyte-workload.XXXXXX")"
python3 scripts/benchmark_swift_workload.py --output "$workload" --messages 10000 --agents 8 --seed 42
python3 scripts/benchmark_swift_mock_runs.py --workload "$workload" --repetitions 20 --worker-timeout 10 > mock-provider-baseline.json
```

The report includes wall-time and worker latency distributions, worker CPU
time, and peak resident memory per worker. Set `--baseline` and an explicit
`--wall-p95-tolerance-percent` to compare matching workloads and runtime
configurations. Capture both runs on the same machine under comparable load.
The comparison checks machine model, CPU model, memory, OS and Python
version on macOS. Recapture older JSON baselines that lack the hardware fields.

The following run used an Apple M5 with 16 GiB RAM, macOS 27.2.1, Python
3.14.4, and Xcode 27.2. Each scenario ran 20 times with seed 42.

| Messages | Workers | Wall median (ms) | Wall p95 (ms) | CPU median per worker (ms) | Peak RSS p95 per worker (MiB) |
| ---: | ---: | ---: | ---: | ---: | ---: |
| 1,000 | 1 | 53.1 | 68.0 | 39.2 | 15.7 |
| 1,000 | 4 | 69.8 | 86.1 | 36.1 | 15.7 |
| 1,000 | 8 | 95.5 | 125.5 | 36.3 | 15.7 |
| 10,000 | 1 | 71.4 | 89.3 | 62.0 | 15.7 |
| 10,000 | 4 | 94.2 | 121.7 | 45.2 | 15.7 |
| 10,000 | 8 | 103.8 | 164.4 | 42.1 | 15.7 |

The table measures fake Python subprocesses. At higher worker counts the
same number of messages is divided across more processes.

### Native mock-provider workload

Run this profile from the Swift worktree on a quiet Apple silicon Mac.
Each of the six workloads splits 1,000 or 10,000 synthetic messages across
1, 4, or 8 local shell processes. The production Codex adapter reads the
messages through stdio. The profile measures dispatch to last completion,
external CPU time and post-batch RSS, and stop to confirmed exit after each
child acknowledges a separate active turn. RSS sums the child snapshots
and can count shared pages more than once.

```sh
scripts/test_swift.sh --native-provider-benchmark "$provider_results"
xcrun xcresulttool export attachments --path "$provider_results/Test.xcresult" --output-path "$provider_results/Attachments"
python3 scripts/compare_swift_native_benchmarks.py --provider-workload-only --baseline "$baseline_results" --candidate "$provider_results" --tolerance-percent 25
```

Repeat the run with a fresh result directory on the same Mac. Each metric
records 20 samples with median and nearest-rank p95. Both profiles must
include all 24 metrics.

### Native runtime benchmarks

From the Swift worktree, run the benchmarks on a quiet Apple silicon Mac.
The result directory must be new or empty.

```sh
cd Ensembyte-swift
benchmark_results="$(mktemp -d)"
scripts/test_swift.sh --native-benchmark "$benchmark_results"
xcrun xcresulttool export attachments --path "$benchmark_results/Test.xcresult" --output-path "$benchmark_results/Attachments"
```

The runner creates an isolated XCTest home and stores 20 samples per
metric with median and nearest-rank p95. Set the test result beside its
`Verification.txt` file to retain the revision and toolchain.

| Metric | Timed operation |
| --- | --- |
| Host startup and idle CPU/RSS | Each fresh Debug app-host process reports time to AppKit's launch callback. After 250 ms of settling it measures CPU over one second and samples current resident memory. The host skips the interactive window, provider services and library bootstrap. The filesystem cache can stay warm across child processes. |
| Thread selection | Measures selecting a thread and awaiting its production runtime for 1,000 and 10,000 saved rows. Reports a runtime reload and a resident-runtime switch separately. The reload uses a self-contained history and a warm filesystem. The measurement stops before the chat view paints. |
| Transcript grouping and rasterization | Builds production timeline blocks for 1,000 and 10,000 in-memory messages, then rasterizes the last six production assistant rows to an opaque 800 × 600 bitmap using their SwiftUI Markdown path. The timed interval includes grouping and bitmap generation. Blank-frame assertions and PNG encoding run outside it. |
| Warm timeline grouping | Compares an identity scan with reusing the list's exact runtime version. Each of 20 paired samples averages 200 lookups against the same 1,000- or 10,000-row history. The version path's p95 must stay under 25% of the scan path's p95. The measurement ends before layout. |
| Stream and layout | Times native buffer append/drain, incremental Markdown parsing and SwiftUI offscreen fitting size in the app host. Measures how long a main queue block waits during that combined workload. Interactive frame rate requires a displayed-window profile. |
| Provider cancellation | Measures the production subprocess stop and wait after a synthetic child acknowledges readiness. The fixture uses no provider account. |
| Transcript load and salvage | Times warmed reads and partial recovery of disposable 1,000- and 10,000-message histories through the production turn reader. |
| Persistence restart | One isolated child saves the synthetic library and a 1,000- or 10,000-message transcript. A second child reopens the same profile and validates its identity and transcript. The sample measures spawn to validated readiness. Filesystem caches can remain warm. |
| Versioned library reopen and recovery | Times reopening a synthetic 1,000-thread library after an injected write interruption before rename. A second metric covers detection of a truncated primary, explicit backup restoration, and a fresh store reopen. Setup and simulated failure writes run outside the timed interval. |

Use `--storage-benchmark` for the transcript load and salvage subset.

### Interrupted Hydra restart benchmark

```sh
scripts/test_swift.sh --native-hydra-restart-benchmark "$restart_results"
xcrun xcresulttool export attachments --path "$restart_results/Test.xcresult" --output-path "$restart_results/Attachments"
python3 scripts/compare_swift_native_benchmarks.py --hydra-restart-only \
    --baseline "$restart_baseline" --candidate "$restart_results" --tolerance-percent 25
```

The fixture takes 20 samples each at the dispatch boundary, with a dirty
worktree, and after a publication launch marker. One owned child writes
the checkpoint and exits abruptly on its private pipe signal. A second
child runs startup reconciliation and emits a checkpoint receipt. Each
sample covers recovery-child spawn to the receipt timestamp. The parent
verifies the reply identity and committed revision before keeping the
sample. The test uses disposable directories and local Git. It covers
Hydra startup recovery. Provider reconnection and editor restoration
have separate correctness fixtures.

Use `--native-application-restart-benchmark` for an integrated local
startup profile at 1,000 and 10,000 messages. It validates the recovered
library, transcript, retired provider process identity, inspectable
approval, Hydra journal fence, and unsaved editor draft in the same
isolated restart. It uses account-free fixtures and local Git. Export
attachments as above and compare both sizes with
`compare_swift_native_benchmarks.py --application-restart-only`.

### Displayed-window benchmark

```sh
scripts/test_swift.sh --displayed-benchmark "$displayed_results"
xcrun xcresulttool export attachments --path "$displayed_results/Test.xcresult" --output-path "$displayed_results/Attachments"
python3 scripts/summarize_swift_displayed_benchmarks.py "$displayed_results"
```

This opt-in profile creates visible windows in isolated Debug child
processes. Use a logged-in graphical session and a display with a working
ScreenCaptureKit stream. The fixture reads its own window and synthetic data.

The runner starts five children per transcript size. Readiness covers the
library, selected transcript, local startup recovery, and local mock-provider handshake. The
first observed frame includes capture subscription latency. The window
receives keyboard thread switches and scroll events. A timeline marker
correlates each observed frame with the input that produced it. The
receipts preserve missing-frame reasons and observed update intervals.
After capture stops, a one-second sample records app-process CPU and RSS.
The receipt also samples whole-process RSS immediately before releasing a
hydrated inactive transcript and two seconds after a successful release.
It records whether another owner still retains that runtime. Compare the paired
samples and release counts together. Allocator retention and other app objects
also affect process RSS.
The fixture substitutes one local provider handshake for account-backed
startup services. Its startup and idle timings describe that boundary.

On an Apple M5 MacBook Air with 16 GiB, macOS 27.2.1, and Xcode 27.2,
the fixture observed these latencies across five launches per size.

| Messages | Startup median / p95 | Switch median / p95 | Observed scroll interval median / p95 | Idle app RSS median |
| ---: | ---: | ---: | ---: | ---: |
| 1,000 | 430 / 588 ms | 36 / 62 ms | 17 / 34 ms | 182 MB |
| 10,000 | 874 / 902 ms | 128 / 138 ms | 34 / 74 ms | 410 MB |

All 60 switch inputs per size produced matched frames. Of 300 scroll
inputs per size, 78 and 56 respectively produced matched frames. Scroll
intervals describe those observations and include gaps between matches.

Run `scripts/test_swift.sh --displayed-load-benchmark "$load_results"`
for five displayed profiles per transcript size at each of 1, 4, and 8
concurrent mock subprocesses. The production Codex adapter delivers
synthetic fragments to the selected timeline's stream buffer while it
scrolls. The receipt records the number of fragments received from each
worker during scrolling and reports unmatched presentation events.
This measures the selected timeline under stream load. The benchmark records
stable offset displacement and scroll inputs whose pending geometry callbacks
coincide with layout changes. It counts stream timer wakes that arrive before
the interval currently allowed during scrolling.

The same report also records intervals between visible, complete window capture
frames during the scroll workload. These samples use compositor timestamps and
a capture interval of 1/60 second. Match coverage is reported separately for
the wheel-input markers. Main-actor operation samples time grouping, viewport
mounting, and loading earlier rows. Each report includes sample counts and
the number of observations dropped at the recording limit.

On the Apple M5 benchmark host, indexing the displayed anchors reduced
viewport-mounting p95 from 4.074 ms to 0.035 ms with 10,000 messages and
eight mock streams in paired one-launch profiles. The five-launch qualification
then measured 0.041 ms for that operation. In the same workload the visible
complete capture-frame interval p95 was 33.45 ms, with 57 of 300 wheel
inputs matched to presented frames. The [performance comparison](https://github.com/soumyachk101/Ensembyte/pull/102)
records the other workloads and the 24-metric mock-provider regression check.

### Native runtime comparisons

To gate regressions, run and export two full native profiles in separate
result directories on the same quiet Mac. Choose the allowed p95 increase
based on repeat runs under comparable load.

```sh
python3 scripts/compare_swift_native_benchmarks.py --baseline "$baseline_results" --candidate "$benchmark_results" --tolerance-percent 25
```

The gate compares the toolchain and platform recorded in both verification
files and requires the original 20 metrics with matching units and 20 samples each. Add `--require-persistence-restart` to require both restart metrics in both profiles.
It emits JSON with both revisions, working-tree state and per-metric p95
results. A threshold breach returns a failing exit status. Use fresh, clean
checkouts for evidence tied to a commit. This gate runs on demand.

On the machine above, using the isolated Debug host:

| Messages | Read median (ms) | Read p95 (ms) | Partial recovery median (ms) | Partial recovery p95 (ms) |
| ---: | ---: | ---: | ---: | ---: |
| 1,000 | 41.5 | 43.4 | 39.4 | 40.9 |
| 10,000 | 433.5 | 441.6 | 443.1 | 460.0 |

Partial recovery omits one unreadable turn and retains the other turns.
These storage timings use a warm filesystem cache. The result bundle
contains the individual samples and counts.

## Packaging the macOS DMG

Build the arm64 Release app using [native verification](#native-tests-and-ci).
Set `release_root` to that build's derived-data directory and `release_version`
to the candidate's marketing version. Package a copy because the packager
attempts ad-hoc signing on its input.

```sh
mkdir "$release_root/stage"
ditto "$release_root/Build/Products/Release/Ensembyte.app" "$release_root/stage/Ensembyte.app"
scripts/package_dmg.sh --app "$release_root/stage/Ensembyte.app" \
  --output "$release_root/Ensembyte-$release_version-arm64.dmg"
```

Follow the [exact-SHA release checklist](RELEASE_CHECKLIST.md) to verify the
local DMG and its Ed25519 sidecars. See the [release signing policy](SECURITY.md#swift-release-signing)
for publication prerequisites.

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
