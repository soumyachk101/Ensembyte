"""[INPUT]: Uses generated plist fixtures and the XCTest plan preparation CLI.
[OUTPUT]: Tests isolation, supported plan layouts, and invalid input handling.
[POS]: Verifies the native Swift test runner without launching the app.
[PROTOCOL]: Update this header on change, then check AGENTS.md
"""

import plistlib
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path


SCRIPT = Path(__file__).with_name("prepare_swift_xctestrun.py")


class TestXCTestEnvironment(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name).resolve()
        self.source = self.root / "CoreTests.xctestrun"
        self.output = self.root / "CoreTests-Isolated.xctestrun"
        self.home = self.root / "session home"

    def prepare(self, plan, *arguments):
        self.source.write_bytes(plistlib.dumps(plan))
        return subprocess.run(
            [sys.executable, str(SCRIPT), str(self.source), str(self.output), str(self.home), *arguments],
            capture_output=True,
            text=True,
            check=False,
        )

    def check_target(self, target):
        env = target["EnvironmentVariables"]
        self.assertEqual(env["HOME"], str(self.home))
        self.assertEqual(env["CFFIXED_USER_HOME"], str(self.home))
        self.assertEqual(env["ZDOTDIR"], str(self.home))
        self.assertEqual(env["XDG_CONFIG_HOME"], str(self.home / ".config"))
        self.assertEqual(env["PATH"], "/usr/bin:/bin:/usr/sbin:/sbin")
        self.assertEqual(env["ENSEMBYTE_UNIT_TEST_HOST"], "1")
        self.assertEqual(env["FIXTURE"], "preserved")
        self.assertEqual(target["TestHostPath"], "__TESTROOT__/Ensembyte Dev.app")

    def fixture_target(self):
        return {
            "TestHostPath": "__TESTROOT__/Ensembyte Dev.app",
            "EnvironmentVariables": {"FIXTURE": "preserved", "HOME": "/original"},
        }

    def test_isolates_legacy_plan(self):
        before = {"__xctestrun_metadata__": {"FormatVersion": 1}, "EnsembyteCoreTests": self.fixture_target()}
        self.assertEqual(self.prepare(before).returncode, 0)
        self.check_target(plistlib.loads(self.output.read_bytes())["EnsembyteCoreTests"])
        self.assertEqual(plistlib.loads(self.source.read_bytes()), before)
        self.assertEqual(self.home.stat().st_mode & 0o777, 0o700)

    def test_isolates_all_test_configurations(self):
        before = {
            "__xctestrun_metadata__": {"FormatVersion": 2},
            "TestConfigurations": [
                {"Name": name, "TestTargets": [self.fixture_target()]}
                for name in ("Debug", "Regression")
            ],
        }
        self.assertEqual(self.prepare(before).returncode, 0)
        for config in plistlib.loads(self.output.read_bytes())["TestConfigurations"]:
            self.check_target(config["TestTargets"][0])

    def test_passes_a_resolved_executable_to_the_test_process(self):
        git = self.root / "fixture git"
        git.write_bytes(b"#!/bin/sh\nexit 0\n")
        git.chmod(0o700)
        target = self.fixture_target()
        target["TestingEnvironmentVariables"] = {"ENSEMBYTE_TEST_GIT_EXECUTABLE": "/stale"}
        result = self.prepare({"EnsembyteCoreTests": target}, "--git-executable", str(git))
        self.assertEqual(result.returncode, 0, result.stderr)
        isolated = plistlib.loads(self.output.read_bytes())["EnsembyteCoreTests"]
        for key in ("EnvironmentVariables", "TestingEnvironmentVariables"):
            self.assertEqual(isolated[key]["ENSEMBYTE_TEST_GIT_EXECUTABLE"], str(git))

    def test_storage_benchmark_is_opt_in(self):
        self.assertEqual(
            self.prepare({"EnsembyteCoreTests": self.fixture_target()}, "--storage-benchmark").returncode,
            0,
        )
        target = plistlib.loads(self.output.read_bytes())["EnsembyteCoreTests"]
        self.check_target(target)
        self.assertEqual(target["EnvironmentVariables"]["ENSEMBYTE_NATIVE_STORAGE_BENCHMARK"], "1")

    def test_native_benchmark_selects_storage_and_runtime_metrics(self):
        target = self.fixture_target()
        target["TestingEnvironmentVariables"] = {}
        result = self.prepare({"EnsembyteCoreTests": target}, "--native-benchmark")
        self.assertEqual(result.returncode, 0, result.stderr)
        isolated = plistlib.loads(self.output.read_bytes())["EnsembyteCoreTests"]
        for key in ("EnvironmentVariables", "TestingEnvironmentVariables"):
            self.assertEqual(isolated[key]["ENSEMBYTE_NATIVE_STORAGE_BENCHMARK"], "1")
            self.assertEqual(isolated[key]["ENSEMBYTE_NATIVE_BENCHMARK"], "1")

    def test_displayed_benchmark_is_explicit_and_keeps_host_isolation(self):
        target = self.fixture_target()
        target["TestingEnvironmentVariables"] = {}
        result = self.prepare({"EnsembyteCoreTests": target}, "--displayed-benchmark")
        self.assertEqual(result.returncode, 0, result.stderr)
        isolated = plistlib.loads(self.output.read_bytes())["EnsembyteCoreTests"]
        self.check_target(isolated)
        for key in ("EnvironmentVariables", "TestingEnvironmentVariables"):
            self.assertEqual(isolated[key]["ENSEMBYTE_DISPLAYED_BENCHMARK"], "1")
            self.assertNotIn("ENSEMBYTE_NATIVE_BENCHMARK", isolated[key])

    def test_displayed_load_enables_the_isolated_mock_workers(self):
        result = self.prepare({"EnsembyteCoreTests": self.fixture_target()}, "--displayed-load-benchmark")
        self.assertEqual(result.returncode, 0, result.stderr)
        isolated = plistlib.loads(self.output.read_bytes())["EnsembyteCoreTests"]
        self.check_target(isolated)
        self.assertEqual(isolated["EnvironmentVariables"]["ENSEMBYTE_DISPLAYED_BENCHMARK_LOAD"], "1")
        self.assertEqual(isolated["EnvironmentVariables"]["ENSEMBYTE_DISPLAYED_BENCHMARK"], "1")

    def test_rejects_an_unusable_git_executable_before_creating_the_plan(self):
        git = self.root / "non-executable"
        git.write_bytes(b"fixture")
        git.chmod(0o600)
        result = self.prepare({"EnsembyteCoreTests": self.fixture_target()}, "--git-executable", str(git))
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("Git executable", result.stderr)
        self.assertFalse(self.output.exists())
        self.assertFalse(self.home.exists())

    def test_rejects_plans_without_test_targets(self):
        result = self.prepare({"__xctestrun_metadata__": {"FormatVersion": 2}, "TestConfigurations": []})
        self.assertNotEqual(result.returncode, 0)
        self.assertFalse(self.output.exists())
        self.assertIn("no test targets", result.stderr)

    def test_preserves_existing_output(self):
        self.output.write_bytes(b"previous test plan")
        result = self.prepare({"EnsembyteCoreTests": self.fixture_target()})
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(self.output.read_bytes(), b"previous test plan")


if __name__ == "__main__":
    unittest.main()
