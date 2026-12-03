"""[INPUT]: Uses a synthetic SwiftTerm package pin and the CI plugin approval tool.
[OUTPUT]: Verifies exact fingerprint approval and preserves approvals on rejected pins.
[POS]: Tests the workflow's SwiftTerm plugin trust gate locally.
[PROTOCOL]: Update this header on change, then check AGENTS.md
"""

import json
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest


SCRIPT = Path(__file__).with_name("trust_swiftterm_plugin.py")
REVIEWED = "5d14406844143538cd8f8851d2d8a67c1fe443e5"


class SwiftTermApprovalTests(unittest.TestCase):
    def setUp(self):
        fixture = tempfile.TemporaryDirectory()
        self.addCleanup(fixture.cleanup)
        root = Path(fixture.name)
        self.lockfile = root / "Package.resolved"
        self.approval = root / "profile" / "plugins.json"

    def approve(self, revision=REVIEWED, location="https://github.com/migueldeicaza/SwiftTerm"):
        pin = {"identity": "swiftterm", "location": location, "state": {"revision": revision}}
        self.lockfile.write_text(json.dumps({"pins": [pin]}))
        return subprocess.run(
            [sys.executable, str(SCRIPT), str(self.lockfile), str(self.approval)],
            capture_output=True, text=True, check=False,
        )

    def test_approves_only_the_reviewed_target_and_revision(self):
        result = self.approve()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(json.loads(self.approval.read_text()), [
            {"fingerprint": REVIEWED, "packageIdentity": "swiftterm", "targetName": "SwiftTermBuildInfoPlugin"},
        ])

    def test_rejects_an_unreviewed_revision_without_altering_an_existing_approval(self):
        self.approval.parent.mkdir()
        self.approval.write_bytes(b"prior approval")
        result = self.approve(revision="f" * 40)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("reviewed SwiftTerm pin", result.stderr)
        self.assertEqual(self.approval.read_bytes(), b"prior approval")

    def test_rejects_a_different_source_even_when_the_revision_matches(self):
        result = self.approve(location="https://fixture.example/SwiftTerm")
        self.assertNotEqual(result.returncode, 0)
        self.assertFalse(self.approval.exists())
