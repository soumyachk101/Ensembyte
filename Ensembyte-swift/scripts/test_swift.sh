#!/bin/bash
# [INPUT]: Requires Xcode, the EnsembyteCoreTests scheme, and the credential scanner.
# [OUTPUT]: Builds the Swift test host and writes an isolated XCTest result bundle.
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
result_root="${1:-$(mktemp -d "${TMPDIR:-/tmp}/ensembyte-swift.XXXXXX")}"
mkdir -p "$result_root"
result_root="$(cd "$result_root" && pwd)"
derived="$result_root/DerivedData"
destination="platform=macOS,arch=arm64"

xcodebuild -version
echo "macOS $macos_version, SDK $sdk_version. Results: $result_root"
python3 scripts/check_swift_credentials.py --source Ensembyte
xcodebuild -project Ensembyte.xcodeproj -scheme EnsembyteCoreTests -configuration Debug \
    -destination "$destination" -derivedDataPath "$derived" \
    -onlyUsePackageVersionsFromResolvedFile CODE_SIGNING_ALLOWED=NO build-for-testing
python3 scripts/check_swift_credentials.py --bundle "$derived/Build/Products/Debug/Ensembyte Dev.app"

products="$derived/Build/Products"
shopt -s nullglob
test_plans=("$products"/EnsembyteCoreTests_macosx*-arm64.xctestrun)
if [[ "${#test_plans[@]}" -ne 1 ]]; then
    echo "Expected exactly one arm64 EnsembyteCoreTests plan in $products." >&2
    exit 1
fi
plan="$products/EnsembyteCoreTests-Isolated.xctestrun"
python3 scripts/prepare_swift_xctestrun.py "${test_plans[0]}" "$plan" "$result_root/TestHome"
xcodebuild -xctestrun "$plan" -destination "$destination" -parallel-testing-enabled NO \
    -resultBundlePath "$result_root/Test.xcresult" test-without-building
