"""[INPUT]: Uses the locked SwiftPM dependency and a disposable CI approval path.
[OUTPUT]: Records approval for the reviewed SwiftTerm build tool plugin.
[POS]: Shares explicit plugin trust between the Swift build and CodeQL workflows.
[PROTOCOL]: Update this header on change, then check AGENTS.md
"""

import argparse
import json
from pathlib import Path
import tempfile


REVIEWED_REVISION = "5d14406844143538cd8f8851d2d8a67c1fe443e5"
REVIEWED_URL = "https://github.com/migueldeicaza/SwiftTerm"


def write_approval(lockfile: Path, approval: Path) -> None:
    pins = json.loads(lockfile.read_text())["pins"]
    matches = [pin for pin in pins if pin["identity"] == "swiftterm"]
    if (
        len(matches) != 1
        or matches[0].get("location") != REVIEWED_URL
        or matches[0].get("state", {}).get("revision") != REVIEWED_REVISION
    ):
        raise ValueError("the lockfile must contain the reviewed SwiftTerm pin")

    approval.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.NamedTemporaryFile(mode="w", dir=approval.parent, delete=False) as temporary:
        pending = Path(temporary.name)
        try:
            json.dump(
                [{
                    "fingerprint": REVIEWED_REVISION,
                    "packageIdentity": "swiftterm",
                    "targetName": "SwiftTermBuildInfoPlugin",
                }],
                temporary,
            )
            temporary.flush()
            pending.replace(approval)
        finally:
            pending.unlink(missing_ok=True)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("lockfile", type=Path)
    parser.add_argument("approval", type=Path)
    args = parser.parse_args()
    try:
        write_approval(args.lockfile, args.approval)
    except (OSError, ValueError, KeyError, TypeError, AttributeError) as error:
        parser.exit(1, f"Cannot approve the SwiftTerm build plugin: {error}\n")
