"""File and metadata requirements shared by the module builder and ZIP verifier."""

import re
from pathlib import PurePosixPath

ROOT_FILES = {
    "module.prop", "control.sh", "tailscale.sh", "customize.sh", "service.sh",
    "action.sh", "uninstall.sh", "skip_mount", "LICENSE", "NOTICE",
    "THIRD_PARTY_LICENSES.txt",
    "scripts/bundle-lib.sh", "scripts/runtime-control.sh", "scripts/install-runtime.sh",
    "scripts/activate-runtime.sh", "scripts/hot-finalize.sh", "scripts/service-entry.sh",
}
UPDATE_BINARY = "META-INF/com/google/android/update-binary"
UPDATER_SCRIPT = "META-INF/com/google/android/updater-script"
REQUIRED_COMMON = ROOT_FILES | {
    UPDATE_BINARY, UPDATER_SCRIPT,
    "webroot/index.html", "webroot/assets/app.js", "webroot/assets/index.css",
    "webroot/licenses/Apache-2.0.txt", "webroot/licenses/Lucide.txt",
    "tailscale/config/module.conf", "tailscale/config/hev-socks5-tunnel.yaml",
    "tailscale/scripts/common.sh",
    "tailscale/scripts/engine-lib.sh",
    "tailscale/scripts/engine-update.sh",
    "tailscale/scripts/json.awk",
    "tailscale/scripts/log-filter.awk",
    "tailscale/scripts/process-args.awk",
    "tailscale/scripts/process-context.sh",
    "tailscale/scripts/tailscale-daemon",
    "tailscale/scripts/tailscale-inotify",
    "tailscale/scripts/tailscale-inotify-handler",
    "tailscale/scripts/tailscale-launch",
    "tailscale/scripts/tailscale-process",
    "tailscale/scripts/tailscale-service",
    "tailscale/scripts/tailscale-tunnel",
    "tailscale/scripts/tailscale-web",
}
TEXT_SUFFIXES = {
    ".conf", ".css", ".html", ".ini", ".js", ".json", ".md",
    ".prop", ".sh", ".ts", ".txt", ".yaml", ".yml",
}


def validate_path(name: str) -> None:
    # The installer reads one literal, space-delimited path per manifest line.
    if not re.fullmatch(r"[A-Za-z0-9_-][A-Za-z0-9_./-]*", name) or any(
        part in {"", ".", ".."} for part in name.split("/")
    ):
        raise ValueError(f"unsafe ZIP path: {name}")


def is_text_path(name: str) -> bool:
    return (
        PurePosixPath(name).suffix.lower() in TEXT_SUFFIXES
        or name.startswith("tailscale/scripts/")
        or name in {"LICENSE", "NOTICE", "skip_mount", UPDATE_BINARY, UPDATER_SCRIPT}
    )


def is_executable_path(name: str) -> bool:
    return (
        name == UPDATE_BINARY
        or (name.endswith(".sh") and (name in ROOT_FILES or name.startswith("scripts/")))
        or name.startswith((
            "tailscale/scripts/", "system/bin/", "files/tailscale-",
            "files/tailscaled-", "files/hev-socks5-tunnel-",
        ))
    )


def parse_module_prop(content: bytes) -> dict[str, str]:
    try:
        lines = content.decode("utf-8").splitlines()
    except UnicodeDecodeError as error:
        raise ValueError(f"module.prop is not UTF-8: {error}") from error
    properties: dict[str, str] = {}
    for line in lines:
        if not line or line.startswith("#"):
            continue
        key, sep, value = line.partition("=")
        if not sep:
            raise ValueError(f"invalid module.prop line: {line}")
        if key in properties:
            raise ValueError(f"duplicate module.prop field: {key}")
        properties[key] = value
    for key in ("id", "name", "version", "versionCode", "author", "description"):
        if not properties.get(key):
            raise ValueError(f"missing module.prop field: {key}")
    if properties["id"] != "tailscale-ksu":
        raise ValueError(f"unexpected module id: {properties['id']}")
    code = properties["versionCode"]
    if not re.fullmatch(r"[1-9][0-9]{0,9}", code) or int(code) > 2147483647:
        raise ValueError("invalid module versionCode")
    return properties
