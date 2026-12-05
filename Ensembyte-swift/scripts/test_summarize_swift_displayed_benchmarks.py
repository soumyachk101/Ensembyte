"""[INPUT]: Synthetic displayed-window sample receipts.
[OUTPUT]: Checks the report's timing distributions and missing-frame counts.
[POS]: Verifies the receipt reader without a graphical session.
[PROTOCOL]: Update this header on change, then check AGENTS.md
"""
import copy
import unittest

from summarize_swift_displayed_benchmarks import summarize


def receipt():
    return {
        "readinessSeconds": 0.25,
        "firstObservedFrameFromSpawnSeconds": 0.12,
        "receipt": {
            "schemaVersion": 1,
            "request": {"messageCount": 1000, "launchID": "one", "streamWorkers": 1},
            "idleCPUPercent": 0.3,
            "idleResidentBytes": 50_000,
            "scrollFrameIntervals": [0.05],
            "streamDeltasDuringScroll": [50],
            "samples": [
                {"kind": "firstFrame", "startedAt": 1, "presentedAt": 1.12},
                {"kind": "threadSwitch", "startedAt": 2, "presentedAt": 2.5},
                {"kind": "threadSwitch", "startedAt": 3, "missingReason": "timeout"},
                {"kind": "scroll", "startedAt": 4, "presentedAt": 4.5},
            ],
        },
    }


class DisplayedBenchmarkSummaryTests(unittest.TestCase):
    def test_reports_observed_samples_and_keeps_missing_ones_visible(self):
        report = summarize([receipt()])["messages-1000-workers-1"]
        self.assertEqual(report["launches"], 1)
        self.assertEqual(report["startup_seconds"], {"count": 1, "median": 0.25, "p95": 0.25})
        self.assertEqual(report["threadSwitch"]["observed"], 1)
        self.assertEqual(report["threadSwitch"]["requested"], 2)
        self.assertEqual(report["threadSwitch"]["missing_reasons"], {"timeout": 1})
        self.assertEqual(report["stream_deltas_per_worker"]["median"], 50)

    def test_reports_scroll_geometry_and_early_timer_wakes_when_present(self):
        result = receipt()
        result["receipt"]["samples"][-1]["scrollGeometry"] = {"layoutChanges": 2, "stableDisplacementPoints": 14}
        result["receipt"]["scrollStreamActivity"] = {
            "timersArmed": 3, "timerWakesWhileScrolling": 2, "timerWakesBeforeCurrentDeadline": 1, "rowsDrained": 4
        }
        report = summarize([result])["messages-1000-workers-1"]
        self.assertEqual(report["scrollGeometry"]["layoutChanges"], 2)
        self.assertEqual(report["scrollGeometry"]["stableDisplacementPoints"], 14)
        self.assertEqual(report["scrollStreamActivity"]["timerWakesBeforeCurrentDeadline"], 1)
        self.assertNotIn("scrollStreamActivity", summarize([receipt()])["messages-1000-workers-1"])

    def test_rejects_duplicate_or_unqualified_observations(self):
        result = receipt()
        with self.assertRaisesRegex(ValueError, "duplicate"):
            summarize([result, copy.deepcopy(result)])
        result["receipt"]["samples"][1]["presentedAt"] = 1
        with self.assertRaisesRegex(ValueError, "negative"):
            summarize([result])

    def test_reports_timeline_operation_costs_and_recording_limits(self):
        result = receipt()
        result["receipt"]["scrollTimelineOperations"] = {
            "grouping": {"seconds": [0.000125, 0.00025], "dropped": 1},
            "mountWindow": {"seconds": [0.002], "dropped": 0},
            "loadEarlier": {"seconds": [], "dropped": 0},
        }
        report = summarize([result])["messages-1000-workers-1"]["scrollTimelineOperations"]
        self.assertEqual(report["grouping"]["p95"], 0.00025)
        self.assertEqual(report["grouping"]["count"], 2)
        self.assertEqual(report["grouping"]["dropped"], 1)
        self.assertIsNone(report["loadEarlier"]["p95"])
        self.assertNotIn("scrollTimelineOperations", summarize([receipt()])["messages-1000-workers-1"])
        result["receipt"]["scrollTimelineOperations"]["loadEarlier"]["dropped"] = -1
        with self.assertRaisesRegex(ValueError, "drop count"):
            summarize([result])

    def test_transcript_retention_pairs_only_admitted_releases(self):
        retained = receipt()
        retained["receipt"]["transcriptMemoryRetention"] = {
            "selectedMessages": 1001, "inactiveMessagesBeforeRelease": 1000,
            "didReleaseInactiveRuntime": True, "inactiveRuntimeStillAlive": True,
            "residentBytesBeforeRelease": 50_000, "residentBytesAfterRelease": 52_000,
        }
        unavailable = receipt()
        unavailable["receipt"]["request"]["launchID"] = "two"
        unavailable["receipt"]["transcriptMemoryRetention"] = {
            "selectedMessages": 1001, "inactiveMessagesBeforeRelease": 0,
            "didReleaseInactiveRuntime": False, "residentBytesBeforeRelease": 60_000,
        }
        group = "messages-1000-workers-1"
        report = summarize([retained, unavailable])[group]["transcriptMemoryRetention"]
        self.assertEqual(report["measured_launches"], 2)
        self.assertEqual(report["released_inactive_runtimes"], 1)
        self.assertEqual(report["released_runtimes_still_alive"], 1)
        self.assertEqual(report["paired_rss_before_bytes"]["median"], 50_000)
        self.assertEqual(report["paired_rss_after_bytes"]["median"], 52_000)
        self.assertNotIn("transcriptMemoryRetention", summarize([receipt()])[group])
        del retained["receipt"]["transcriptMemoryRetention"]["residentBytesAfterRelease"]
        with self.assertRaisesRegex(ValueError, "transcript retention"):
            summarize([retained])

    def test_marks_an_empty_timing_distribution(self):
        result = receipt()
        result["receipt"]["samples"][1] = {"kind": "threadSwitch", "startedAt": 2, "missingReason": "timeout"}
        report = summarize([result])["messages-1000-workers-1"]
        self.assertEqual(report["threadSwitch"]["latency_seconds"], {"count": 0, "median": None, "p95": None})

    def test_reports_contiguous_capture_samples_separately_from_input_matches(self):
        result = receipt()
        result["receipt"]["scrollCapture"] = {
            "workloadSeconds": 1, "recordedVisibleCompleteFrames": 3,
            "intervalsSeconds": [0.016, 0.028], "dropped": 0,
        }
        report = summarize([result])["messages-1000-workers-1"]
        self.assertEqual(report["scroll"]["observed"], 1)
        self.assertEqual(report["scrollCapture"]["frame_intervals_seconds"]["p95"], 0.028)
        self.assertEqual(report["scrollCapture"]["recorded_frames"]["median"], 3)
        result["receipt"]["scrollCapture"]["recordedVisibleCompleteFrames"] = 2
        with self.assertRaisesRegex(ValueError, "scroll capture count"):
            summarize([result])


if __name__ == "__main__":
    unittest.main()
