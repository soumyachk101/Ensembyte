#!/usr/bin/env python3
"""[INPUT]: Reads raw displayed-window XCTest attachments and native verification metadata.
[OUTPUT]: Reports latency, frame coverage, and paired process RSS after inactive transcript release.
[POS]: Summarizes actual compositor observations for repeatable, same-machine comparisons.
[PROTOCOL]: Update this header on change, then check AGENTS.md
"""
import argparse
from collections import Counter
import json
import math
from pathlib import Path
from statistics import median

from compare_swift_native_benchmarks import toolchain


def distribution(values):
    if not values:
        return {"count": 0, "median": None, "p95": None}
    if any(type(value) not in (float, int) or not math.isfinite(value) or value < 0 for value in values):
        raise ValueError("nonfinite or negative benchmark value")
    ordered = sorted(values)
    return {"count": len(values), "median": median(ordered), "p95": ordered[math.ceil(0.95 * len(values)) - 1]}


def summarize(records):
    groups = {}
    seen = set()
    for record in records:
        receipt = record["receipt"]
        request = receipt["request"]
        workers = request.get("streamWorkers") or 0
        messages = request["messageCount"]
        identity = request["launchID"]
        if receipt["schemaVersion"] != 1 or messages not in (1000, 10000) or workers not in (0, 1, 4, 8):
            raise ValueError("unexpected displayed benchmark workload")
        if identity in seen:
            raise ValueError(f"duplicate displayed benchmark launch {identity}")
        seen.add(identity)
        groups.setdefault((messages, workers), []).append(record)
    if not groups:
        raise ValueError("no displayed benchmark receipts")
    return {f"messages-{m}-workers-{w}": summarize_workload(group, w) for (m, w), group in sorted(groups.items())}


def summarize_workload(group, workers):
    receipts = [row["receipt"] for row in group]
    fragments = [row.get("streamDeltasDuringScroll", []) for row in receipts]
    if any(len(counts) != workers or any(type(n) is not int or n <= 0 for n in counts) for counts in fragments):
        raise ValueError("missing mock worker stream coverage")
    samples = [sample for row in receipts for sample in row["samples"]]
    result = {
        "launches": len(group),
        "startup_seconds": distribution([row["readinessSeconds"] for row in group]),
        "first_observed_frame_seconds": distribution([row["firstObservedFrameFromSpawnSeconds"] for row in group
                                                       if row.get("firstObservedFrameFromSpawnSeconds") is not None]),
        "idle_cpu_percent": distribution([row["idleCPUPercent"] for row in receipts]),
        "idle_resident_bytes": distribution([row["idleResidentBytes"] for row in receipts]),
        "scroll_observed_intervals_seconds": distribution([interval for row in receipts
                                                            for interval in row["scrollFrameIntervals"]]),
        "stream_deltas_per_worker": distribution([count for row in fragments for count in row]),
    }
    geometry = [sample["scrollGeometry"] for sample in samples if "scrollGeometry" in sample]
    if geometry:
        result["scrollGeometry"] = {
            "layoutChanges": sum(item["layoutChanges"] for item in geometry),
            "stableDisplacementPoints": sum(item["stableDisplacementPoints"] for item in geometry),
        }
    probes = [row["scrollStreamActivity"] for row in receipts if "scrollStreamActivity" in row]
    if probes:
        result["scrollStreamActivity"] = {
            key: sum(probe[key] for probe in probes)
            for key in ("timersArmed", "timerWakesWhileScrolling", "timerWakesBeforeCurrentDeadline", "rowsDrained")
        }
    operations = [row["scrollTimelineOperations"] for row in receipts if "scrollTimelineOperations" in row]
    if operations:
        keys = ("grouping", "mountWindow", "loadEarlier")
        if any(not isinstance(operation, dict) or operation.keys() != set(keys) for operation in operations):
            raise ValueError("unexpected scroll timeline operations")
        result["scrollTimelineOperations"] = {}
        for key in keys:
            times, dropped = [], 0
            for operation in operations:
                measurement = operation[key]
                if (not isinstance(measurement, dict) or type(measurement.get("dropped")) is not int
                        or measurement["dropped"] < 0):
                    raise ValueError("invalid timeline operation drop count")
                seconds = measurement.get("seconds")
                if not isinstance(seconds, list) or len(seconds) > 512:
                    raise ValueError("invalid timeline operation samples")
                times.extend(seconds)
                dropped += measurement["dropped"]
            result["scrollTimelineOperations"][key] = distribution(times) | {"dropped": dropped}
    capture = [row["scrollCapture"] for row in receipts if row.get("scrollCapture") is not None]
    if capture:
        frame_intervals = []
        frame_counts = []
        workload_times = []
        dropped = 0
        for group in capture:
            frame_count = group["recordedVisibleCompleteFrames"]
            intervals = group["intervalsSeconds"]
            if (type(frame_count) is not int or not 0 <= frame_count <= 512 or not isinstance(intervals, list)
                    or len(intervals) != max(0, frame_count - 1)):
                raise ValueError("invalid scroll capture count")
            if type(group["dropped"]) is not int or group["dropped"] < 0:
                raise ValueError("invalid scroll capture drop count")
            frame_counts.append(frame_count)
            workload_times.append(group["workloadSeconds"])
            frame_intervals.extend(intervals)
            dropped += group["dropped"]
        result["scrollCapture"] = {
            "recorded_frames": distribution(frame_counts),
            "workload_seconds": distribution(workload_times),
            "frame_intervals_seconds": distribution(frame_intervals),
            "dropped": dropped,
        }
    retention = [row["transcriptMemoryRetention"] for row in receipts if row.get("transcriptMemoryRetention") is not None]
    if retention:
        result["transcriptMemoryRetention"] = summarize_transcript_retention(retention)
    for kind in ("firstFrame", "threadSwitch", "scroll"):
        matches = [sample for sample in samples if sample["kind"] == kind]
        latencies = []
        reasons = Counter()
        for sample in matches:
            presented = sample.get("presentedAt")
            reason = sample.get("missingReason")
            if (presented is None) == (not reason):
                raise ValueError("a sample requires one presentation or missing reason")
            if presented is None:
                reasons[reason] += 1
            else:
                latencies.append(presented - sample["startedAt"])
        result[kind] = {"requested": len(matches), "observed": len(latencies),
                        "missing_reasons": dict(sorted(reasons.items())), "latency_seconds": distribution(latencies)}
    return result


def summarize_transcript_retention(receipts):
    before, after = [], []
    alive = 0
    for row in receipts:
        baseline = row.get("residentBytesBeforeRelease")
        released = row.get("didReleaseInactiveRuntime")
        settled = row.get("residentBytesAfterRelease")
        still_alive = row.get("inactiveRuntimeStillAlive")
        if type(baseline) is not int or baseline <= 0 or type(released) is not bool:
            raise ValueError("invalid transcript retention receipt")
        if not released:
            if settled is not None or still_alive is not None:
                raise ValueError("invalid transcript retention release state")
            continue
        if type(settled) is not int or settled <= 0 or type(still_alive) is not bool:
            raise ValueError("invalid transcript retention release state")
        before.append(baseline)
        after.append(settled)
        alive += still_alive
    return {
        "measured_launches": len(receipts),
        "released_inactive_runtimes": len(before),
        "released_runtimes_still_alive": alive,
        "paired_rss_before_bytes": distribution(before),
        "paired_rss_after_bytes": distribution(after),
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("profile", type=Path, help="benchmark result directory with exported Attachments")
    args = parser.parse_args()
    try:
        sha, source_state, environment = toolchain(args.profile)
        records = []
        for path in sorted((args.profile / "Attachments").glob("*.json")):
            if path.name == "manifest.json":
                continue
            with path.open("rb") as stream:
                payload = stream.read(196609)
            if len(payload) > 196608:
                raise ValueError(f"{path}: receipt exceeds 192 KiB")
            records.append(json.loads(payload))
        print(json.dumps({"revision": sha, "source_state": source_state, "environment": environment,
                          "workloads": summarize(records)}, indent=2))
    except (OSError, ValueError, KeyError, TypeError, OverflowError) as error:
        parser.exit(1, f"{parser.prog}: {error}\n")


if __name__ == "__main__":
    main()
