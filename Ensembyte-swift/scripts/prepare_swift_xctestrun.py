#!/usr/bin/env python3
"""[INPUT]: Accepts a generated test plan, a fresh test home, and the resolved fixture Git.
[OUTPUT]: Writes a test plan that isolates the app host and test subprocesses.
[POS]: Runs between Swift build-for-testing and test-without-building.
[PROTOCOL]: Update this header on change, then check AGENTS.md
"""

import argparse
import os
import plistlib
from pathlib import Path


def prepare(source: Path, output: Path, home: Path, git_executable=None) -> None:
    with source.open("rb") as stream:
        plan = plistlib.load(stream)
    if not isinstance(plan, dict):
        raise ValueError("Xcode test plan must be a dictionary")
    if output.exists():
        raise FileExistsError("the requested XCTest plan output already exists")
    configurations = plan.get("TestConfigurations")
    if configurations is None:
        targets = [target for name, target in plan.items() if not name.startswith("__")]
    else:
        targets = [
            target
            for configuration in configurations
            for target in configuration["TestTargets"]
        ]
    if not targets:
        raise ValueError("Xcode test plan has no test targets")

    home = home.resolve()
    environment = {
        "HOME": str(home),
        "CFFIXED_USER_HOME": str(home),
        "ZDOTDIR": str(home),
        "XDG_CONFIG_HOME": str(home / ".config"),
        "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
        "ENSEMBYTE_UNIT_TEST_HOST": "1",
    }
    if git_executable is not None:
        if not git_executable.is_absolute() or not git_executable.is_file() or not os.access(git_executable, os.X_OK):
            raise ValueError("the fixture Git executable must be an absolute executable file")
        environment["ENSEMBYTE_TEST_GIT_EXECUTABLE"] = str(git_executable.resolve(strict=True))

    for target in targets:
        target.setdefault("EnvironmentVariables", {}).update(environment)
        if "TestingEnvironmentVariables" in target:
            target["TestingEnvironmentVariables"].update(environment)

    home.mkdir(mode=0o700)
    with output.open("xb") as stream:
        plistlib.dump(plan, stream)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("source", type=Path)
    parser.add_argument("output", type=Path)
    parser.add_argument("home", type=Path)
    parser.add_argument("--git-executable", type=Path)
    args = parser.parse_args()
    try:
        prepare(args.source, args.output, args.home, args.git_executable)
    except (OSError, ValueError, TypeError, KeyError, plistlib.InvalidFileException) as error:
        parser.exit(1, f"Cannot prepare Swift tests: {error}\n")
