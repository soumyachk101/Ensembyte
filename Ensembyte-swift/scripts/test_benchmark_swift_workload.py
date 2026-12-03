# [INPUT]: generate_workload and the CLI in benchmark_swift_workload.py
# [OUTPUT]: unittest cases for fixture contents and output validation
# [POS]: Tests the workload generator through its Python and command-line interfaces.
# [PROTOCOL]: Update this header on change, then check AGENTS.md

import json
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

from benchmark_swift_workload import generate_workload


class BenchmarkSwiftWorkloadTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name)

    def test_all_supported_message_and_agent_counts(self):
        for messages in (1_000, 10_000):
            for agents in (1, 4, 8):
                with self.subTest(messages=messages, agents=agents):
                    output = self.root / f"{messages}-{agents}"
                    manifest = generate_workload(
                        output, messages=messages, agents=agents, seed=42
                    )
                    self.assertEqual(
                        json.loads((output / "manifest.json").read_text()), manifest
                    )
                    self.assertEqual(manifest["schema_version"], 1)
                    self.assertEqual(manifest["seed"], 42)
                    self.assertEqual(manifest["messages"], messages)
                    self.assertEqual(manifest["agents"], agents)
                    self.assertEqual(manifest["transcript"], "transcript.jsonl")
                    slots = manifest["provider_slots"]
                    self.assertEqual(len(slots), agents)
                    self.assertEqual(len(set(slots)), agents)

                    with (output / manifest["transcript"]).open(encoding="utf-8") as transcript:
                        records = [json.loads(line) for line in transcript]
                    self.assertEqual(len(records), messages)
                    self.assertEqual(
                        [record["id"] for record in records],
                        [f"message-{index:05d}" for index in range(1, messages + 1)],
                    )
                    self.assertEqual(
                        [record["role"] for record in records],
                        ["user", "assistant"] * (messages // 2),
                    )
                    self.assertTrue(all(record["text"].strip() for record in records))
                    self.assertEqual(
                        [record["provider_slot"] for record in records[1::2]],
                        [slots[turn % agents] for turn in range(messages // 2)],
                    )

                    project = output / manifest["project"]
                    paths = {
                        path.relative_to(output).as_posix()
                        for path in project.rglob("*")
                        if path.is_file()
                    }
                    self.assertTrue(paths)
                    self.assertEqual(paths, set(manifest["project_files"]))
                    self.assertIn("project/Package.swift", paths)

    def test_same_seed_produces_identical_files_in_different_roots(self):
        originals = self.root / "original"
        copies = self.root / "copy"
        copies.mkdir()
        generate_workload(originals, messages=1_000, agents=4, seed=7)
        generate_workload(copies, messages=1_000, agents=4, seed=7)
        self.assertEqual(self.file_bytes(originals), self.file_bytes(copies))

    def test_seed_changes_transcript_and_sample_data(self):
        original = self.root / "original"
        other = self.root / "other"
        generate_workload(original, messages=1_000, agents=4, seed=7)
        generate_workload(other, messages=1_000, agents=4, seed=8)
        for relative in ("transcript.jsonl", "project/Fixtures/inventory.json"):
            with self.subTest(path=relative):
                self.assertNotEqual(
                    (original / relative).read_bytes(), (other / relative).read_bytes()
                )

    def test_invalid_counts_create_no_files(self):
        empty = self.root / "empty"
        empty.mkdir()
        missing = self.root / "missing"
        for messages, agents in ((999, 1), (10_001, 4), (1_000, 0), (1_000, 2),
                                 (1_000, 9), (1_000.0, 4), (1_000, True)):
            with self.subTest(messages=messages, agents=agents):
                for output in (empty, missing):
                    with self.assertRaises(ValueError):
                        generate_workload(output, messages=messages, agents=agents, seed=0)
                self.assertEqual(list(empty.iterdir()), [])
                self.assertFalse(missing.exists())

    def test_rejects_nonempty_directory_and_preserves_existing_files(self):
        original = self.root / ".existing"
        original.write_bytes(b"keep this")
        for messages, agents in ((1_000, 1), (999, 1)):
            with self.subTest(messages=messages):
                with self.assertRaises(ValueError):
                    generate_workload(self.root, messages=messages, agents=agents, seed=0)
                self.assertEqual(self.file_bytes(self.root), {".existing": b"keep this"})

    def test_rejects_symlink_to_empty_directory_and_dangling_symlink(self):
        empty = self.root / "empty"
        empty.mkdir()
        missing = self.root / "missing"
        for target in (empty, missing):
            with self.subTest(target=target):
                link = self.root / f"link-{target.name}"
                link.symlink_to(target, target_is_directory=True)
                with self.assertRaises(ValueError):
                    generate_workload(link, messages=1_000, agents=1, seed=0)
                self.assertEqual(link.readlink(), target)
        self.assertEqual(list(empty.iterdir()), [])
        self.assertFalse(missing.exists())

    def test_rejects_file_as_output(self):
        output = self.root / "output"
        output.write_bytes(b"keep this")
        with self.assertRaises(ValueError):
            generate_workload(output, messages=1_000, agents=1, seed=0)
        self.assertEqual(output.read_bytes(), b"keep this")

    def test_cli_generates_fixtures_and_reports_rejected_output(self):
        generator = Path(__file__).with_name("benchmark_swift_workload.py")
        output = self.root / "cli output"
        command = [
            sys.executable, str(generator), "--output", str(output),
            "--messages", "1000", "--agents", "8", "--seed", "-2",
        ]
        result = subprocess.run(command, capture_output=True, text=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        manifest = json.loads((output / "manifest.json").read_text(encoding="utf-8"))
        self.assertEqual(
            (manifest["messages"], manifest["agents"], manifest["seed"]), (1_000, 8, -2)
        )

        files = self.file_bytes(output)
        result = subprocess.run(command, capture_output=True, text=True)
        self.assertEqual(result.returncode, 2)
        self.assertIn("empty", result.stderr)
        self.assertEqual(self.file_bytes(output), files)

    @staticmethod
    def file_bytes(root):
        return {
            path.relative_to(root).as_posix(): path.read_bytes()
            for path in root.rglob("*")
            if path.is_file()
        }


if __name__ == "__main__":
    unittest.main()
