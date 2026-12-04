# [INPUT]: The Swift workload generator and mock subprocess runner
# [OUTPUT]: unittest cases for distributions, work accounting, and fixture and worker errors
# [POS]: Exercises the benchmark CLI against local synthetic workloads.
# [PROTOCOL]: Update this header on change, then check AGENTS.md

import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

import benchmark_swift_mock_runs as runner
from benchmark_swift_workload import generate_workload


class BenchmarkSwiftMockRunsTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name)

    def fixture(self, messages=1_000, agents=8):
        workload = self.root / f"{messages}-{agents}"
        generate_workload(workload, messages=messages, agents=agents, seed=42)
        return workload

    def test_distribution_uses_median_and_nearest_rank_p95(self):
        self.assertEqual(runner.summarize([2]), {"median": 2, "p95": 2})
        values = list(range(20, 0, -1))
        self.assertEqual(runner.summarize(values), {"median": 10.5, "p95": 19})
        self.assertEqual(values[0], 20)

    def test_loads_each_supported_workload_and_keeps_turns_together(self):
        for messages in (1_000, 10_000):
            for agents in (1, 4, 8):
                with self.subTest(messages=messages, agents=agents):
                    path = self.fixture(messages, agents)
                    workload = runner.load_workload(path)
                    self.assertEqual(len(workload), agents)
                    self.assertEqual(sum(map(len, workload.values())), messages)
                    turns, extra = divmod(messages // 2, agents)
                    self.assertEqual(
                        [len(records) for records in workload.values()],
                        [2 * (turns + (index < extra)) for index in range(agents)],
                    )
                    for slot, records in workload.items():
                        for prompt, reply in zip(records[::2], records[1::2]):
                            user = json.loads(prompt)
                            assistant = json.loads(reply)
                            self.assertEqual(user["role"], "user")
                            self.assertEqual(assistant["provider_slot"], slot)
                            self.assertEqual(int(user["id"][-5:]) + 1, int(assistant["id"][-5:]))

    def test_cli_reports_observed_worker_counts_and_timings(self):
        result = self.run_cli(self.fixture(), "--repetitions", "2", "--worker-timeout", "5")
        self.assertEqual(result.returncode, 0, result.stderr)
        report = json.loads(result.stdout)
        self.assertEqual(report["schema_version"], 1)
        self.assertEqual(report["measurement"], "fake-provider subprocess")
        self.assertEqual((report["messages"], report["agents"], report["repetitions"]), (1000, 8, 2))
        self.assertEqual(len(report["runs"]), 2)
        worker_times = []
        for run in report["runs"]:
            workers = run["workers"]
            self.assertEqual([worker["slot"] for worker in workers], [f"mock-{i:02d}" for i in range(1, 9)])
            self.assertEqual([worker["messages"] for worker in workers], [126] * 4 + [124] * 4)
            for worker in workers:
                latency = worker["latency_seconds"]
                self.assertGreater(latency, 0)
                self.assertLessEqual(latency, run["wall_seconds"])
                self.assertGreater(worker["peak_rss_bytes"], 0)
                self.assertGreaterEqual(worker["cpu_seconds"], 0)
                worker_times.append(latency)
        self.assertEqual(
            report["summary"],
            {
                "wall_seconds": runner.summarize([run["wall_seconds"] for run in report["runs"]]),
                "worker_latency_seconds": runner.summarize(worker_times),
                "worker_cpu_seconds": runner.summarize(
                    worker["cpu_seconds"] for run in report["runs"] for worker in run["workers"]
                ),
                "worker_peak_rss_bytes": runner.summarize(
                    worker["peak_rss_bytes"] for run in report["runs"] for worker in run["workers"]
                ),
            },
        )

    def test_wall_p95_regression_gate_checks_matching_inputs_and_explicit_tolerance(self):
        original = {
            "schema_version": 1, "measurement": "fake-provider subprocess",
            "messages": 1000, "agents": 4, "repetitions": 20,
            "environment": {"machine": "fixture"},
            "workload_sha256": "fixture-hash",
            "summary": {"wall_seconds": {"p95": 0.100}},
        }
        faster = original | {"summary": {"wall_seconds": {"p95": 0.109}}}
        slower = original | {"summary": {"wall_seconds": {"p95": 0.111}}}
        self.assertTrue(runner.compare_wall_p95(faster, original, 10)["passed"])
        self.assertFalse(runner.compare_wall_p95(slower, original, 10)["passed"])
        different = original | {"workload_sha256": "different"}
        with self.assertRaisesRegex(ValueError, "workload_sha256"):
            runner.compare_wall_p95(faster, different, 10)
        other_machine = original | {"environment": {"machine": "other"}}
        with self.assertRaisesRegex(ValueError, "environment"):
            runner.compare_wall_p95(faster, other_machine, 10)

    def test_macos_environment_reports_hardware_used_for_comparison(self):
        values = {"hw.model": "MacFixture1,1", "machdep.cpu.brand_string": "Apple Fixture",
                  "hw.memsize": "17179869184"}
        with patch.object(runner.platform, "system", return_value="Darwin"), \
             patch.object(runner.subprocess, "check_output",
                          side_effect=lambda args, **options: values[args[-1]] + "\n"):
            result = runner.benchmark_environment()
        self.assertEqual(result["hardware_model"], "MacFixture1,1")
        self.assertEqual(result["cpu_model"], "Apple Fixture")
        self.assertEqual(result["physical_memory_bytes"], 17179869184)

    def test_cli_rejects_invalid_repetitions_and_timeout(self):
        path = self.fixture()
        for option, value in (("--repetitions", "0"), ("--worker-timeout", "0"),
                              ("--worker-timeout", "nan"), ("--worker-timeout", "inf")):
            with self.subTest(option=option, value=value):
                result = self.run_cli(path, option, value)
                self.assertNotEqual(result.returncode, 0)
                self.assertEqual(result.stdout, "")
                self.assertIn(option, result.stderr)

    def test_rejects_malformed_manifests(self):
        path = self.fixture()
        manifest_path = path / "manifest.json"
        manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
        for update, error in (
            ({"schema_version": True}, "schema_version"),
            ({"schema_version": 2}, "schema_version"),
            ({"messages": 1000.0}, "messages"),
            ({"messages": 999}, "messages"),
            ({"agents": 2}, "agents"),
            ({"provider_slots": ["mock-01"] * 8}, "provider_slots"),
            ({"provider_slots": ["/usr/bin/false"]}, "provider_slots"),
            ({"transcript": "../transcript.jsonl"}, "transcript"),
            ({"project_files": ["project/../manifest.json"]}, "project_files"),
            ({"command": "/usr/bin/false"}, "manifest"),
        ):
            with self.subTest(update=update):
                manifest_path.write_text(json.dumps(manifest | update), encoding="utf-8")
                with self.assertRaisesRegex(ValueError, error):
                    runner.load_workload(path)
        manifest_path.write_text('{"schema_version": 1, "schema_version": 1}', encoding="utf-8")
        with self.assertRaisesRegex(ValueError, "duplicate"):
            runner.load_workload(path)

    def test_rejects_symlinked_transcript_and_project_directory(self):
        path = self.fixture()
        transcript = path / "transcript.jsonl"
        external = self.root / "external.jsonl"
        transcript.rename(external)
        transcript.symlink_to(external)
        with self.assertRaisesRegex((ValueError, OSError), "transcript.jsonl"):
            runner.load_workload(path)
        transcript.unlink()
        external.rename(transcript)
        project = path / "project"
        external_project = self.root / "external-project"
        project.rename(external_project)
        project.symlink_to(external_project, target_is_directory=True)
        with self.assertRaisesRegex(ValueError, "project"):
            runner.load_workload(path)

    def test_rejects_transcript_with_wrong_slots_or_message_count(self):
        path = self.fixture()
        transcript = path / "transcript.jsonl"
        records = transcript.read_text(encoding="utf-8").splitlines(keepends=True)
        assistant = json.loads(records[1])
        assistant["provider_slot"] = "mock-02"
        transcript.write_text("".join([records[0], json.dumps(assistant) + "\n", *records[2:]]), encoding="utf-8")
        with self.assertRaisesRegex(ValueError, "provider_slot"):
            runner.load_workload(path)
        transcript.write_text("".join(records[:-2]), encoding="utf-8")
        with self.assertRaisesRegex(ValueError, "message count"):
            runner.load_workload(path)

    def test_worker_failure_and_bad_accounting_report_the_slot(self):
        wrong_count = {"messages": 0, "cpu_seconds": 0, "peak_rss_bytes": 1}
        wrong_count_script = f"print({json.dumps(wrong_count)!r})"
        for code, error in (("raise SystemExit(7)", "exit status 7"), (wrong_count_script, "expected 2")):
            with self.subTest(error=error), patch.object(runner, "FAKE_PROVIDER_CODE", code):
                with self.assertRaisesRegex(RuntimeError, f"mock-01.*{error}"):
                    runner.run_worker("mock-01", b"{}\n{}\n", 2, 5)

    def test_worker_timeout_reaps_the_subprocess(self):
        pid_file = self.root / "worker.pid"
        code = (
            "import os, time\n"
            f"with open({str(pid_file)!r}, 'w') as stream:\n"
            "    stream.write(str(os.getpid()))\n"
            "time.sleep(30)\n"
        )
        with patch.object(runner, "FAKE_PROVIDER_CODE", code):
            with self.assertRaisesRegex(RuntimeError, "mock-01.*timed out"):
                runner.run_worker("mock-01", b"{}\n{}\n", 2, 2)
        with self.assertRaises(ProcessLookupError):
            os.kill(int(pid_file.read_text(encoding="utf-8")), 0)

    @staticmethod
    def run_cli(path, *options):
        return subprocess.run(
            [sys.executable, str(Path(runner.__file__)), "--workload", str(path), *options],
            capture_output=True, text=True, timeout=15,
        )


if __name__ == "__main__":
    unittest.main()
