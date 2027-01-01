#!/usr/bin/env python3
import argparse
import hashlib
import sys
import tarfile
import zipfile
from pathlib import Path

from binary_dependencies import ARCHITECTURES, binary_payloads
from package_layout import (
    REQUIRED_COMMON,
    ROOT_FILES,
    is_executable_path,
    is_text_path,
    parse_module_prop,
    validate_path,
)

ZIP_TIMESTAMP = (1980, 1, 1, 0, 0, 0)


def parse_args() -> argparse.Namespace:
    parser = argparse.ArgumentParser(description="Build deterministic Tailscale for KSU ZIP files")
    parser.add_argument("--source", type=Path, default=Path(__file__).resolve().parents[1])
    parser.add_argument("--output", type=Path, default=Path("dist"))
    parser.add_argument("--cache-dir", type=Path, help="Download cache (default: SOURCE/.binary-cache)")
    parser.add_argument(
        "--offline", "--use-existing-binaries", action="store_true",
        help="Use only cached, checksum-verified dependencies; do not download",
    )
    return parser.parse_args()


def common_entries(source: Path) -> dict[str, bytes]:
    paths = [source / name for name in sorted(ROOT_FILES)]
    for directory in ("META-INF", "tailscale", "webroot"):
        root = source / directory
        if root.is_symlink():
            raise ValueError(f"symbolic link is not allowed: {root}")
        paths.extend(root.rglob("*"))

    entries = {}
    for path in paths:
        if path.is_symlink():
            raise ValueError(f"symbolic link is not allowed: {path}")
        if path.is_file():
            name = path.relative_to(source).as_posix()
            validate_path(name)
            data = path.read_bytes()
            entries[name] = data.replace(b"\r\n", b"\n") if is_text_path(name) else data
    if missing := REQUIRED_COMMON - entries.keys():
        raise FileNotFoundError(f"missing release file: {min(missing)}")
    return entries


def payload_entries(binaries: dict[str, bytes], architectures: tuple[str, ...]) -> dict[str, bytes]:
    names = ["files/VERSION.txt"]
    for arch in architectures:
        names.extend(
            (
                f"files/tailscale-{arch}",
                f"files/tailscaled-{arch}",
                f"files/hev-socks5-tunnel-linux-{arch}",
            )
        )
    return {name: binaries[name] for name in names}


def manifest(payloads: dict[str, bytes]) -> bytes:
    return "".join(
        f"{hashlib.sha256(payloads[name]).hexdigest()}  {name}\n"
        for name in sorted(payloads)
    ).encode("ascii")


def write_archive(path: Path, entries: dict[str, bytes]) -> None:
    with zipfile.ZipFile(path, "w", compression=zipfile.ZIP_DEFLATED, compresslevel=9) as archive:
        for name in sorted(entries):
            info = zipfile.ZipInfo(name, ZIP_TIMESTAMP)
            info.create_system = 3
            info.external_attr = (0o100755 if is_executable_path(name) else 0o100644) << 16
            info.compress_type = zipfile.ZIP_DEFLATED
            archive.writestr(info, entries[name], compresslevel=9)


def build(source: Path, output: Path, cache: Path | None = None, offline: bool = False) -> list[Path]:
    source = source.resolve()
    common = common_entries(source)
    version = parse_module_prop(common["module.prop"])["version"]
    binaries = binary_payloads(source, cache if cache is not None else source / ".binary-cache", offline)
    output.mkdir(parents=True, exist_ok=True)
    variants = (
        ("all", ARCHITECTURES, f"Tailscale-KSU-v{version}.zip"),
        ("arm", ("arm",), f"Tailscale-KSU-arm-v{version}.zip"),
        ("arm64", ("arm64",), f"Tailscale-KSU-arm64-v{version}.zip"),
    )
    results = []
    for _, architectures, filename in variants:
        payloads = payload_entries(binaries, architectures)
        for arch in architectures:
            installed = {name: data for name, data in common.items() if not name.startswith("META-INF/") and name != "customize.sh"}
            installed["engine-version"] = payloads["files/VERSION.txt"]
            installed["bin/tailscale"] = payloads[f"files/tailscale-{arch}"]
            installed["bin/tailscaled"] = payloads[f"files/tailscaled-{arch}"]
            installed["bin/hev-socks5-tunnel"] = payloads[f"files/hev-socks5-tunnel-linux-{arch}"]
            payloads[f"files/bundle-{arch}.sha256"] = manifest(installed)
        entries = {**common, **payloads, "files/manifest.sha256": manifest(payloads)}
        archive = output / filename
        write_archive(archive, entries)
        results.append(archive)
    return results


def main() -> int:
    args = parse_args()
    try:
        for archive in build(args.source, args.output, args.cache_dir, args.offline):
            digest = hashlib.sha256(archive.read_bytes()).hexdigest()
            print(f"{digest}  {archive}")
    except (OSError, ValueError, KeyError, tarfile.TarError) as error:
        print(f"ERROR: {error}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
