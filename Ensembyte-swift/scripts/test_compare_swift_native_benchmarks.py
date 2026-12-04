"""[INPUT]: Synthetic XCTest exports and verification records.
[OUTPUT]: Tests native benchmark comparison and input rejection.
[POS]: Verifies the local comparison gate without running XCTest.
[PROTOCOL]: Update this header on change, then check AGENTS.md
"""

import json
from pathlib import Path
import tempfile
import unittest

from compare_swift_native_benchmarks import compare


class NativeBenchmarkComparisonTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        root = Path(temporary.name)
        self.baseline = root / "baseline"
        self.candidate = root / "candidate"
        self.write_profile(self.baseline, "a" * 40)
        self.write_profile(self.candidate, "b" * 40)

    def write_profile(self, root, sha):
        attachments = root / "Attachments"
        attachments.mkdir(parents=True)
        (root / "Verification.txt").write_text(
            f"{sha}\nWorking tree is clean\nXcode 27.2\nBuild version 27B52\n"
            "Apple Swift version 6.4.2\nTarget: arm64-apple-macosx27.2.0\n"
            "git version 2.54.0\nmacOS 27.2.1, SDK 27.2, architecture arm64\n",
            encoding="utf-8",
        )
        self.write_metric(root, "host-start", "isolated-host-startup", "seconds")
        self.write_metric(root, "idle-cpu", "isolated-host-idle-cpu", "percent-of-one-core")
        self.write_metric(root, "idle-rss", "isolated-host-idle-resident", "bytes")
        for name in (
            "stream-buffer-drain", "incremental-markdown-parse", "markdown-offscreen-layout",
            "main-queue-delay-during-stream-layout", "synthetic-provider-stop-to-exit",
            "library-interrupted-write-reopen", "library-confirmed-backup-recovery",
        ):
            self.write_metric(root, name, name, "seconds")
        for messages in (1000, 10000):
            render = f"transcript-group-and-raster-{messages}"
            self.write_metric(root, render, render, "seconds")
            for state in ("reload", "resident"):
                name = f"thread-selection-{state}-{messages}"
                self.write_metric(root, name, name, "seconds")
            for measurement in ("transcript read", "transcript salvage"):
                (attachments / f"{measurement}-{messages}.json").write_text(
                    json.dumps({"schemaVersion": 1, "measurement": measurement, "messages": messages,
                                "elapsedSeconds": [1] * 20}),
                    encoding="utf-8",
                )
        (attachments / "manifest.json").write_text("[]", encoding="utf-8")

    def write_metric(self, root, file, measurement, unit, samples=None):
        (root / "Attachments" / f"{file}.json").write_text(
            json.dumps({"schemaVersion": 1, "measurement": measurement, "unit": unit,
                        "samples": [1] * 20 if samples is None else samples}),
            encoding="utf-8",
        )

    def test_compares_every_metric_across_revisions_at_nearest_rank_p95(self):
        self.write_metric(self.candidate, "host-start", "isolated-host-startup", "seconds",
                          [1] * 18 + [1.1, 99])
        report = compare(self.baseline, self.candidate, 10)
        self.assertTrue(report["passed"])
        self.assertEqual(len(report["metrics"]), 20)
        self.assertTrue(report["metrics"]["transcript-group-and-raster-10000"]["passed"])
        self.assertEqual(report["metrics"]["isolated-host-startup"]["candidate_p95"], 1.1)
        self.assertEqual(report["baseline_revision"], "a" * 40)
        self.assertEqual(report["candidate_revision"], "b" * 40)

    def test_reports_a_regression_outside_the_explicit_tolerance(self):
        self.write_metric(self.candidate, "host-start", "isolated-host-startup", "seconds", [2] * 20)
        report = compare(self.baseline, self.candidate, 10)
        self.assertFalse(report["passed"])
        self.assertFalse(report["metrics"]["isolated-host-startup"]["passed"])

    def test_rejects_missing_or_duplicate_metrics(self):
        (self.candidate / "Attachments" / "host-start.json").unlink()
        with self.assertRaisesRegex(ValueError, "missing metrics"):
            compare(self.baseline, self.candidate, 10)
        self.write_metric(self.candidate, "host-new", "isolated-host-startup", "seconds")
        self.write_metric(self.candidate, "host-duplicate", "isolated-host-startup", "seconds")
        with self.assertRaisesRegex(ValueError, "duplicate metric"):
            compare(self.baseline, self.candidate, 10)

    def test_requires_transcript_render_and_library_recovery_attachments(self):
        for name in ("thread-selection-reload-10000", "library-confirmed-backup-recovery",
                     "transcript-group-and-raster-10000"):
            with self.subTest(metric=name):
                attachment = self.candidate / "Attachments" / f"{name}.json"
                attachment.unlink()
                with self.assertRaisesRegex(ValueError, f"missing metrics: {name}"):
                    compare(self.baseline, self.candidate, 10)
                self.write_metric(self.candidate, name, name, "seconds")

    def write_persistence_metrics(self, root, samples=None):
        for messages in (1000, 10000):
            name = f"persistence-restart-ready-{messages}"
            self.write_metric(root, name, name, "seconds", samples)

    def test_legacy_and_current_profiles_compare_all_shared_metrics(self):
        self.write_persistence_metrics(self.candidate)
        for baseline, candidate in ((self.baseline, self.candidate), (self.candidate, self.baseline)):
            report = compare(baseline, candidate, 10)
            self.assertTrue(report["passed"])
            self.assertEqual(len(report["metrics"]), 20)

    def test_warm_grouping_metrics_are_optional_for_legacy_exports_and_must_be_complete(self):
        for messages in (1000, 10000):
            for path in ("scan", "version"):
                metric = f"warm-timeline-grouping-{path}-{messages}"
                self.write_metric(self.candidate, metric, metric, "seconds")
        report = compare(self.baseline, self.candidate, 10)
        self.assertTrue(report["passed"])
        self.assertEqual(len(report["metrics"]), 20)
        missing = "warm-timeline-grouping-version-10000"
        (self.candidate / "Attachments" / f"{missing}.json").unlink()
        with self.assertRaisesRegex(ValueError, missing):
            compare(self.baseline, self.candidate, 10)

    def test_complete_restart_profiles_compare_both_sizes_and_report_regressions(self):
        self.write_persistence_metrics(self.baseline)
        self.write_persistence_metrics(self.candidate, [1] * 18 + [1.2, 99])
        report = compare(self.baseline, self.candidate, 10, require_persistence_restart=True)
        self.assertEqual(len(report["metrics"]), 22)
        self.assertFalse(report["passed"])
        for messages in (1000, 10000):
            result = report["metrics"][f"persistence-restart-ready-{messages}"]
            self.assertEqual(result["candidate_p95"], 1.2)
            self.assertFalse(result["passed"])

    def test_requires_both_restart_sizes_for_each_profile_in_restart_comparison(self):
        with self.assertRaisesRegex(ValueError, "persistence-restart-ready-1000"):
            compare(self.baseline, self.candidate, 10, require_persistence_restart=True)
        self.write_persistence_metrics(self.baseline)
        with self.assertRaisesRegex(ValueError, "candidate.*persistence-restart-ready-10000"):
            compare(self.baseline, self.candidate, 10, require_persistence_restart=True)
        self.write_persistence_metrics(self.candidate)
        (self.candidate / "Attachments" / "persistence-restart-ready-10000.json").unlink()
        with self.assertRaisesRegex(ValueError, "persistence-restart-ready-10000"):
            compare(self.baseline, self.candidate, 10)

    def test_rejects_a_mismatched_toolchain_unit_or_sample_count(self):
        verification = self.candidate / "Verification.txt"
        before = verification.read_text(encoding="utf-8")
        verification.write_text(before.replace("Xcode 27.2", "Xcode 27.3"), encoding="utf-8")
        with self.assertRaisesRegex(ValueError, "toolchain"):
            compare(self.baseline, self.candidate, 10)
        verification.write_text(before, encoding="utf-8")
        self.write_metric(self.candidate, "host-start", "isolated-host-startup", "bytes")
        with self.assertRaisesRegex(ValueError, "unit"):
            compare(self.baseline, self.candidate, 10)
        self.write_metric(self.candidate, "host-start", "isolated-host-startup", "seconds", [1])
        with self.assertRaisesRegex(ValueError, "20 samples"):
            compare(self.baseline, self.candidate, 10)

    def test_provider_workload_profiles_require_all_workloads(self):
        for profile in (self.baseline, self.candidate):
            for path in (profile / "Attachments").glob("*.json"):
                if path.name != "manifest.json":
                    path.unlink()
            for messages in (1000, 10000):
                for workers in (1, 4, 8):
                    for metric, unit in (("batch-wall", "seconds"), ("external-cpu", "seconds"),
                                         ("external-resident", "bytes"), ("cancel-to-exit", "seconds")):
                        name = f"mock-provider-{metric}-p{workers}-m{messages}"
                        self.write_metric(profile, name, name, unit)

        report = compare(self.baseline, self.candidate, 25, provider_workload_only=True)
        self.assertTrue(report["passed"])
        self.assertEqual(len(report["metrics"]), 24)
        missing = "mock-provider-cancel-to-exit-p8-m10000"
        (self.candidate / "Attachments" / f"{missing}.json").unlink()
        with self.assertRaisesRegex(ValueError, missing):
            compare(self.baseline, self.candidate, 25, provider_workload_only=True)


    def test_application_restart_profile_requires_both_transcript_sizes(self):
        names = ("application-restart-1000", "application-restart-10000")
        for profile in (self.baseline, self.candidate):
            for path in (profile / "Attachments").glob("*.json"):
                if path.name != "manifest.json":
                    path.unlink()
            for name in names:
                self.write_metric(profile, name, name, "seconds")
        report = compare(self.baseline, self.candidate, 25, application_restart_only=True)
        self.assertTrue(report["passed"])
        self.assertEqual(set(report["metrics"]), set(names))
        (self.candidate / "Attachments" / f"{names[1]}.json").unlink()
        with self.assertRaisesRegex(ValueError, names[1]):
            compare(self.baseline, self.candidate, 25, application_restart_only=True)

    def test_hydra_restart_requires_a_complete_profile_and_reports_regression(self):
        names = [f"hydra-restart-{boundary}" for boundary in
                 ("beforeDispatch", "dirtyWorktree", "publication")]
        for profile in (self.baseline, self.candidate):
            for path in (profile / "Attachments").glob("*.json"):
                if path.name != "manifest.json":
                    path.unlink()
            for name in names:
                self.write_metric(profile, name, name, "seconds")
        report = compare(self.baseline, self.candidate, 25, hydra_restart_only=True)
        self.assertTrue(report["passed"])
        self.assertEqual(set(report["metrics"]), set(names))
        name = names[-1]
        self.write_metric(self.candidate, name, name, "seconds", [1.4] * 20)
        self.assertFalse(compare(self.baseline, self.candidate, 25, hydra_restart_only=True)["passed"])
        (self.candidate / "Attachments" / f"{name}.json").unlink()
        with self.assertRaisesRegex(ValueError, name):
            compare(self.baseline, self.candidate, 25, hydra_restart_only=True)


if __name__ == "__main__":
    unittest.main()
