#!/usr/bin/env python3
# [INPUT]: Reads a candidate app bundle, the Xcode project, Package.resolved, and repo license files.
# [OUTPUT]: Checks identity, arm64, containment, public pin, notices and absence of developer notes. Exits 1 on mismatch and 2 on unreadable or symlinked paths.
# [POS]: Release inventory gate used before a disk image is built. It does not sign, notarize, or publish.
# [PROTOCOL]: Update this header on change, then check AGENTS.md
import argparse
import json
import os
import plistlib
import struct
import sys
from pathlib import Path

BUNDLE_ID = "org.ensembyte.desktop"
PINS = {
    "swiftterm": ("1.20.0", "5d14406844143538cd8f8851d2d8a67c1fe443e5"),
    "swift-argument-parser": ("1.8.2", "6a52f3251125d74daf04fcbd5e6f08a75d074382"),
}
CPU_ARM64 = 0x0100000C
MH_MAGIC_64 = 0xFEEDFACF
MH_EXECUTE = 2
FAT_MAGICS = {0xCAFEBABE, 0xCAFEBABF, 0xBEBAFECA, 0xBFBAFECA}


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
        "executable": targets[0].get("PRODUCT_NAME"),
    }
    overrides = {
        "MARKETING_VERSION": resolved["version"],
        "CURRENT_PROJECT_VERSION": resolved["build"],
        "MACOSX_DEPLOYMENT_TARGET": resolved["minimum"],
    }
    for target in targets:
        if target.get("PRODUCT_NAME") != resolved["executable"]:
            raise InventoryError("release build settings disagree")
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


def validate_thin_arm64_macho(blob):
    if len(blob) < 32:
        raise InventoryError("executable header is too small to be thin arm64 Mach-O")
    big_magic = int.from_bytes(blob[:4], "big")
    if big_magic in FAT_MAGICS:
        raise InventoryError("executable is a universal fat Mach-O; expected thin arm64 Mach-O")
    magic, cputype, _, filetype = struct.unpack("<IIII", blob[:16])
    if magic != MH_MAGIC_64 or cputype != CPU_ARM64 or filetype != MH_EXECUTE:
        raise InventoryError("executable is not a thin arm64 Mach-O")


def swiftterm_notice(notices):
    start = notices.find("## SwiftTerm ")
    if start < 0:
        raise InventoryError("source notices have no SwiftTerm section", 2)
    end = notices.find("\n## ", start + 1)
    section = notices[start:] if end < 0 else notices[start:end]
    if "Permission is hereby granted" not in section or "```" not in section:
        raise InventoryError("source SwiftTerm notice is incomplete", 2)
    return section.strip() + "\n"


def read_regular(path, root, limit=None):
    if root.is_symlink() or not root.is_dir():
        raise InventoryError(f"{root.name} must be a non-symlink directory", 2)
    try:
        rel = path.relative_to(root)
    except ValueError as error:
        raise InventoryError(f"{path.name} escapes {root.name}", 2) from error

    current = root
    for part in rel.parts:
        current = current / part
        if current.is_symlink():
            raise InventoryError(f"{path.name} uses an unauthorized symlink inside {root.name}", 2)

    try:
        resolved_root = root.resolve(strict=True)
        resolved_path = path.resolve(strict=True)
    except OSError as error:
        raise InventoryError(f"could not resolve {path.name}", 2) from error

    if not resolved_path.is_relative_to(resolved_root) or not resolved_path.is_file():
        raise InventoryError(f"{path.name} must be a regular file inside {root.name}", 2)

    flags = os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0)
    try:
        fd = os.open(path, flags)
    except OSError as error:
        raise InventoryError(f"could not read {path.name}", 2) from error
    try:
        with os.fdopen(fd, "rb") as handle:
            return handle.read() if limit is None else handle.read(limit)
    except OSError as error:
        raise InventoryError(f"could not read {path.name}", 2) from error


def decode_utf8(blob, label):
    try:
        return blob.decode("utf-8")
    except UnicodeDecodeError as error:
        raise InventoryError(f"{label} is not valid UTF-8", 2) from error


def check(app, root):
    app = Path(app)
    root = Path(root)
    if app.is_symlink() or not app.is_dir() or root.is_symlink() or not root.is_dir():
        raise InventoryError("app or repository root is missing or a symlink", 2)
    settings = release_settings(
        decode_utf8(read_regular(root / "Ensembyte.xcodeproj" / "project.pbxproj", root), "project.pbxproj")
    )
    pins = package_pins(
        decode_utf8(
            read_regular(
                root / "Ensembyte.xcodeproj" / "project.xcworkspace" / "xcshareddata" / "swiftpm" / "Package.resolved",
                root,
            ),
            "Package.resolved",
        )
    )
    for identity, expected in PINS.items():
        if pins.get(identity) != expected:
            raise InventoryError(f"Package.resolved pin for {identity} does not match the release baseline")
    info_path = app / "Contents" / "Info.plist"
    try:
        info = plistlib.loads(read_regular(info_path, app))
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
    if (
        not isinstance(executable_name, str)
        or not executable_name
        or "/" in executable_name
        or "\0" in executable_name
        or executable_name in {".", ".."}
    ):
        raise InventoryError("CFBundleExecutable is invalid")
    if settings["executable"] and executable_name != settings["executable"]:
        raise InventoryError("CFBundleExecutable does not match the release project")
    executable = app / "Contents" / "MacOS" / executable_name
    validate_thin_arm64_macho(read_regular(executable, app, limit=4096))
    resources = app / "Contents" / "Resources"
    source_pin = read_regular(root / "Ensembyte" / "Resources" / "ReleaseSigningPublicKey.txt", root)
    bundled_pin = read_regular(resources / "ReleaseSigningPublicKey.txt", app)
    if not source_pin.strip() or source_pin != bundled_pin:
        raise InventoryError("ReleaseSigningPublicKey.txt does not match the repository copy")
    if read_regular(root / "LICENSE", root) != read_regular(resources / "LICENSE", app):
        raise InventoryError("LICENSE does not match the repository copy")
    source_trademark = read_regular(root / "TRADEMARK.md", root)
    if source_trademark != read_regular(resources / "TRADEMARK.md", app):
        raise InventoryError("TRADEMARK.md does not match the repository copy")
    mirror_trademark = root / "Ensembyte-Release" / "TRADEMARK.md"
    if mirror_trademark.exists() and source_trademark != read_regular(mirror_trademark, root):
        raise InventoryError("Ensembyte-Release/TRADEMARK.md does not match TRADEMARK.md")
    notice = swiftterm_notice(
        decode_utf8(read_regular(root / "THIRD_PARTY_NOTICES.md", root), "THIRD_PARTY_NOTICES.md")
    )
    bundled_notices = read_regular(resources / "THIRD_PARTY_NOTICES.md", app).decode(errors="replace")
    if notice not in bundled_notices:
        raise InventoryError("bundled notices omit the pinned SwiftTerm MIT text")
    if any(path.name.casefold() == "agents.md" for path in app.rglob("*")):
        raise InventoryError("AGENTS.md belongs in the source tree only")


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
