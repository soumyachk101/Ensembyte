#!/usr/bin/env python3
# [INPUT]: Uses an explicit offline Ed25519 PEM key, an arm64 DMG, and optional embedded public pin.
# [OUTPUT]: Writes exact release manifest JSON and a raw detached signature without replacing files.
# [POS]: Runs on the offline signing machine after DMG packaging and before manual publication.
# [PROTOCOL]: Update this header on change, then check AGENTS.md
import argparse
import base64
import binascii
from contextlib import contextmanager
import hashlib
import hmac
import json
import os
from pathlib import Path
import re
import shutil
import stat
import subprocess
import sys
import tempfile
import time


MAX_ARTIFACT_BYTES = 2_000_000_000
MAX_KEY_BYTES = 16 * 1024
MAX_PIN_BYTES = 128
MAX_VALID_DAYS = 90
SIGNATURE_BYTES = 64
REPO_ROOT = Path(__file__).resolve().parents[2]
VERSION_PATTERN = re.compile(r"(?:0|[1-9][0-9]{0,18})(?:\.(?:0|[1-9][0-9]{0,18})){2}")
SPKI_ED25519_PREFIX = bytes.fromhex("302a300506032b6570032100")
OPENSSL_ENVIRONMENT = {"OPENSSL_CONF": os.devnull, "PATH": os.defpath}


class SigningError(Exception):
    """An operator-facing signing failure without key or subprocess output."""


@contextmanager
def open_regular_file(path, description):
    try:
        descriptor = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    except OSError as error:
        raise SigningError(f"Cannot open the {description} as a regular file.") from error
    try:
        information = os.fstat(descriptor)
        if not stat.S_ISREG(information.st_mode):
            raise SigningError(f"Cannot use a nonregular {description}.")
        reader = os.fdopen(descriptor, "rb")
    except (OSError, SigningError):
        os.close(descriptor)
        raise
    with reader:
        yield reader, information


def file_identity(information):
    return (
        information.st_dev, information.st_ino, information.st_size,
        information.st_mtime_ns, information.st_ctime_ns,
    )


def hash_image(path):
    digest = hashlib.sha256()
    with open_regular_file(path, "release image") as (reader, information):
        size = information.st_size
        if not 0 < size <= MAX_ARTIFACT_BYTES:
            raise SigningError(f"The release image must contain 1 to {MAX_ARTIFACT_BYTES:,} bytes.")
        remaining = size
        while remaining:
            chunk = reader.read(min(remaining, 256 * 1024))
            if not chunk:
                raise SigningError("The release image changed while it was being read.")
            digest.update(chunk)
            remaining -= len(chunk)
        if reader.read(1) or file_identity(os.fstat(reader.fileno())) != file_identity(information):
            raise SigningError("The release image changed while it was being read.")
    return size, digest.hexdigest(), file_identity(information)


def validate_inputs(options):
    version = options.version
    if not VERSION_PATTERN.fullmatch(version) or any(int(part) > sys.maxsize for part in version.split(".")):
        raise SigningError("Use a stable three-component version, such as 2.3.4.")
    if options.artifact.name not in {f"Ensembyte-{version}.dmg", f"Ensembyte-{version}-arm64.dmg"}:
        raise SigningError("The arm64 image filename must match the requested release version.")
    if not 1 <= options.valid_days <= MAX_VALID_DAYS:
        raise SigningError(f"Select a validity period between 1 and {MAX_VALID_DAYS} days.")
    if not options.private_key.is_absolute():
        raise SigningError("Supply an absolute path to the offline private key.")
    if options.private_key.resolve().is_relative_to(REPO_ROOT):
        raise SigningError("The offline private key must be stored outside the repository.")
    output = options.output_directory.lstat()
    if not stat.S_ISDIR(output.st_mode) or output.st_uid != os.geteuid() or output.st_mode & 0o022:
        raise SigningError("Use an existing output directory writable only by its owner.")


def openssl_executable(explicit):
    candidates = [explicit] if explicit else [
        shutil.which("openssl"),
        "/opt/homebrew/opt/openssl@3/bin/openssl",
        "/usr/local/opt/openssl@3/bin/openssl",
    ]
    for candidate in candidates:
        if not candidate:
            continue
        path = Path(candidate)
        if not path.is_absolute() or not path.is_file() or not os.access(path, os.X_OK):
            continue
        try:
            version = subprocess.run(
                [str(path), "version"], stdin=subprocess.DEVNULL, capture_output=True,
                check=True, timeout=5, env=OPENSSL_ENVIRONMENT,
            )
        except (OSError, subprocess.SubprocessError):
            continue
        if version.stdout.startswith(b"OpenSSL 3."):
            return str(path)
    raise SigningError("OpenSSL 3 is required. Supply its absolute executable path with --openssl.")


def run_openssl(openssl, *arguments, key=None):
    descriptors = ()
    if key is not None:
        descriptor = key.fileno()
        os.lseek(descriptor, 0, os.SEEK_SET)
        descriptors = (descriptor,)
    try:
        result = subprocess.run(
            [openssl, *map(str, arguments)], stdin=subprocess.DEVNULL, capture_output=True,
            check=True, timeout=15, pass_fds=descriptors, env=OPENSSL_ENVIRONMENT,
        )
    except (OSError, subprocess.SubprocessError) as error:
        raise SigningError("OpenSSL could not use this Ed25519 key or verify its signature.") from error
    return result.stdout


def validate_public_pin(path, public_key):
    with open_regular_file(path, "public key pin") as (reader, information):
        if not 0 < information.st_size <= MAX_PIN_BYTES:
            raise SigningError("The public key pin must contain one base64-encoded Ed25519 key.")
        text = reader.read(MAX_PIN_BYTES + 1).strip()
    try:
        pinned = base64.b64decode(text, validate=True)
    except (binascii.Error, ValueError) as error:
        raise SigningError("The public key pin must contain one base64-encoded Ed25519 key.") from error
    if not hmac.compare_digest(pinned, public_key):
        raise SigningError("The signing key does not match the pinned public key.")


def sign_manifest(openssl, private_key, public_pin, manifest, signature):
    with open_regular_file(private_key, "private key") as (key, information):
        if information.st_uid != os.geteuid() or information.st_mode & 0o077:
            raise SigningError("The offline private key must be readable only by its owner.")
        if not 0 < information.st_size <= MAX_KEY_BYTES:
            raise SigningError("The offline private key must be a small Ed25519 PEM file.")
        key_reference = f"/dev/fd/{key.fileno()}"
        public_der = run_openssl(openssl, "pkey", "-in", key_reference, "-pubout", "-outform", "DER", key=key)
        if not public_der.startswith(SPKI_ED25519_PREFIX) or len(public_der) != len(SPKI_ED25519_PREFIX) + 32:
            raise SigningError("The selected private key is not an Ed25519 signing key.")
        if public_pin is not None:
            validate_public_pin(public_pin, public_der[len(SPKI_ED25519_PREFIX):])
        run_openssl(
            openssl, "pkeyutl", "-sign", "-rawin", "-inkey", key_reference,
            "-in", manifest, "-out", signature, key=key,
        )
    if signature.stat().st_size != SIGNATURE_BYTES:
        raise SigningError("OpenSSL did not create a 64-byte Ed25519 signature.")
    public_file = manifest.parent / "verification-key.der"
    public_file.write_bytes(public_der)
    run_openssl(
        openssl, "pkeyutl", "-verify", "-pubin", "-keyform", "DER", "-inkey", public_file,
        "-rawin", "-in", manifest, "-sigfile", signature,
    )


def install_sidecars(sources, destinations):
    created = []
    try:
        for source, destination in zip(sources, destinations):
            # A hard link never replaces a destination, including a dangling symlink.
            os.link(source, destination, follow_symlinks=False)
            created.append((source, destination))
    except OSError as error:
        for source, destination in created:
            try:
                if os.path.samestat(source.stat(), destination.lstat()):
                    destination.unlink()
            except OSError:
                continue
        raise SigningError("Could not write both sidecars without replacing files.") from error


def sign(options):
    validate_inputs(options)
    name = options.artifact.name
    names = (name + ".manifest.json", name + ".manifest.sig")
    destinations = tuple(options.output_directory / entry for entry in names)
    if any(os.path.lexists(path) for path in destinations):
        raise SigningError("An output sidecar already exists. Use a different output directory.")

    openssl = openssl_executable(options.openssl)
    size, digest, identity = hash_image(options.artifact)
    issued = int(time.time())
    fields = {
        "schemaVersion": 1,
        "version": options.version,
        "platform": "macos",
        "architecture": "arm64",
        "artifactName": name,
        "byteLength": size,
        "sha256": digest,
        "issuedAt": issued,
        "expiresAt": issued + options.valid_days * 24 * 60 * 60,
    }
    payload = json.dumps(fields, sort_keys=True, separators=(",", ":")).encode("ascii") + b"\n"
    with tempfile.TemporaryDirectory(prefix=".swift-release-", dir=options.output_directory) as scratch:
        manifest, signature = (Path(scratch) / entry for entry in names)
        manifest.write_bytes(payload)
        sign_manifest(openssl, options.private_key, options.public_key_pin, manifest, signature)
        if file_identity(options.artifact.lstat()) != identity:
            raise SigningError("The release image changed while the manifest was being signed.")
        install_sidecars((manifest, signature), destinations)
    return name


def main():
    parser = argparse.ArgumentParser(description="Sign a macOS release manifest on the offline signing machine.")
    parser.add_argument("--artifact", required=True, type=Path, help="Final versioned arm64 release DMG")
    parser.add_argument("--version", required=True, help="Stable release version, such as 2.3.4")
    parser.add_argument("--private-key", required=True, type=Path, help="Absolute offline Ed25519 PEM key path")
    parser.add_argument("--output-directory", required=True, type=Path, help="Existing directory for new sidecars")
    parser.add_argument("--public-key-pin", type=Path, help="Optional base64 public key published in the Swift app")
    parser.add_argument("--valid-days", type=int, default=30, help="Validity window, from 1 to 90 days")
    parser.add_argument("--openssl", help="Absolute OpenSSL 3 executable path")
    options = parser.parse_args()
    os.umask(0o077)
    try:
        name = sign(options)
    except SigningError as error:
        print(f"Release signing failed: {error}", file=sys.stderr)
        return 1
    except (OSError, RuntimeError):
        print("Release signing failed: an input or output path could not be accessed safely.", file=sys.stderr)
        return 1
    print(f"Created detached release metadata for {name}.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
