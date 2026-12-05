# [INPUT]: Builds a synthetic Ensembyte.app against the repository release files.
# [OUTPUT]: Checks identity, architecture, license, and pin failures without signing or packaging.
# [POS]: Regression tests for the release bundle inventory gate.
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
CHECKER = SCRIPTS / "check_swift_release_bundle.py"
ARM64 = struct.pack("<IIIIIIII", 0xFEEDFACF, 0x0100000C, 0, 2, 0, 0, 0, 0)
X86_64 = struct.pack("<IIIIIIII", 0xFEEDFACF, 0x01000007, 0, 2, 0, 0, 0, 0)


class ReleaseBundleInventoryTests(unittest.TestCase):
    def setUp(self):
        scratch = tempfile.TemporaryDirectory()
        self.addCleanup(scratch.cleanup)
        self.app = Path(scratch.name) / "Ensembyte.app"
        macos = self.app / "Contents" / "MacOS"
        resources = self.app / "Contents" / "Resources"
        macos.mkdir(parents=True)
        resources.mkdir()
        (macos / "Ensembyte").write_bytes(ARM64)
        (self.app / "Contents" / "Info.plist").write_bytes(plistlib.dumps({
            "CFBundleIdentifier": "org.ensembyte.desktop",
            "CFBundleShortVersionString": "1.1.20",
            "CFBundleVersion": "4",
            "LSMinimumSystemVersion": "26.0",
            "CFBundleExecutable": "Ensembyte",
        }))
        shutil.copy(ROOT / "Ensembyte" / "Resources" / "ReleaseSigningPublicKey.txt", resources)
        shutil.copy(ROOT / "LICENSE", resources)
        shutil.copy(ROOT / "THIRD_PARTY_NOTICES.md", resources)

    def check(self, root=ROOT):
        return subprocess.run(
            [sys.executable, str(CHECKER), "--app", str(self.app), "--root", str(root)],
            capture_output=True, check=False, timeout=15,
        )

    def test_matching_bundle_passes(self):
        result = self.check()
        self.assertEqual(result.returncode, 0, result.stderr.decode())
        self.assertEqual(result.stderr, b"")

    def test_wrong_bundle_identifier_fails(self):
        info = self.app / "Contents" / "Info.plist"
        payload = plistlib.loads(info.read_bytes())
        payload["CFBundleIdentifier"] = "org.ensembyte.desktop.dev"
        info.write_bytes(plistlib.dumps(payload))
        result = self.check()
        self.assertEqual(result.returncode, 1)
        self.assertIn(b"CFBundleIdentifier", result.stderr)

    def test_intel_executable_fails(self):
        (self.app / "Contents" / "MacOS" / "Ensembyte").write_bytes(X86_64)
        result = self.check()
        self.assertEqual(result.returncode, 1)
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
        root = Path(tempfile.mkdtemp())
        self.addCleanup(lambda: shutil.rmtree(root))
        for relative in (
            "Ensembyte.xcodeproj/project.pbxproj",
            "Ensembyte.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved",
            "Ensembyte/Resources/ReleaseSigningPublicKey.txt",
            "LICENSE",
            "THIRD_PARTY_NOTICES.md",
        ):
            destination = root / relative
            destination.parent.mkdir(parents=True, exist_ok=True)
            shutil.copy(ROOT / relative, destination)
        resolved = root / "Ensembyte.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved"
        revised = resolved.read_text().replace("5d14406844143538cd8f8851d2d8a67c1fe443e5", "0" * 40)
        resolved.write_text(revised)
        result = self.check(root)
        self.assertEqual(result.returncode, 1)
        self.assertIn(b"swiftterm", result.stderr)
        self.assertNotIn(b"5d144068", result.stderr)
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


if __name__ == "__main__":
    unittest.main()
