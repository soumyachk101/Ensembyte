# [INPUT]: Scans Swift source, its Git index, or a macOS app bundle.
# [OUTPUT]: Reports credential indicators and scan failures without printing paths or matches.
# [POS]: Guards DMG packaging before the app is signed or copied into the disk image.
# [PROTOCOL]: Update this header on change, then check AGENTS.md
import argparse
import os
from pathlib import Path
import re
import stat
import subprocess
import sys


CHUNK_SIZE = 64 * 1024
OVERLAP_SIZE = 128
FORBIDDEN_NAME = "githubappprivatekey.pem"
INDICATORS = re.compile(
    rb"-----BEGIN [A-Z0-9 ]{0,32}PRIVATE KEY-----(?:\r?\n|\\(?:r\\)?n)[A-Za-z0-9+/]{20}"
    rb"|(?<![A-Za-z0-9_])(?:gh[pousr]_[A-Za-z0-9]{36}|github_pat_[A-Za-z0-9_]{32})"
)


def contains_credential(path):
    # Keep enough of the previous chunk to recognize an indicator split across reads.
    previous = b""
    with path.open("rb") as stream:
        while chunk := stream.read(CHUNK_SIZE):
            window = previous + chunk
            if INDICATORS.search(window):
                return True
            previous = window[-OVERLAP_SIZE:]
    return False


def raise_walk_error(error):
    raise error


def scan(path):
    root = path.resolve(strict=True)
    if not root.is_dir():
        raise ValueError
    matches = 0
    for directory, directories, files in os.walk(root, onerror=raise_walk_error):
        for name in directories + files:
            entry = Path(directory) / name
            mode = entry.lstat().st_mode
            if stat.S_ISLNK(mode):
                if not entry.resolve(strict=True).is_relative_to(root):
                    raise ValueError
            elif not (stat.S_ISREG(mode) or stat.S_ISDIR(mode)):
                raise ValueError
            if name.casefold() == FORBIDDEN_NAME or (stat.S_ISREG(mode) and contains_credential(entry)):
                matches += 1
    return matches


def index_contains_forbidden_resource(source, git):
    if not git.is_absolute() or not git.is_file() or not os.access(git, os.X_OK):
        raise ValueError("Git must be an absolute executable file")
    root = source.resolve(strict=True)
    pathspec = f":(icase,literal){root.name}/Resources/{FORBIDDEN_NAME}"
    result = subprocess.run(
        [str(git), "-c", "core.fsmonitor=false", "ls-files", "--error-unmatch", "--", pathspec],
        cwd=root.parent,
        env={
            "PATH": os.defpath,
            "GIT_CONFIG_NOSYSTEM": "1",
            "GIT_CONFIG_GLOBAL": os.devnull,
            "GIT_OPTIONAL_LOCKS": "0",
            "GIT_TERMINAL_PROMPT": "0",
        },
        stdin=subprocess.DEVNULL,
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
        check=False,
        timeout=15,
    )
    if result.returncode not in (0, 1):
        raise ValueError("could not read the Git index")
    return result.returncode == 0


def main():
    parser = argparse.ArgumentParser(description="Check Swift source or an app bundle for credentials.")
    parser.add_argument("--source", type=Path, help="Swift application source directory")
    parser.add_argument("--bundle", type=Path, help="Built macOS app bundle")
    parser.add_argument("--git-index", type=Path, help="Check the source index with this resolved Git executable")
    options = parser.parse_args()
    if options.git_index is not None and options.source is None:
        parser.error("--git-index requires --source")
    if options.source is None and options.bundle is None:
        parser.error("provide --source or --bundle")

    status = 0
    for label, path in (("source", options.source), ("app bundle", options.bundle)):
        if path is None:
            continue
        try:
            if label == "app bundle" and (path.suffix != ".app" or not (path / "Contents").is_dir()):
                raise ValueError
            matches = scan(path)
        except (OSError, RuntimeError, ValueError):
            print(f"credential scan: could not scan {label}", file=sys.stderr)
            status = 2
            continue
        if matches:
            print(f"credential scan: {label} has {matches} file(s) with credential indicators", file=sys.stderr)
            status = max(status, 1)
    if options.git_index is not None:
        try:
            indexed = index_contains_forbidden_resource(options.source, options.git_index)
        except (OSError, RuntimeError, ValueError, subprocess.TimeoutExpired):
            print("credential scan: could not scan Git index", file=sys.stderr)
            status = 2
        else:
            if indexed:
                print("credential scan: Git index includes a forbidden resource", file=sys.stderr)
                status = max(status, 1)
    return status


if __name__ == "__main__":
    sys.exit(main())
