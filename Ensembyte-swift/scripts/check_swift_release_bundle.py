#!/usr/bin/env python3
# [INPUT]: Reads a candidate app bundle, the Xcode project, Package.resolved, and the repo license files.
# [OUTPUT]: Exits 0 when the bundle identity, arm64 slice, public pin, and license notices match. Exits 1 on a mismatch and 2 when a path cannot be read.
# [POS]: Release inventory gate used before a disk image is built. It does not sign, notarize, or publish.
# [PROTOCOL]: Update this header on change, then check AGENTS.md
import argparse
import json
import plistlib
import sys
from pathlib import Path

BUNDLE_ID = "org.ensembyte.desktop"
PINS = {
    "swiftterm": ("1.20.0", "5d14406844143538cd8f8851d2d8a67c1fe443e5"),
    "swift-argument-parser": ("1.8.2", "6a52f3251125d74daf04fcbd5e6f08a75d074382"),
}
CPU_ARM64 = 0x0100000C
CPU_X86_64 = 0x01000007
MH_MAGIC_64 = 0xFEEDFACF
FAT_MAGIC = 0xCAFEBABE


class InventoryError(Exception):
    def __init__(self, message, status=1):
        super().__init__(message)
        self.status = status


def build_settings(project_text):
    parsed = []
    for chunk in project_text.split("buildSettings = {")[1:]:
        body = chunk.split("};", 1)[0]
        settings = {}
        for line in body.splitlines():
            if "=" not in line:
                continue
            key, value = line.split("=", 1)
            settings[key.strip()] = value.strip().rstrip(";").strip('"')
        parsed.append(settings)
    return parsed


def release_settings(project_text):
    parsed = build_settings(project_text)
    shared = [item for item in parsed if "PRODUCT_BUNDLE_IDENTIFIER" not in item]
    targets = [item for item in parsed if item.get("PRODUCT_BUNDLE_IDENTIFIER") == BUNDLE_ID]
    if not shared or not targets:
        raise InventoryError(f"project has no {BUNDLE_ID} build settings", 2)

    def shared_value(key):
        values = {item[key] for item in shared if key in item}
        if len(values) != 1:
            raise InventoryError("release build settings disagree")
        return values.pop()

    resolved = {
        "version": shared_value("MARKETING_VERSION"),
        "build": shared_value("CURRENT_PROJECT_VERSION"),
        "minimum": shared_value("MACOSX_DEPLOYMENT_TARGET"),
    }
    overrides = {
        "MARKETING_VERSION": resolved["version"],
        "CURRENT_PROJECT_VERSION": resolved["build"],
        "MACOSX_DEPLOYMENT_TARGET": resolved["minimum"],
    }
    for target in targets:
        for key, expected in overrides.items():
            if key in target and target[key] != expected:
                raise InventoryError("release build settings disagree")
    return resolved


def package_pins(resolved_text):
    try:
        pins = json.loads(resolved_text)["pins"]
    except (KeyError, TypeError, json.JSONDecodeError) as error:
        raise InventoryError("Package.resolved could not be read", 2) from error
    found = {}
    for pin in pins:
        state = pin.get("state") or {}
        found[pin.get("identity")] = (state.get("version"), state.get("revision"))
    return found


def mach_architectures(blob):
    if len(blob) < 8:
        raise InventoryError("executable is too small to be arm64")
    magic = int.from_bytes(blob[:4], "little")
    names = {CPU_ARM64: "arm64", CPU_X86_64: "x86_64"}
    if magic == MH_MAGIC_64:
        return {names.get(int.from_bytes(blob[4:8], "little"), "other")}
    if int.from_bytes(blob[:4], "big") == FAT_MAGIC:
        count = int.from_bytes(blob[4:8], "big")
        if len(blob) < 8 + 20 * count:
            raise InventoryError("universal executable header is truncated")
        found = set()
        for index in range(count):
            offset = 8 + 20 * index
            cpu = int.from_bytes(blob[offset:offset + 4], "big")
            found.add(names.get(cpu, "other"))
        return found
    raise InventoryError("executable is not a Mach-O")


def swiftterm_notice(notices):
    start = notices.find("## SwiftTerm ")
    if start < 0:
        raise InventoryError("source notices have no SwiftTerm section", 2)
    end = notices.find("\n## ", start + 1)
    section = notices[start:] if end < 0 else notices[start:end]
    if "Permission is hereby granted" not in section or "```" not in section:
        raise InventoryError("source SwiftTerm notice is incomplete", 2)
    return section.strip() + "\n"


def read_regular(path, limit=None):
    if path.is_symlink() or not path.is_file():
        raise InventoryError(f"{path.name} must be a regular file inside the bundle", 2)
    try:
        with path.open("rb") as handle:
            return handle.read() if limit is None else handle.read(limit)
    except OSError as error:
        raise InventoryError(f"could not read {path.name}", 2) from error


def check(app, root):
    app = Path(app)
    root = Path(root)
    if not app.is_dir() or not root.is_dir():
        raise InventoryError("app or repository root is missing", 2)
    settings = release_settings(read_regular(root / "Ensembyte.xcodeproj" / "project.pbxproj").decode())
    pins = package_pins(read_regular(
        root / "Ensembyte.xcodeproj" / "project.xcworkspace" / "xcshareddata" / "swiftpm" / "Package.resolved"
    ).decode())
    for identity, expected in PINS.items():
        if pins.get(identity) != expected:
            raise InventoryError(f"Package.resolved pin for {identity} does not match the release baseline")
    info_path = app / "Contents" / "Info.plist"
    try:
        info = plistlib.loads(read_regular(info_path))
    except (plistlib.InvalidFileException, InventoryError) as error:
        if isinstance(error, InventoryError):
            raise
        raise InventoryError("Info.plist could not be read") from error
    expected_info = {
        "CFBundleIdentifier": BUNDLE_ID,
        "CFBundleShortVersionString": settings["version"],
        "CFBundleVersion": settings["build"],
        "LSMinimumSystemVersion": settings["minimum"],
    }
    for key, expected in expected_info.items():
        if info.get(key) != expected:
            raise InventoryError(f"{key} does not match the release project")
    executable_name = info.get("CFBundleExecutable")
    if not isinstance(executable_name, str) or not executable_name or "/" in executable_name:
        raise InventoryError("CFBundleExecutable is missing")
    executable = app / "Contents" / "MacOS" / executable_name
    if mach_architectures(read_regular(executable, limit=4096)) != {"arm64"}:
        raise InventoryError("executable is not a thin arm64 Mach-O")
    resources = app / "Contents" / "Resources"
    pairs = (
        (root / "Ensembyte" / "Resources" / "ReleaseSigningPublicKey.txt", resources / "ReleaseSigningPublicKey.txt"),
        (root / "LICENSE", resources / "LICENSE"),
    )
    for source, bundled in pairs:
        if read_regular(source) != read_regular(bundled):
            raise InventoryError(f"{bundled.name} does not match the repository copy")
    notice = swiftterm_notice(read_regular(root / "THIRD_PARTY_NOTICES.md").decode())
    bundled_notices = read_regular(resources / "THIRD_PARTY_NOTICES.md").decode(errors="replace")
    if notice not in bundled_notices:
        raise InventoryError("bundled notices omit the pinned SwiftTerm MIT text")


def main(argv):
    parser = argparse.ArgumentParser(description="Check an Ensembyte.app release inventory.")
    parser.add_argument("--app", required=True)
    parser.add_argument("--root", required=True)
    args = parser.parse_args(argv)
    try:
        check(args.app, args.root)
    except InventoryError as error:
        print(f"release inventory: {error}", file=sys.stderr)
        return error.status
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
