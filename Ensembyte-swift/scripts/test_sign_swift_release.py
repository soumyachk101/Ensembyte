# [INPUT]: Uses synthetic release images, fresh OpenSSL fixture keys, and the offline signing CLI.
# [OUTPUT]: Checks exact signed bytes, CLI validation and preservation of local inputs and outputs.
# [POS]: Verifies the offline signer without access to the owner's update key or any release service.
# [PROTOCOL]: Update this header on change, then check AGENTS.md
import base64
import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import time
import unittest


SCRIPT = Path(__file__).resolve().with_name("sign_swift_release.py")
VERSION = "2.3.4"
ARTIFACT_NAME = f"Ensembyte-{VERSION}-arm64.dmg"
MAX_ARTIFACT_BYTES = 2_000_000_000
SPKI_PREFIX = bytes.fromhex("302a300506032b6570032100")


class SignSwiftReleaseTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.openssl = os.environ.get("ENSEMBYTE_OPENSSL")
        if cls.openssl is None:
            candidates = [
                shutil.which("openssl"),
                "/opt/homebrew/opt/openssl@3/bin/openssl",
                "/usr/local/opt/openssl@3/bin/openssl",
            ]
            for candidate in candidates:
                if candidate and Path(candidate).is_file():
                    version = subprocess.run(
                        [candidate, "version"], capture_output=True, check=False, timeout=5
                    )
                    if version.stdout.startswith(b"OpenSSL 3."):
                        cls.openssl = candidate
                        break
        if cls.openssl is None:
            raise unittest.SkipTest("OpenSSL 3 is required for Ed25519 fixture validation")

    def setUp(self):
        sandbox = tempfile.TemporaryDirectory()
        self.addCleanup(sandbox.cleanup)
        self.root = Path(sandbox.name).resolve()
        self.key = self.root / "fixture-key.pem"
        self.public_der = self.root / "fixture-public.der"
        self.public_pin = self.root / "fixture-pin.txt"
        self.artifact = self.root / ARTIFACT_NAME
        self.output = self.root / "release"
        self.output.mkdir(mode=0o700)
        self.artifact.write_bytes(b"synthetic test image")
        self.run_openssl("genpkey", "-algorithm", "ED25519", "-out", self.key)
        self.key.chmod(0o600)
        self.run_openssl("pkey", "-in", self.key, "-pubout", "-outform", "DER", "-out", self.public_der)
        self.public_pin.write_bytes(base64.b64encode(self.public_der.read_bytes()[len(SPKI_PREFIX):]) + b"\n")

    def run_openssl(self, *arguments):
        return subprocess.run(
            [self.openssl, *map(str, arguments)], capture_output=True, check=True, timeout=10
        )

    def sign(
        self, *options, artifact=None, private_key=None, version=VERSION, output=None, match_pin=True
    ):
        args = [
            sys.executable, str(SCRIPT), "--artifact", str(artifact or self.artifact),
            "--version", version, "--private-key", str(private_key or self.key),
            "--output-directory", str(output or self.output), "--openssl", self.openssl,
        ]
        if match_pin:
            args.extend(["--public-key-pin", str(self.public_pin)])
        args.extend(map(str, options))
        return subprocess.run(args, cwd=self.root, capture_output=True, check=False, timeout=12)

    def assert_no_outputs(self):
        self.assertEqual(list(self.output.iterdir()), [])

    def test_signs_sorted_exact_manifest_without_changing_key_or_image(self):
        original_key = self.key.read_bytes()
        image = self.artifact.read_bytes()
        before = int(time.time())
        result = self.sign("--valid-days", 7)
        after = int(time.time())
        self.assertEqual(result.returncode, 0, result.stderr)
        manifest = self.output / (ARTIFACT_NAME + ".manifest.json")
        signature = self.output / (ARTIFACT_NAME + ".manifest.sig")
        raw = manifest.read_bytes()
        parsed = json.loads(raw)
        self.assertEqual(len(signature.read_bytes()), 64)
        self.assertEqual(raw, json.dumps(parsed, sort_keys=True, separators=(",", ":")).encode("ascii") + b"\n")
        self.assertEqual(
            parsed,
            {
                "schemaVersion": 1,
                "version": VERSION,
                "platform": "macos",
                "architecture": "arm64",
                "artifactName": ARTIFACT_NAME,
                "byteLength": len(image),
                "sha256": hashlib.sha256(image).hexdigest(),
                "issuedAt": parsed["issuedAt"],
                "expiresAt": parsed["issuedAt"] + 7 * 24 * 60 * 60,
            },
        )
        self.assertLessEqual(before, parsed["issuedAt"])
        self.assertLessEqual(parsed["issuedAt"], after)
        self.run_openssl(
            "pkeyutl", "-verify", "-pubin", "-keyform", "DER", "-inkey", self.public_der,
            "-rawin", "-in", manifest, "-sigfile", signature,
        )
        self.assertEqual(self.key.read_bytes(), original_key)
        self.assertEqual(self.artifact.read_bytes(), image)
        self.assertEqual(manifest.stat().st_mode & 0o777, 0o600)
        self.assertEqual(signature.stat().st_mode & 0o777, 0o600)

    def test_checks_supplied_public_key_pin(self):
        self.public_pin.write_bytes(base64.b64encode(bytes(32)) + b"\n")
        result = self.sign()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn(b"public key", result.stderr)
        self.assert_no_outputs()
        self.assertEqual(self.sign(match_pin=False).returncode, 0)

    def test_rejects_relative_or_exposed_private_key(self):
        self.assertNotEqual(self.sign(private_key=self.key.name).returncode, 0)
        self.key.chmod(0o644)
        self.assertNotEqual(self.sign().returncode, 0)
        self.assert_no_outputs()

    def test_rejects_unknown_asset_name_and_noncanonical_version(self):
        for name, version in [
            ("Ensembyte.dmg", VERSION),
            ("Ensembyte-2.3.5-arm64.dmg", VERSION),
            ("Ensembyte-2.3.4-x86_64.dmg", VERSION),
            (ARTIFACT_NAME, "v2.3.4"),
            (ARTIFACT_NAME, "2.3.4-beta"),
            ("Ensembyte-02.3.4-arm64.dmg", "02.3.4"),
        ]:
            with self.subTest(name=name, version=version):
                artifact = self.root / "input" / name
                artifact.parent.mkdir(exist_ok=True)
                artifact.write_bytes(b"fixture")
                self.assertNotEqual(self.sign(artifact=artifact, version=version).returncode, 0)
                self.assert_no_outputs()

    def test_accepts_canonical_versioned_image_without_architecture_suffix(self):
        artifact = self.root / f"Ensembyte-{VERSION}.dmg"
        artifact.write_bytes(b"canonical Swift release")
        result = self.sign(artifact=artifact)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(
            json.loads((self.output / (artifact.name + ".manifest.json")).read_bytes())["artifactName"],
            artifact.name,
        )

    def test_rejects_empty_oversized_and_nonregular_image(self):
        self.artifact.write_bytes(b"")
        self.assertNotEqual(self.sign().returncode, 0)
        with self.artifact.open("r+b") as image:
            image.truncate(MAX_ARTIFACT_BYTES + 1)
        self.assertNotEqual(self.sign().returncode, 0)
        self.artifact.unlink()
        (self.root / "fixture-file").write_bytes(b"fixture")
        self.artifact.symlink_to(self.root / "fixture-file")
        self.assertNotEqual(self.sign().returncode, 0)
        self.assert_no_outputs()

    def test_rejects_invalid_validity_periods(self):
        for days in (0, -1, 91):
            with self.subTest(days=days):
                self.assertNotEqual(self.sign("--valid-days", days).returncode, 0)
                self.assert_no_outputs()

    def test_preserves_existing_sidecar_and_does_not_leave_half_a_pair(self):
        existing = self.output / (ARTIFACT_NAME + ".manifest.sig")
        existing.write_bytes(b"prior signing operation")
        self.assertNotEqual(self.sign().returncode, 0)
        self.assertEqual(existing.read_bytes(), b"prior signing operation")
        self.assertEqual(sorted(self.output.iterdir()), [existing])
