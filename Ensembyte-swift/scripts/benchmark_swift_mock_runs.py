# [INPUT]: Version 1 fixtures from benchmark_swift_workload and CLI timing options
# [OUTPUT]: Version 1 JSON with per-run wall time, worker counts, and latency distributions
# [POS]: Measures synthetic transcript ingestion by fixed local Python subprocesses.
# [PROTOCOL]: Update this header on change, then check AGENTS.md

import argparse
from concurrent.futures import ThreadPoolExecutor
from hashlib import sha256
import json
import math
import os
from pathlib import Path
import platform
import stat
from statistics import median
import subprocess
import sys
from time import monotonic

from benchmark_swift_workload import AGENT_COUNTS, MESSAGE_COUNTS


MANIFEST = "manifest.json"
TRANSCRIPT = "transcript.jsonl"
PROJECT_DIRECTORIES = (
    "project",
    "project/Sources",
    "project/Sources/BenchmarkInventory",
    "project/Fixtures",
)
PROJECT_FILES = (
    "project/Package.swift",
    "project/README.md",
    "project/Sources/BenchmarkInventory/Inventory.swift",
    "project/Fixtures/inventory.json",
)
MANIFEST_FIELDS = {
    "schema_version", "seed", "messages", "agents", "transcript", "project", "project_files",
    "provider_slots",
}
MAX_FIXTURE_RECORD_BYTES = 16 * 1024
FAKE_PROVIDER_CODE = """\
import json
import resource
import sys

messages = 0
for messages, line in enumerate(sys.stdin.buffer, start=1):
    json.loads(line)
usage = resource.getrusage(resource.RUSAGE_SELF)
# macOS reports ru_maxrss in bytes. Linux reports it in KiB.
rss_scale = 1 if sys.platform == "darwin" else 1024
print(json.dumps({
    "messages": messages,
    "cpu_seconds": usage.ru_utime + usage.ru_stime,
    "peak_rss_bytes": usage.ru_maxrss * rss_scale,
}))
"""


def unique_json_fields(pairs):
    fields = {}
    for name, value in pairs:
        if name in fields:
            raise ValueError(f"duplicate JSON field {name!r}")
        fields[name] = value
    return fields


def decode_json(data, source):
    if len(data) > MAX_FIXTURE_RECORD_BYTES:
        raise ValueError(f"{source}: JSON exceeds {MAX_FIXTURE_RECORD_BYTES} bytes")
    try:
        return json.loads(data.decode("utf-8"), object_pairs_hook=unique_json_fields)
    except (ValueError, RecursionError) as error:
        raise ValueError(f"{source}: {error}") from error


def open_fixture(directory, filename):
    flags = os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK
    descriptor = os.open(filename, flags, dir_fd=directory)
    stream = os.fdopen(descriptor, "rb")
    if not stat.S_ISREG(os.fstat(descriptor).st_mode):
        stream.close()
        raise ValueError(f"{filename} must be a regular file")
    return stream


def load_manifest(directory):
    with open_fixture(directory, MANIFEST) as stream:
        manifest = decode_json(stream.read(MAX_FIXTURE_RECORD_BYTES + 1), MANIFEST)
    if not isinstance(manifest, dict) or manifest.keys() != MANIFEST_FIELDS:
        raise ValueError(f"{MANIFEST}: expected fixture schema version 1 fields")
    if type(manifest["schema_version"]) is not int or manifest["schema_version"] != 1:
        raise ValueError(f"{MANIFEST}: schema_version must be 1")
    if type(manifest["seed"]) is not int:
        raise ValueError(f"{MANIFEST}: seed must be an integer")
    messages = manifest["messages"]
    if type(messages) is not int or messages not in MESSAGE_COUNTS:
        raise ValueError(f"{MANIFEST}: messages must be 1000 or 10000")
    agents = manifest["agents"]
    if type(agents) is not int or agents not in AGENT_COUNTS:
        raise ValueError(f"{MANIFEST}: agents must be 1, 4, or 8")
    slots = [f"mock-{index:02d}" for index in range(1, agents + 1)]
    if manifest["provider_slots"] != slots:
        raise ValueError(f"{MANIFEST}: provider_slots must match the generated slots for {agents} agents")
    if manifest["transcript"] != TRANSCRIPT:
        raise ValueError(f"{MANIFEST}: transcript must be {TRANSCRIPT}")
    if manifest["project"] != "project":
        raise ValueError(f"{MANIFEST}: project must be 'project'")
    files = manifest["project_files"]
    if not isinstance(files, list) or len(files) != len(PROJECT_FILES) or any(
        filename not in files for filename in PROJECT_FILES
    ):
        raise ValueError(f"{MANIFEST}: project_files must list the generated project files")
    return messages, slots


def read_message(stream, index, role, slot):
    line = stream.readline(MAX_FIXTURE_RECORD_BYTES + 1)
    if not line:
        raise ValueError(f"{TRANSCRIPT}: message count is too small, missing message {index}")
    source = f"{TRANSCRIPT}:{index}"
    record = decode_json(line, source)
    if not isinstance(record, dict) or record.get("id") != f"message-{index:05d}":
        raise ValueError(f"{source}: expected message ID message-{index:05d}")
    if record.get("role") != role:
        raise ValueError(f"{source}: expected {role} role")
    text = record.get("text")
    if not isinstance(text, str) or not text.strip():
        raise ValueError(f"{source}: text must be a nonempty string")
    if role == "assistant" and record.get("provider_slot") != slot:
        raise ValueError(f"{source}: expected provider_slot {slot}")
    fields = {"id", "role", "text", "provider_slot"} if role == "assistant" else {"id", "role", "text"}
    if record.keys() != fields:
        raise ValueError(f"{source}: unexpected message fields")
    return line


def load_workload(root):
    """Return each fixture slot's transcript lines in turn order."""
    directory = os.open(root, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
    try:
        messages, slots = load_manifest(directory)
        for name in PROJECT_DIRECTORIES:
            if not stat.S_ISDIR(os.stat(name, dir_fd=directory, follow_symlinks=False).st_mode):
                raise ValueError(f"{name} must be a fixture directory")
        for name in PROJECT_FILES:
            if not stat.S_ISREG(os.stat(name, dir_fd=directory, follow_symlinks=False).st_mode):
                raise ValueError(f"{name} must be a regular fixture file")

        workload = {slot: [] for slot in slots}
        with open_fixture(directory, TRANSCRIPT) as stream:
            for turn in range(messages // 2):
                slot = slots[turn % len(slots)]
                prompt = read_message(stream, 2 * turn + 1, "user", slot)
                response = read_message(stream, 2 * turn + 2, "assistant", slot)
                workload[slot].extend((prompt, response))
            if stream.read(1):
                raise ValueError(f"{TRANSCRIPT}: message count exceeds manifest total {messages}")
        return workload
    finally:
        os.close(directory)


def summarize(samples):
    """Return the median and the nearest-rank 95th percentile."""
    ordered = sorted(samples)
    return {"median": median(ordered), "p95": ordered[math.ceil(0.95 * len(ordered)) - 1]}


def run_worker(slot, payload, expected_messages, timeout):
    start = monotonic()
    try:
        # subprocess.run kills and reaps the child if the communication deadline expires.
        result = subprocess.run(
            [sys.executable, "-I", "-S", "-c", FAKE_PROVIDER_CODE],
            input=payload, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
            timeout=timeout, check=True,
        )
    except subprocess.TimeoutExpired as error:
        raise RuntimeError(f"{slot}: fake-provider subprocess timed out after {timeout:g}s") from error
    except subprocess.CalledProcessError as error:
        raise RuntimeError(f"{slot}: fake-provider subprocess exit status {error.returncode}") from error
    except OSError as error:
        raise RuntimeError(f"{slot}: could not start fake-provider subprocess: {error}") from error
    elapsed = monotonic() - start
    try:
        metrics = json.loads(result.stdout)
        messages = metrics["messages"]
        cpu_seconds = metrics["cpu_seconds"]
        peak_rss_bytes = metrics["peak_rss_bytes"]
        if (type(messages) is not int or type(cpu_seconds) not in (int, float)
                or not math.isfinite(cpu_seconds) or cpu_seconds < 0
                or type(peak_rss_bytes) is not int or peak_rss_bytes <= 0):
            raise ValueError("invalid resource measurements")
    except (KeyError, TypeError, ValueError) as error:
        raise RuntimeError(f"{slot}: fake-provider subprocess returned invalid metrics") from error
    if messages != expected_messages:
        raise RuntimeError(f"{slot}: fake-provider subprocess reported {messages} messages, expected {expected_messages}")
    return {
        "slot": slot,
        "messages": messages,
        "latency_seconds": elapsed,
        "cpu_seconds": cpu_seconds,
        "peak_rss_bytes": peak_rss_bytes,
    }


def benchmark_environment():
    system = platform.system()
    environment = {
        "system": system,
        "system_release": platform.mac_ver()[0] or platform.release(),
        "machine": platform.machine(),
        "logical_cpus": os.cpu_count(),
        "python": platform.python_version(),
    }
    if system == "Darwin":
        def sysctl(name):
            return subprocess.check_output(["/usr/sbin/sysctl", "-n", name], text=True, timeout=2).strip()

        environment.update(
            hardware_model=sysctl("hw.model"),
            cpu_model=sysctl("machdep.cpu.brand_string"),
            physical_memory_bytes=int(sysctl("hw.memsize")),
        )
    return environment


def measure_workload(workload, repetitions, worker_timeout):
    environment = benchmark_environment()
    payloads = [(slot, b"".join(lines), len(lines)) for slot, lines in workload.items()]
    workload_digest = sha256()
    for slot, payload, _ in payloads:
        workload_digest.update(slot.encode("ascii"))
        workload_digest.update(len(payload).to_bytes(8, "big"))
        workload_digest.update(payload)
    runs = []
    for _ in range(repetitions):
        start = monotonic()
        with ThreadPoolExecutor(max_workers=len(payloads)) as pool:
            workers = [pool.submit(run_worker, *payload, worker_timeout) for payload in payloads]
            results = [worker.result() for worker in workers]
        runs.append({"wall_seconds": monotonic() - start, "workers": results})
    return {
        "schema_version": 1,
        "measurement": "fake-provider subprocess",
        "environment": environment,
        "workload_sha256": workload_digest.hexdigest(),
        "messages": sum(count for _, _, count in payloads),
        "agents": len(payloads),
        "repetitions": repetitions,
        "worker_timeout_seconds": worker_timeout,
        "runs": runs,
        "summary": {
            "wall_seconds": summarize(run["wall_seconds"] for run in runs),
            "worker_latency_seconds": summarize(
                worker["latency_seconds"] for run in runs for worker in run["workers"]
            ),
            "worker_cpu_seconds": summarize(
                worker["cpu_seconds"] for run in runs for worker in run["workers"]
            ),
            "worker_peak_rss_bytes": summarize(
                worker["peak_rss_bytes"] for run in runs for worker in run["workers"]
            ),
        },
    }


def compare_wall_p95(current, baseline, tolerance_percent):
    """Compare the same fixture and runtime configuration with an explicit tolerance."""
    if not isinstance(baseline, dict):
        raise ValueError("baseline must be a benchmark result object")
    if not math.isfinite(tolerance_percent) or tolerance_percent < 0:
        raise ValueError("wall p95 tolerance must be finite and nonnegative")
    fields = ("schema_version", "measurement", "messages", "agents", "repetitions",
              "worker_timeout_seconds", "environment", "workload_sha256")
    for field in fields:
        if current.get(field) != baseline.get(field):
            raise ValueError(f"baseline {field} does not match the current run")
    try:
        reference = baseline["summary"]["wall_seconds"]["p95"]
        observed = current["summary"]["wall_seconds"]["p95"]
        if any(type(value) not in (int, float) or not math.isfinite(value) or value <= 0
               for value in (reference, observed)):
            raise ValueError("wall-time p95 must be finite and positive")
    except (KeyError, TypeError) as error:
        raise ValueError("baseline is missing a valid wall-time p95") from error
    maximum = reference * (1 + tolerance_percent / 100)
    if not math.isfinite(maximum):
        raise ValueError("wall-time p95 tolerance exceeds the representable range")
    return {
        "passed": observed <= maximum,
        "baseline_seconds": reference,
        "maximum_seconds": maximum,
        "observed_seconds": observed,
        "tolerance_percent": tolerance_percent,
    }


def main():
    parser = argparse.ArgumentParser(description="Measure local fake-provider subprocesses with a Swift fixture.")
    parser.add_argument("--workload", required=True, type=Path, help="generated workload directory")
    parser.add_argument("--repetitions", type=int, default=3, help="number of runs (default: 3)")
    parser.add_argument("--worker-timeout", type=float, default=10.0, help="seconds per worker (default: 10)")
    parser.add_argument("--baseline", type=Path, help="prior JSON result with matching inputs")
    parser.add_argument("--wall-p95-tolerance-percent", type=float, help="allowed wall-time p95 increase over baseline")
    args = parser.parse_args()
    if (args.baseline is None) != (args.wall_p95_tolerance_percent is None):
        parser.error("--baseline requires --wall-p95-tolerance-percent and vice versa")
    if args.repetitions <= 0:
        parser.error("--repetitions must be a positive integer")
    if not math.isfinite(args.worker_timeout) or args.worker_timeout <= 0:
        parser.error("--worker-timeout must be a finite positive number of seconds")
    try:
        workload = load_workload(args.workload)
        report = measure_workload(workload, args.repetitions, args.worker_timeout)
        if args.baseline is not None:
            with args.baseline.open(encoding="utf-8") as stream:
                baseline = json.load(stream)
            report["regression"] = compare_wall_p95(report, baseline, args.wall_p95_tolerance_percent)
    except (OSError, RuntimeError, ValueError, subprocess.SubprocessError) as error:
        parser.exit(1, f"{parser.prog}: {error}\n")
    print(json.dumps(report, indent=2))
    if report.get("regression", {}).get("passed") is False:
        parser.exit(1, f"{parser.prog}: wall-time p95 exceeded the baseline tolerance\n")


if __name__ == "__main__":
    main()
