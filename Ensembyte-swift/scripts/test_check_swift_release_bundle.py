# [INPUT]: Builds a synthetic Ensembyte.app against repository or temporary project release files.
# [OUTPUT]: Checks identity, versions, arm64, symlinks, excluded developer notes, package pins and signature failure.
# [POS]: Regression tests for the release bundle inventory gate and DMG signing enforcement.
# [PROTOCOL]: Update this header on change, then check AGENTS.md
import os
import plistlib
import shutil
import struct
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

SCRIPTS = Path(__file__).resolve().parent
ROOT = SCRIPTS.parent
if str(SCRIPTS) not in sys.path:
    sys.path.insert(0, str(SCRIPTS))

import check_swift_release_bundle as checker  # noqa: E402

CHECKER = SCRIPTS / "check_swift_release_bundle.py"
PACKAGER = SCRIPTS / "package_dmg.sh"

ARM64_EXEC = struct.pack("<IIIIIIII", 0xFEEDFACF, 0x0100000C, 0, 2, 0, 0, 0, 0)
ARM64_DYLIB = struct.pack("<IIIIIIII", 0xFEEDFACF, 0x0100000C, 0, 6, 0, 0, 0, 0)
X86_64_EXEC = struct.pack("<IIIIIIII", 0xFEEDFACF, 0x01000007, 0, 2, 0, 0, 0, 0)
FAT_ARM64_SINGLE = (
    struct.pack(">II", 0xCAFEBABE, 1)
    + struct.pack(">IIIII", 0x0100000C, 0, 4096, len(ARM64_EXEC), 14)
)
FAT64_ARM64_SINGLE = (
    struct.pack(">II", 0xCAFEBABF, 1)
    + struct.pack(">IIQQII", 0x0100000C, 0, 4096, len(ARM64_EXEC), 14, 0)
)


class ReleaseBundleInventoryTests(unittest.TestCase):
    def setUp(self):
        scratch = tempfile.TemporaryDirectory()
        self.addCleanup(scratch.cleanup)
        self.scratch = Path(scratch.name)
        project_text = (ROOT / "Ensembyte.xcodeproj" / "project.pbxproj").read_text()
        self.settings = checker.release_settings(project_text)
        self.app = self.scratch / "Ensembyte.app"
        macos = self.app / "Contents" / "MacOS"
        resources = self.app / "Contents" / "Resources"
        macos.mkdir(parents=True)
        resources.mkdir()
        (macos / "Ensembyte").write_bytes(ARM64_EXEC)
        (self.app / "Contents" / "Info.plist").write_bytes(plistlib.dumps({
            "CFBundleIdentifier": checker.BUNDLE_ID,
            "CFBundleShortVersionString": self.settings["version"],
            "CFBundleVersion": self.settings["build"],
            "LSMinimumSystemVersion": self.settings["minimum"],
            "CFBundleExecutable": "Ensembyte",
        }))
        shutil.copy(ROOT / "Ensembyte" / "Resources" / "ReleaseSigningPublicKey.txt", resources)
        shutil.copy(ROOT / "LICENSE", resources)
        shutil.copy(ROOT / "THIRD_PARTY_NOTICES.md", resources)
        shutil.copy(ROOT / "TRADEMARK.md", resources)

    def copy_project_root(self):
        root = Path(tempfile.mkdtemp())
        self.addCleanup(lambda: shutil.rmtree(root))
        for relative in (
            "Ensembyte.xcodeproj/project.pbxproj",
            "Ensembyte.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved",
            "Ensembyte/Resources/ReleaseSigningPublicKey.txt",
            "LICENSE",
            "THIRD_PARTY_NOTICES.md",
            "TRADEMARK.md",
        ):
            destination = root / relative
            destination.parent.mkdir(parents=True, exist_ok=True)
            shutil.copy(ROOT / relative, destination)
        return root

    def check(self, root=ROOT):
        return subprocess.run(
            [sys.executable, str(CHECKER), "--app", str(self.app), "--root", str(root)],
            capture_output=True, check=False, timeout=15,
        )

    def test_matching_bundle_passes(self):
        result = self.check()
        self.assertEqual(result.returncode, 0, result.stderr.decode())
        self.assertEqual(result.stderr, b"")

    def test_project_excludes_all_app_module_notes(self):
        project = (ROOT / "Ensembyte.xcodeproj" / "project.pbxproj").read_text()
        exceptions = project.split("membershipExceptions = (", 1)[1].split(");", 1)[0]
        excluded = {line.strip().rstrip(",").strip('"') for line in exceptions.splitlines()}
        source = ROOT / "Ensembyte"
        notes = {path.relative_to(source).as_posix() for path in source.rglob("AGENTS.md")}
        self.assertFalse(notes - excluded, f"Unexcluded app module notes: {sorted(notes - excluded)}")

    def test_inventory_rejects_bundled_module_notes_without_printing_contents(self):
        resources = self.app / "Contents" / "Resources"
        for relative in ("AGENTS.md", "Nested/agents.md"):
            with self.subTest(relative=relative):
                note = resources / relative
                note.parent.mkdir(exist_ok=True)
                note.write_text("internal-notes-fixture")
                result = self.check()
                note.unlink()
                self.assertEqual(result.returncode, 1)
                self.assertIn(b"AGENTS.md", result.stderr)
                self.assertNotIn(b"internal-notes-fixture", result.stderr)

    def test_future_version_and_build_follow_project_configuration(self):
        root = self.copy_project_root()
        pbx = root / "Ensembyte.xcodeproj" / "project.pbxproj"
        text = pbx.read_text()
        text = text.replace(
            f"MARKETING_VERSION = {self.settings['version']};",
            "MARKETING_VERSION = 9.9.9;",
        ).replace(
            f"CURRENT_PROJECT_VERSION = {self.settings['build']};",
            "CURRENT_PROJECT_VERSION = 42;",
        )
        pbx.write_text(text)

        stale = self.check(root)
        self.assertEqual(stale.returncode, 1)
        self.assertIn(b"CFBundleShortVersionString", stale.stderr)

        info = self.app / "Contents" / "Info.plist"
        payload = plistlib.loads(info.read_bytes())
        payload["CFBundleShortVersionString"] = "9.9.9"
        payload["CFBundleVersion"] = "42"
        info.write_bytes(plistlib.dumps(payload))
        updated = self.check(root)
        self.assertEqual(updated.returncode, 0, updated.stderr.decode())

    def test_wrong_bundle_identifier_fails(self):
        info = self.app / "Contents" / "Info.plist"
        payload = plistlib.loads(info.read_bytes())
        payload["CFBundleIdentifier"] = "org.ensembyte.desktop.dev"
        info.write_bytes(plistlib.dumps(payload))
        result = self.check()
        self.assertEqual(result.returncode, 1)
        self.assertIn(b"CFBundleIdentifier", result.stderr)

    def test_intel_and_non_thin_arm64_executables_fail(self):
        exe = self.app / "Contents" / "MacOS" / "Ensembyte"
        for label, blob in (
            ("x86_64", X86_64_EXEC),
            ("single-slice FAT_MAGIC", FAT_ARM64_SINGLE),
            ("single-slice FAT_MAGIC_64", FAT64_ARM64_SINGLE),
            ("truncated header", ARM64_EXEC[:16]),
            ("non-executable dylib", ARM64_DYLIB),
        ):
            with self.subTest(label=label):
                exe.write_bytes(blob)
                result = self.check()
                self.assertEqual(result.returncode, 1, result.stderr.decode())
                self.assertIn(b"arm64", result.stderr)

    def test_public_key_mismatch_does_not_print_either_copy(self):
        bundled = self.app / "Contents" / "Resources" / "ReleaseSigningPublicKey.txt"
        original = bundled.read_bytes()
        bundled.write_bytes(b"not-the-pin\n")
        result = self.check()
        self.assertEqual(result.returncode, 1)
        self.assertIn(b"ReleaseSigningPublicKey.txt", result.stderr)
        self.assertNotIn(original, result.stderr)
        self.assertNotIn(b"not-the-pin", result.stderr)

    def test_missing_swiftterm_notice_fails(self):
        notices = self.app / "Contents" / "Resources" / "THIRD_PARTY_NOTICES.md"
        notices.write_text(notices.read_text().replace("Permission is hereby granted", "Permission was removed", 1))
        result = self.check()
        self.assertEqual(result.returncode, 1)
        self.assertIn(b"SwiftTerm", result.stderr)

    def test_changed_package_pin_fails_without_printing_the_revision(self):
        root = self.copy_project_root()
        resolved = root / "Ensembyte.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved"
        old_rev = checker.PINS["swiftterm"][1]
        revised = resolved.read_text().replace(old_rev, "0" * 40)
        resolved.write_text(revised)
        result = self.check(root)
        self.assertEqual(result.returncode, 1)
        self.assertIn(b"swiftterm", result.stderr)
        self.assertNotIn(old_rev[:8].encode(), result.stderr)
        self.assertNotIn(b"00000000", result.stderr)

    def test_symlinked_license_fails_without_reading_the_target(self):
        outside = self.app.parent / "outside-license"
        marker = b"synthetic-license-marker"
        outside.write_bytes(marker)
        bundled = self.app / "Contents" / "Resources" / "LICENSE"
        bundled.unlink()
        os.symlink(outside, bundled)
        result = self.check()
        self.assertEqual(result.returncode, 2)
        self.assertNotIn(marker, result.stderr)

    def test_symlinked_ancestor_directory_fails_without_reading_outside_bundle(self):
        outside_resources = self.app.parent / "outside-resources"
        outside_resources.mkdir()
        for name in ("ReleaseSigningPublicKey.txt", "LICENSE", "THIRD_PARTY_NOTICES.md", "TRADEMARK.md"):
            shutil.copy(self.app / "Contents" / "Resources" / name, outside_resources / name)
        shutil.rmtree(self.app / "Contents" / "Resources")
        os.symlink(outside_resources, self.app / "Contents" / "Resources")
        result = self.check()
        self.assertEqual(result.returncode, 2)
        self.assertIn(b"symlink", result.stderr.lower())

    def test_executable_traversal_name_fails(self):
        info = self.app / "Contents" / "Info.plist"
        payload = plistlib.loads(info.read_bytes())
        payload["CFBundleExecutable"] = ".."
        info.write_bytes(plistlib.dumps(payload))
        result = self.check()
        self.assertEqual(result.returncode, 1)

    def test_executable_mismatch_with_project_product_name_fails(self):
        info = self.app / "Contents" / "Info.plist"
        payload = plistlib.loads(info.read_bytes())
        payload["CFBundleExecutable"] = "Ensembyte Dev"
        info.write_bytes(plistlib.dumps(payload))
        result = self.check()
        self.assertEqual(result.returncode, 1)
        self.assertIn(b"CFBundleExecutable", result.stderr)

    def test_packager_fails_when_codesign_fails(self):
        icon = self.app / "Contents" / "Resources" / "AppIcon.icns"
        icon.write_bytes(b"icns")
        fake_bin = self.scratch / "fake-bin"
        fake_bin.mkdir()
        codesign_shim = fake_bin / "codesign"
        codesign_shim.write_text("#!/bin/sh\nexit 1\n")
        codesign_shim.chmod(0o755)
        env = dict(os.environ)
        env["PATH"] = f"{fake_bin}:{env.get('PATH', '')}"
        output_dmg = self.scratch / "out.dmg"
        result = subprocess.run(
            ["/bin/bash", str(PACKAGER), "--app", str(self.app), "--output", str(output_dmg)],
            env=env, capture_output=True, check=False, timeout=15,
        )
        self.assertNotEqual(result.returncode, 0)
        self.assertFalse(output_dmg.exists())

    def test_mismatched_trademark_notice_fails(self):
        (self.app / "Contents" / "Resources" / "TRADEMARK.md").write_text("hi@ensembyte.app\n")
        result = self.check()
        self.assertEqual(result.returncode, 1)
        self.assertIn(b"TRADEMARK.md", result.stderr)


if __name__ == "__main__":
    unittest.main()
