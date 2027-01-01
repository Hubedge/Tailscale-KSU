import json
import shutil
import socket

import pytest

from tests.runtime.harness import ROOT
from tests.support import replace_once


@pytest.mark.parametrize("reply", [None, "", "bad"], ids=["timeout", "empty", "invalid"])
def test_inconclusive_android_detection_blocks_native_start(runtime, reply):
    (runtime.root / "android-runtime").touch()
    if reply is None:
        (runtime.root / "sdk-query-failed").touch()
    else:
        (runtime.root / "sdk-reply").write_text(reply)
    result = runtime.run_command("start")
    assert result.returncode != 0
    assert "Android" in result.stderr
    assert not (runtime.root / "starts").exists()


def test_android_system_tool_keeps_netfilter_protection_when_sdk_query_fails(runtime):
    replace_once(runtime.scripts / "common.sh", "/system/bin/getprop", '"$BUNDLE_DIR/bin/getprop"')
    (runtime.root / "sdk-query-failed").touch()
    runtime.start()
    modes = (runtime.root / "daemon-modes").read_text().splitlines()
    assert [json.loads(line) for line in modes] == [
        {"tun": "userspace-networking", "netfilter": 2},
        {"tun": "tailscale0", "netfilter": 0},
    ]
    assert json.loads((runtime.root / "daemon-environment.json").read_text())["bind"] == "true"


@pytest.fixture
def userspace(runtime):
    shutil.copy(ROOT / "tests/runtime/fake_runtime.py", runtime.bin / "hev-socks5-tunnel")
    (runtime.bin / "hev-socks5-tunnel").chmod(0o755)
    (runtime.root / "sdk-query-failed").touch()
    with socket.socket() as socks:
        socks.bind(("127.0.0.1", 0))
        socks.listen()
        runtime.set_config(
            f"MODE=userspace\nTUN_NAME=testtun\nSOCKS_LISTEN=127.0.0.1:{socks.getsockname()[1]}\n"
        )
        yield runtime


def assert_degraded(runtime, plane, diagnostic):
    status = runtime.status()
    assert status["components"]["daemon"] == "running"
    assert status["components"]["dataPlane"] == plane
    assert status["lifecycle"] == "degraded"
    assert diagnostic in {item["code"] for item in status["diagnostics"]}


def test_userspace_helper_can_start_before_login_but_requires_running_backend(userspace):
    userspace.env.pop("TS_DISABLE_FEATURE", None)
    userspace.write_status(backend="NeedsLogin", peers=False)
    userspace.start()
    disabled = (userspace.root / "daemon-disabled").read_text().strip()
    assert set(disabled.split(",")) == {"portlist", "tundevstats"}
    assert (userspace.state / "run/userspace-route").read_text() == "testtun\n"
    assert_degraded(userspace, "unknown", "login-required")
    userspace.write_status()
    assert userspace.status()["lifecycle"] == "running"
    userspace.write_status(backend="Stopped")
    assert_degraded(userspace, "unknown", "backend-stopped")


def test_userspace_health_requires_recorded_and_installed_route(userspace):
    userspace.start()
    marker = userspace.state / "run/userspace-route"
    assert userspace.status()["lifecycle"] == "running"
    marker.write_text("old-tun\n")
    assert_degraded(userspace, "unknown", "userspace-route-unowned")
    marker.unlink()
    assert_degraded(userspace, "unknown", "userspace-route-unowned")
    marker.write_text("testtun\n")
    routes = userspace.root / "routes"
    routes.write_text("")
    assert_degraded(userspace, "stopped", "userspace-route-missing")
    routes.write_text(
        "100.64.0.0/10 dev other metric 5\n"
        "100.64.0.0/10 dev testtun metric 50\n"
        "100.64.0.0/11 dev testtun metric 5\n"
    )
    assert_degraded(userspace, "stopped", "userspace-route-missing")
    routes.write_text("100.64.0.0/10 dev testtun scope link metric 5\n")
    assert userspace.status()["lifecycle"] == "running"
    (userspace.root / "route-query-failed").touch()
    assert_degraded(userspace, "unknown", "userspace-route-query")


def test_userspace_unresolved_helper_identity_is_unknown(userspace):
    userspace.start()
    record = userspace.state / "run/tunnel.pid"
    original = record.read_text()
    try:
        record.write_text(original.replace("hev-socks5-tunnel", "unknown-helper"))
        assert_degraded(userspace, "unknown", "userspace-not-ready")
    finally:
        record.write_text(original)


def test_native_route_query_failure_does_not_imply_missing_route(runtime):
    runtime.start()
    (runtime.root / "route-query-failed").touch()
    assert_degraded(runtime, "unknown", "native-route-query")


def test_native_route_inspection_distinguishes_unreadable_peers_from_no_peers(runtime):
    runtime.start()
    (runtime.root / "routes").write_text("100.100.1.2 dev foreign0\n")
    assert_degraded(runtime, "stopped", "native-route-missing")
    runtime.write_status(Peer={"peer": {"TailscaleIPs": "100.100.1.2"}})
    assert_degraded(runtime, "unknown", "native-peer-query")
    runtime.write_status(peers=False)
    assert runtime.status()["components"]["dataPlane"] == "running"
    runtime.write_status(Peer=None)
    assert runtime.status()["components"]["dataPlane"] == "running"
