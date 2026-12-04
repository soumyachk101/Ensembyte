#!/usr/bin/env python3
"""[INPUT]: Consumes full native benchmark exports and revision/toolchain records.
[OUTPUT]: Reports per-metric p95 comparisons and exits when a tolerance is exceeded.
[POS]: Provides an opt-in local regression gate for isolated Swift benchmarks.
[PROTOCOL]: Update this header on change, then check AGENTS.md
"""

import argparse
import json
import math
from pathlib import Path
import re


TRANSCRIPT_SIZES = (1000, 10000)
SAMPLE_COUNT = 20
EXPECTED = {
    "isolated-host-startup": "seconds",
    "isolated-host-idle-cpu": "percent-of-one-core",
    "isolated-host-idle-resident": "bytes",
    "stream-buffer-drain": "seconds",
    "incremental-markdown-parse": "seconds",
    "markdown-offscreen-layout": "seconds",
    "main-queue-delay-during-stream-layout": "seconds",
    "synthetic-provider-stop-to-exit": "seconds",
    "library-interrupted-write-reopen": "seconds",
    "library-confirmed-backup-recovery": "seconds",
}
STORAGE = {"transcript read": "transcript-read", "transcript salvage": "transcript-salvage"}
for count in TRANSCRIPT_SIZES:
    EXPECTED[f"transcript-group-and-raster-{count}"] = "seconds"
    for state in ("reload", "resident"):
        EXPECTED[f"thread-selection-{state}-{count}"] = "seconds"
    for name in STORAGE.values():
        EXPECTED[f"{name}-{count}"] = "seconds"
PROVIDER_WORKLOAD = {
    f"mock-provider-{name}-p{workers}-m{messages}": unit
    for workers in (1, 4, 8)
    for messages in TRANSCRIPT_SIZES
    for name, unit in (
        ("batch-wall", "seconds"), ("external-cpu", "seconds"),
        ("external-resident", "bytes"), ("cancel-to-exit", "seconds"),
    )
}


def toolchain(profile):
    revision, state, *environment = (profile / "Verification.txt").read_text(encoding="utf-8").splitlines()
    if not re.fullmatch(r"[0-9a-f]{40}|[0-9a-f]{64}", revision):
        raise ValueError(f"{profile}: verification must record a full Git revision")
    if state not in {"Working tree is clean", "Working tree has changes"} or not environment:
        raise ValueError(f"{profile}: verification must record source state and toolchain")
    return revision, state, environment


def read_metrics(profile, expected=EXPECTED):
    results = {}
    for file in sorted((profile / "Attachments").glob("*.json")):
        if file.name == "manifest.json":
            continue
        with file.open("rb") as stream:
            data = stream.read(65_537)
        if len(data) > 65_536:
            raise ValueError(f"{file}: oversized metric attachment")
        record = json.loads(data)
        if (not isinstance(record, dict) or type(record.get("schemaVersion")) is not int
                or record["schemaVersion"] != 1 or not isinstance(record.get("measurement"), str)):
            raise ValueError(f"{file}: expected a version 1 benchmark metric")
        name = record["measurement"]
        if name in STORAGE:
            name = f"{STORAGE[name]}-{record.get('messages')}"
            unit, samples = "seconds", record.get("elapsedSeconds")
        else:
            unit, samples = record.get("unit"), record.get("samples")
        if name not in expected or unit != expected[name]:
            raise ValueError(f"{file}: unexpected metric name or unit for {name}")
        if name in results:
            raise ValueError(f"{profile}: duplicate metric {name}")
        if not isinstance(samples, list) or len(samples) != SAMPLE_COUNT:
            raise ValueError(f"{file}: expected {SAMPLE_COUNT} samples")
        try:
            valid = all(type(value) in (int, float) and math.isfinite(value) and value >= 0 for value in samples)
        except OverflowError:
            valid = False
        if not valid:
            raise ValueError(f"{file}: expected finite nonnegative samples")
        rank = math.ceil(0.95 * SAMPLE_COUNT)
        results[name] = sorted(samples)[rank - 1]
    missing = expected.keys() - results.keys()
    if missing:
        raise ValueError(f"{profile}: missing metrics: {', '.join(sorted(missing))}")
    return results


def compare(baseline, candidate, tolerance_percent, *, provider_workload_only=False):
    if not math.isfinite(tolerance_percent) or tolerance_percent < 0:
        raise ValueError("tolerance must be finite and nonnegative")
    baseline_revision, baseline_state, baseline_environment = toolchain(baseline)
    candidate_revision, candidate_state, candidate_environment = toolchain(candidate)
    if baseline_environment != candidate_environment:
        raise ValueError("baseline toolchain and platform must match the candidate")
    expected = PROVIDER_WORKLOAD if provider_workload_only else EXPECTED
    references = read_metrics(baseline, expected)
    observations = read_metrics(candidate, expected)
    metrics = {}
    for name, unit in sorted(expected.items()):
        reference = references[name]
        maximum = reference * (1 + tolerance_percent / 100)
        if not math.isfinite(maximum):
            raise ValueError(f"{name}: tolerance exceeds the representable range")
        observed = observations[name]
        metrics[name] = {"unit": unit, "baseline_p95": reference, "candidate_p95": observed,
                         "maximum_p95": maximum, "passed": observed <= maximum}
    return {
        "schema_version": 1,
        "baseline_revision": baseline_revision,
        "candidate_revision": candidate_revision,
        "baseline_source_state": baseline_state,
        "candidate_source_state": candidate_state,
        "environment": candidate_environment,
        "tolerance_percent": tolerance_percent,
        "passed": all(metric["passed"] for metric in metrics.values()),
        "metrics": metrics,
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--baseline", type=Path, required=True, help="prior native benchmark result directory")
    parser.add_argument("--candidate", type=Path, required=True, help="current native benchmark result directory")
    parser.add_argument("--tolerance-percent", type=float, required=True, help="allowed increase in each p95")
    parser.add_argument("--provider-workload-only", action="store_true",
                        help="compare the 24 metrics from isolated mock-provider profiles")
    args = parser.parse_args()
    try:
        report = compare(args.baseline, args.candidate, args.tolerance_percent,
                         provider_workload_only=args.provider_workload_only)
    except (OSError, ValueError, RecursionError) as error:
        parser.exit(1, f"{parser.prog}: {error}\n")
    print(json.dumps(report, indent=2))
    return 0 if report["passed"] else 1


if __name__ == "__main__":
    raise SystemExit(main())
