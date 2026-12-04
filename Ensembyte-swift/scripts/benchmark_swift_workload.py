# [INPUT]: Output path and workload counts from Python callers or CLI flags
# [OUTPUT]: generate_workload writes transcript.jsonl, project files, and manifest.json.
# [POS]: Creates synthetic inputs for the Swift benchmark harness.
# [PROTOCOL]: Update this header on change, then check AGENTS.md

import argparse
import json
from pathlib import Path
import random


MESSAGE_COUNTS = (1_000, 10_000)
AGENT_COUNTS = (1, 4, 8)

PACKAGE = """// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "BenchmarkInventory",
    products: [.library(name: "BenchmarkInventory", targets: ["BenchmarkInventory"])],
    targets: [.target(name: "BenchmarkInventory")]
)
"""

INVENTORY_SOURCE = """public struct InventoryItem: Codable, Sendable {
    public let id: String
    public let name: String
    public let units: Int
    public let reorderPoint: Int

    public var needsReorder: Bool {
        units < reorderPoint
    }
}
"""


def generate_workload(root: Path, *, messages: int, agents: int, seed: int) -> dict:
    """Write a seeded workload in root and return the versioned manifest."""
    if type(messages) is not int or messages not in MESSAGE_COUNTS:
        raise ValueError("messages must be 1000 or 10000")
    if type(agents) is not int or agents not in AGENT_COUNTS:
        raise ValueError("agents must be 1, 4, or 8")
    if type(seed) is not int:
        raise ValueError("seed must be an integer")
    if root.is_symlink():
        raise ValueError(f"output must not be a symlink: {root}")
    if root.exists() and (not root.is_dir() or any(root.iterdir())):
        raise ValueError(f"output must be an empty directory: {root}")

    randomizer = random.Random(seed)
    inventory = [
        {
            "id": f"fixture-{index:03d}",
            "name": f"Sample {name}",
            "units": randomizer.randrange(100),
            "reorderPoint": randomizer.randrange(10, 60),
        }
        for index, name in enumerate(
            ("Bracket", "Coupler", "Fastener", "Gasket", "Hinge", "Spacer"), start=1
        )
    ]
    project_files = {
        "project/Package.swift": PACKAGE,
        "project/README.md": (
            "# Benchmark Inventory\n\n"
            "Synthetic inventory records in `Fixtures/inventory.json` exercise the "
            "reorder rule in the `BenchmarkInventory` Swift library.\n"
        ),
        "project/Sources/BenchmarkInventory/Inventory.swift": INVENTORY_SOURCE,
        "project/Fixtures/inventory.json": json.dumps(inventory, indent=2) + "\n",
    }
    slots = [f"mock-{index:02d}" for index in range(1, agents + 1)]
    manifest = {
        "schema_version": 1,
        "seed": seed,
        "messages": messages,
        "agents": agents,
        "transcript": "transcript.jsonl",
        "project": "project",
        "project_files": list(project_files),
        "provider_slots": slots,
    }

    root.mkdir(parents=True, exist_ok=True)
    (root / manifest["project"]).mkdir()
    for relative_path, content in project_files.items():
        path = root / relative_path
        path.parent.mkdir(parents=True, exist_ok=True)
        with path.open("x", encoding="utf-8", newline="\n") as stream:
            stream.write(content)

    transcript = root / manifest["transcript"]
    with transcript.open("x", encoding="utf-8", newline="\n") as stream:
        for turn in range(messages // 2):
            item = inventory[randomizer.randrange(len(inventory))]
            units = item["units"]
            reorder_point = item["reorderPoint"]
            decision = "Reorder" if units < reorder_point else "Keep current stock"
            user = {
                "id": f"message-{turn * 2 + 1:05d}",
                "role": "user",
                "text": (
                    f"Review inventory item `{item['id']}` for audit {turn + 1}. "
                    "Use the sample inventory and the Swift reorder rule."
                ),
            }
            assistant = {
                "id": f"message-{turn * 2 + 2:05d}",
                "role": "assistant",
                "provider_slot": slots[turn % agents],
                "text": (
                    f"**{item['name']}**\n\n"
                    f"- Units: {units}\n"
                    f"- Reorder point: {reorder_point}\n\n"
                    f"```swift\nlet needsReorder = {units} < {reorder_point}\n```\n\n"
                    f"{decision}. Recorded for audit {turn + 1}."
                ),
            }
            for record in (user, assistant):
                stream.write(json.dumps(record) + "\n")

    with (root / "manifest.json").open("x", encoding="utf-8", newline="\n") as stream:
        stream.write(json.dumps(manifest, indent=2) + "\n")
    return manifest


def main() -> None:
    parser = argparse.ArgumentParser(description="Generate Swift benchmark fixtures.")
    parser.add_argument("--output", required=True, type=Path)
    parser.add_argument("--messages", required=True, type=int, choices=MESSAGE_COUNTS)
    parser.add_argument("--agents", required=True, type=int, choices=AGENT_COUNTS)
    parser.add_argument("--seed", required=True, type=int)
    args = parser.parse_args()
    try:
        generate_workload(args.output, messages=args.messages, agents=args.agents, seed=args.seed)
    except (ValueError, OSError) as error:
        parser.error(str(error))


if __name__ == "__main__":
    main()
