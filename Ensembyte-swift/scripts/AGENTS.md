# scripts/
> L2 | Parent: ../../AGENTS.md

- benchmark_swift_mock_runs.py measures fixed local workers, including elapsed time, CPU time and peak RSS.
- benchmark_swift_workload.py generates deterministic Swift benchmark transcripts, sample projects, and provider slot manifests.
- bridge_server.mjs bridges the Swift app to browser automation.
- build_changelog.py generates the website changelog from release notes.
- build_project_symbol_catalogue.py generates the app’s project-symbol catalogue.
- check_swift_credentials.py scans Swift source, its Git index, and app bundles with redacted diagnostics.
- check_swift_release_bundle.py checks identity, version, thin arm64 Mach-O, file containment, public signing pin, license and SwiftTerm notice. It rejects bundled AGENTS.md files before packaging.
- compare_swift_native_benchmarks.py compares native XCTest runtime or mock-provider exports against an explicit p95 tolerance. It validates the optional warm timeline metrics together. Dedicated restart profiles compare Hydra interruption boundaries or both integrated application workloads.
- deploy_site.sh deploys the project site.
- hydra_heads.py runs the Hydra head workflow.
- og-home.html defines the homepage social preview.
- package_dmg.sh checks credentials, release bundle inventory, and bundle signature integrity, then creates the macOS disk image.
- posters_and_qa.py generates video posters and checks capture outputs.
- prepare_swift_xctestrun.py isolates XCTest environments and enables opt-in offscreen, displayed, and Hydra restart benchmarks.
- publish_release.sh publishes prepared release artifacts.
- quick_run.sh builds and launches the development app.
- release.sh builds and packages the production app.
- release_credits.py generates release credits.
- sanitize_all_assets.py sanitizes app assets.
- sanitize_all_swarm_images.py sanitizes illustration assets.
- sanitize_website_images.py sanitizes website images.
- sign_swift_release.py signs the final arm64 DMG manifest on the offline signing machine.
- summarize_swift_displayed_benchmarks.py reports frame coverage, latency, scroll geometry, stream timers, operation costs, and paired release RSS by workload.
- sync_dev_data.sh copies data into the development app storage.
- test_benchmark_swift_mock_runs.py checks worker metrics, manifest boundaries, and timeout cleanup.
- test_benchmark_swift_workload.py checks supported workload sizes, repeatability, and output protection.
- test_check_swift_credentials.py exercises the scanner, linked-worktree index, and packaging gate.
- test_check_swift_release_bundle.py checks project-derived identity/version/build, Xcode exclusions for module notes, thin arm64 Mach-O, file containment, package pins, license bytes and packager signature enforcement.
- test_compare_swift_native_benchmarks.py checks benchmark comparability, metric completeness, and regression outcomes.
- test_prepare_swift_xctestrun.py tests plist plan isolation and fixture Git selection.
- test_sign_swift_release.py verifies exact manifest bytes and CLI failure paths with ephemeral Ed25519 keys.
- test_summarize_swift_displayed_benchmarks.py checks displayed samples, missing frames, and paired transcript releases in benchmark receipts.
- test_swift.sh records revision evidence and runs the unsigned arm64 build, credential scans, and opt-in native benchmarks or the isolated XCTest suite.
- test_trust_swiftterm_plugin.py tests approval of the reviewed SwiftTerm source and revision.
- trust_swiftterm_plugin.py supplies the SwiftTerm plugin approval for disposable CI profiles.
- tour_captures.py produces app tour media.
- website_captures.py produces website media.

[PROTOCOL]: Update this header on change, then check AGENTS.md
