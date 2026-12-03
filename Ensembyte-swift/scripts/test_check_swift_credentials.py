# [INPUT]: Runs the credential scanner and DMG packager against temporary fixtures.
# [OUTPUT]: Checks clean artifacts, redacted failures, bounds, and packaging rejection.
# [POS]: Verifies the release credential checks without opening a Keychain or building a DMG.
# [PROTOCOL]: Update this header on change, then check AGENTS.md
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest


SCRIPTS = Path(__file__).resolve().parent
TOKEN = b"ghp_" + b"A" * 36
PEM = b"-----BEGIN PRIVATE KEY-----\n" + b"Q" * 64 + b"\n-----END PRIVATE KEY-----\n"


class CredentialScanTests(unittest.TestCase):
    def setUp(self):
        scratch = tempfile.TemporaryDirectory()
        self.addCleanup(scratch.cleanup)
        self.root = Path(scratch.name)
        self.source = self.root / "Ensembyte"
        self.source.mkdir()
        self.app = self.root / "Ensembyte.app"
        self.resources = self.app / "Contents" / "Resources"
        self.resources.mkdir(parents=True)

    def scan(self, *options):
        return subprocess.run(
            [sys.executable, str(SCRIPTS / "check_swift_credentials.py"), *map(str, options)],
            capture_output=True,
            check=False,
            timeout=15,
        )

    def test_clean_source_and_bundle_can_include_pem_parser(self):
        (self.source / "parser.swift").write_bytes(b'let header = "-----BEGIN RSA PRIVATE KEY-----"')
        (self.resources / "client.txt").write_bytes(b"public identifier, no token")
        self.assertEqual(self.scan("--source", self.source, "--bundle", self.app).returncode, 0)

    def test_forbidden_filename_needs_no_credential_contents(self):
        (self.resources / "GitHubAppPrivateKey.pem").touch()
        result = self.scan("--bundle", self.app)
        self.assertEqual(result.returncode, 1)
        self.assertIn(b"1 file", result.stderr)
        self.assertNotIn(b"GitHubAppPrivateKey", result.stderr)

    def test_forbidden_filename_also_rejects_an_internal_symlink(self):
        (self.resources / "clean").touch()
        os.symlink("clean", self.resources / "GitHubAppPrivateKey.pem")
        self.assertEqual(self.scan("--bundle", self.app).returncode, 1)

    def test_private_key_and_github_token_are_redacted(self):
        (self.resources / "binary").write_bytes(b"\0" * 65530 + PEM)
        (self.source / TOKEN.decode()).write_bytes(TOKEN)
        for option, path in (("--source", self.source), ("--bundle", self.app)):
            with self.subTest(option=option):
                result = self.scan(option, path)
                self.assertEqual(result.returncode, 1)
                self.assertNotIn(TOKEN, result.stdout + result.stderr)
                self.assertNotIn(PEM, result.stdout + result.stderr)

    def test_missing_and_external_artifact_paths_fail_closed(self):
        missing = self.scan("--bundle", self.root / "missing.app")
        self.assertEqual(missing.returncode, 2)
        outside = self.root / "outside"
        outside.write_bytes(TOKEN)
        os.symlink(outside, self.resources / "link")
        result = self.scan("--bundle", self.app)
        self.assertEqual(result.returncode, 2)
        self.assertNotIn(b"outside", result.stdout + result.stderr)

    def test_rejects_an_indexed_resource_missing_from_a_linked_worktree(self):
        executable = shutil.which("git")
        self.assertIsNotNone(executable)
        repo = self.root / "repository"
        repo.mkdir()
        git_environment = {
            "PATH": "/usr/bin:/bin",
            "HOME": str(self.root),
            "GIT_CONFIG_GLOBAL": "/dev/null",
            "GIT_CONFIG_NOSYSTEM": "1",
        }

        def git(directory, *args):
            subprocess.run(
                [executable, "-C", str(directory), *map(str, args)],
                env=git_environment, capture_output=True, check=True, timeout=10,
            )

        git(repo, "init", "--quiet")
        git(repo, "-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid",
            "commit", "--quiet", "--allow-empty", "-m", "Synthetic fixture")
        linked = self.root / "linked"
        git(repo, "worktree", "add", "--quiet", "--detach", linked, "HEAD")
        source = linked / "Ensembyte"
        resource = source / "Resources" / "GitHubAppPrivateKey.pem"
        resource.parent.mkdir(parents=True)
        resource.write_bytes(b"synthetic placeholder")
        git(linked, "add", "--", resource)
        resource.unlink()

        result = self.scan("--source", source, "--git-index", executable)
        self.assertEqual(result.returncode, 1)
        self.assertIn(b"Git index", result.stderr)
        self.assertNotIn(b"GitHubAppPrivateKey", result.stderr)

        git(linked, "rm", "--cached", "--force", "--quiet", "--", resource)
        self.assertEqual(self.scan("--source", source, "--git-index", executable).returncode, 0)

    def test_git_index_scan_fails_closed_outside_a_repository(self):
        executable = shutil.which("git")
        self.assertIsNotNone(executable)
        result = self.scan("--source", self.source, "--git-index", executable)
        self.assertEqual(result.returncode, 2)
        self.assertIn(b"could not scan Git index", result.stderr)

    def test_packager_rejects_credential_before_preparing_disk_image(self):
        (self.resources / "opaque-resource").write_bytes(TOKEN)
        result = subprocess.run(
            ["/bin/bash", str(SCRIPTS / "package_dmg.sh"), "--app", str(self.app),
             "--output", str(self.root / "output.dmg")],
            capture_output=True,
            check=False,
            timeout=15,
        )
        self.assertNotEqual(result.returncode, 0)
        self.assertIn(b"credential scan", result.stderr)
        self.assertNotIn(TOKEN, result.stdout + result.stderr)
        self.assertFalse((self.root / "output.dmg").exists())


if __name__ == "__main__":
    unittest.main()
