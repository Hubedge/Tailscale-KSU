#!/usr/bin/env python3
import argparse
import hashlib
import re
import sys
import zipfile
from pathlib import Path

from binary_dependencies import ARCHITECTURES
from package_layout import (
    REQUIRED_COMMON,
    is_executable_path,
    is_text_path,
    parse_module_prop,
    validate_path,
)

MANIFEST = "files/manifest.sha256"
SHA256_LINE = re.compile(r"^([0-9a-f]{64})  ([^\r\n]+)$")


def parse_args() -> argparse.Namespace:
    parser = argparse.ArgumentParser(description="Verify a Tailscale for KSU module ZIP")
    parser.add_argument("--zip", dest="archive", required=True, type=Path)
    parser.add_argument("--arch", required=True, choices=("all", *ARCHITECTURES))
    return parser.parse_args()


def validate_entries(infos: list[zipfile.ZipInfo], architectures: tuple[str, ...]) -> None:
    if len(infos) > 20_000 or sum(info.file_size for info in infos) > 512 * 1024 * 1024:
        raise ValueError("ZIP exceeds entry or uncompressed size limits")
    if any(info.file_size > max(info.compress_size, 1) * 200 for info in infos):
        raise ValueError("ZIP exceeds compression ratio limit")
    names: set[str] = set()
    for info in infos:
        name = info.filename
        validate_path(info.orig_filename.removesuffix("/"))
        if name in names:
            raise ValueError(f"duplicate ZIP entry: {name}")
        names.add(name)
        mode = info.external_attr >> 16
        if mode & 0o170000 == 0o120000:
            raise ValueError(f"symbolic link is not allowed: {name}")
        if not info.is_dir() and is_executable_path(name) and not mode & 0o111:
            raise ValueError(f"entry is not executable: {name}")

    if missing := (REQUIRED_COMMON | {MANIFEST, "files/VERSION.txt"}) - names:
        raise ValueError(f"missing required entry: {min(missing)}")
    for arch in ARCHITECTURES:
        binaries = {f"files/tailscale-{arch}", f"files/tailscaled-{arch}"}
        bundle = f"files/bundle-{arch}.sha256"
        if arch in architectures:
            if not binaries <= names:
                raise ValueError(f"missing architecture payload: {arch}")
            if bundle not in names:
                raise ValueError(f"missing installed bundle manifest: {arch}")
        elif names & (binaries | {bundle, f"files/hev-socks5-tunnel-linux-{arch}"}):
            raise ValueError(f"unexpected architecture payload: {arch}")


def entry_digest(archive: zipfile.ZipFile, info: zipfile.ZipInfo) -> str:
    if is_text_path(info.filename):
        data = archive.read(info)
        if b"\r\n" in data:
            raise ValueError(f"CRLF text file: {info.filename}")
        if info.filename == "module.prop":
            parse_module_prop(data)
        return hashlib.sha256(data).hexdigest()

    with archive.open(info) as stream:
        return hashlib.file_digest(stream, "sha256").hexdigest()


def validate_manifest(content: bytes, digests: dict[str, str]) -> None:
    try:
        lines = content.decode("ascii").splitlines()
    except UnicodeDecodeError as error:
        raise ValueError(f"invalid SHA-256 manifest encoding: {error}") from error
    hashes: dict[str, str] = {}
    for line in lines:
        match = SHA256_LINE.fullmatch(line)
        if not match:
            raise ValueError(f"invalid SHA-256 manifest line: {line}")
        digest, name = match.groups()
        validate_path(name)
        if name in hashes:
            raise ValueError(f"duplicate SHA-256 manifest entry: {name}")
        hashes[name] = digest

    payloads = {name for name in digests if name.startswith("files/")}
    if missing := payloads - hashes.keys():
        raise ValueError(f"missing SHA-256 manifest entry: {min(missing)}")
    if extra := hashes.keys() - payloads:
        raise ValueError(f"unknown SHA-256 manifest entry: {min(extra)}")
    for name in sorted(payloads):
        if digests[name] != hashes[name]:
            raise ValueError(f"SHA-256 mismatch: {name}")


def validate_bundle(digests: dict[str, str], arch: str) -> None:
    # Reconstruct the installed layout from measured ZIP contents, never from manifest claims.
    installed = {
        path: digest
        for path, digest in digests.items()
        if not path.startswith(("META-INF/", "files/")) and path != "customize.sh"
    }
    installed["engine-version"] = digests["files/VERSION.txt"]
    installed["bin/tailscale"] = digests[f"files/tailscale-{arch}"]
    installed["bin/tailscaled"] = digests[f"files/tailscaled-{arch}"]
    helper = f"files/hev-socks5-tunnel-linux-{arch}"
    if helper in digests:
        installed["bin/hev-socks5-tunnel"] = digests[helper]
    expected = "".join(f"{installed[path]}  {path}\n" for path in sorted(installed))
    if hashlib.sha256(expected.encode("ascii")).hexdigest() != digests[f"files/bundle-{arch}.sha256"]:
        raise ValueError(f"installed bundle manifest mismatch: {arch}")


def verify(archive_path: Path, arch: str) -> None:
    if archive_path.stat().st_size > 100 * 1024 * 1024:
        raise ValueError("ZIP exceeds 100 MiB")
    architectures = ARCHITECTURES if arch == "all" else (arch,)
    with zipfile.ZipFile(archive_path) as archive:
        infos = archive.infolist()
        validate_entries(infos, architectures)
        digests = {
            info.filename: entry_digest(archive, info)
            for info in infos if not info.is_dir() and info.filename != MANIFEST
        }
        validate_manifest(archive.read(MANIFEST), digests)
        for selected in architectures:
            validate_bundle(digests, selected)


def main() -> int:
    args = parse_args()
    try:
        verify(args.archive, args.arch)
    except (OSError, ValueError, zipfile.BadZipFile) as error:
        print(f"ERROR: {error}", file=sys.stderr)
        return 1
    print(f"OK: {args.archive} ({args.arch})")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
