#!/bin/bash
# [INPUT]: Requires Xcode, the EnsembyteCoreTests scheme, and the credential scanner.
# [OUTPUT]: Builds the Swift test host and records isolated XCTest or native benchmark results.
# [POS]: Native verification entry point for local worktrees and CI.
# [PROTOCOL]: Update this header on change, then check AGENTS.md

set -euo pipefail

if [[ "$(uname -s)" != "Darwin" || "$(uname -m)" != "arm64" ]]; then
    echo "Swift tests require Apple silicon and macOS 26 or later." >&2
    exit 1
fi
macos_version="$(sw_vers -productVersion)"
sdk_version="$(xcrun --sdk macosx --show-sdk-version)"
if (( ${macos_version%%.*} < 26 || ${sdk_version%%.*} < 26 )); then
    echo "Swift tests require macOS and macOS SDK 26 or later." >&2
    exit 1
fi

cd "$(dirname "$0")/.."
benchmark_flag=""
case "${1:-}" in
    --storage-benchmark|--native-benchmark|--displayed-benchmark|--native-provider-benchmark|--native-hydra-restart-benchmark|--displayed-load-benchmark|--native-application-restart-benchmark)
        benchmark_flag="$1"
        shift
        ;;
esac
result_root="${1:-$(mktemp -d "${TMPDIR:-/tmp}/ensembyte-swift.XXXXXX")}"
mkdir -p "$result_root"
result_root="$(cd "$result_root" && pwd)"
shopt -s nullglob dotglob
result_entries=("$result_root"/*)
shopt -u dotglob
if (( ${#result_entries[@]} > 0 )); then
    echo "Swift tests require a new or empty result directory." >&2
    exit 1
fi
derived="$result_root/DerivedData"
destination="platform=macOS,arch=arm64"

fixture_git="$(xcrun --find git)"
test -x "$fixture_git"
source_revision="$("$fixture_git" rev-parse HEAD)"
source_changes="$("$fixture_git" status --porcelain --untracked-files=normal)"
{
    printf '%s\n' "$source_revision"
    if [[ -n "$source_changes" ]]; then
        echo "Working tree has changes"
    else
        echo "Working tree is clean"
    fi
    xcodebuild -version
    swift --version
    "$fixture_git" --version
    echo "macOS $macos_version, SDK $sdk_version, architecture $(uname -m)"
    case "$benchmark_flag" in
        --native-provider-benchmark|--native-hydra-restart-benchmark|--displayed-benchmark|--displayed-load-benchmark|--native-application-restart-benchmark)
            /usr/sbin/sysctl hw.model machdep.cpu.brand_string hw.memsize
            ;;
    esac
} | tee "$result_root/Verification.txt"
echo "Results: $result_root"
python3 scripts/check_swift_credentials.py --source Ensembyte --git-index "$fixture_git"
xcodebuild -project Ensembyte.xcodeproj -scheme EnsembyteCoreTests -configuration Debug \
    -destination "$destination" -derivedDataPath "$derived" \
    -onlyUsePackageVersionsFromResolvedFile CODE_SIGNING_ALLOWED=NO build-for-testing
python3 scripts/check_swift_credentials.py --bundle "$derived/Build/Products/Debug/Ensembyte Dev.app"

products="$derived/Build/Products"
test_plans=("$products"/EnsembyteCoreTests_macosx*-arm64.xctestrun)
if [[ "${#test_plans[@]}" -ne 1 ]]; then
    echo "Expected exactly one arm64 EnsembyteCoreTests plan in $products." >&2
    exit 1
fi
plan="$products/EnsembyteCoreTests-Isolated.xctestrun"
set -- "${test_plans[0]}" "$plan" "$result_root/TestHome" --git-executable "$fixture_git"
if [[ -n "$benchmark_flag" ]]; then
    plan_benchmark_flag="$benchmark_flag"
    if [[ "$benchmark_flag" == "--native-provider-benchmark" || "$benchmark_flag" == "--native-hydra-restart-benchmark" || "$benchmark_flag" == "--native-application-restart-benchmark" ]]; then
        plan_benchmark_flag="--native-benchmark"
    fi
    set -- "$@" "$plan_benchmark_flag"
fi
python3 scripts/prepare_swift_xctestrun.py "$@"

set -- -xctestrun "$plan" -destination "$destination" -parallel-testing-enabled NO \
    -resultBundlePath "$result_root/Test.xcresult"
if [[ "$benchmark_flag" == "--native-benchmark" || "$benchmark_flag" == "--storage-benchmark" ]]; then
    set -- "$@" -only-testing:EnsembyteCoreTests/NativeStorageBenchmarkTests
fi
if [[ "$benchmark_flag" == "--native-benchmark" ]]; then
    set -- "$@" -only-testing:EnsembyteCoreTests/NativeRuntimeBenchmarkTests
fi
if [[ "$benchmark_flag" == "--displayed-benchmark" || "$benchmark_flag" == "--displayed-load-benchmark" ]]; then
    set -- "$@" -only-testing:EnsembyteCoreTests/NativeDisplayedBenchmarkTests
fi
if [[ "$benchmark_flag" == "--native-provider-benchmark" ]]; then
    set -- "$@" -only-testing:EnsembyteCoreTests/NativeProviderWorkloadBenchmarkTests
fi
if [[ "$benchmark_flag" == "--native-hydra-restart-benchmark" ]]; then
    set -- "$@" -only-testing:EnsembyteCoreTests/HydraProcessRestartTests/testMeasureRestartToReconciledCheckpoint
fi
if [[ "$benchmark_flag" == "--native-application-restart-benchmark" ]]; then
    set -- "$@" -only-testing:EnsembyteCoreTests/HydraProcessRestartTests/testApplicationRecoveryRestoresTranscriptApprovalAndDirtyEditorTogether \
        -only-testing:EnsembyteCoreTests/HydraProcessRestartTests/testMeasureFullLocalApplicationRestart
fi
xcodebuild "$@" test-without-building
