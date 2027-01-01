import socket

import pytest

from tests.runtime import mismatched_inode
from tests.support import replace_once


def test_unresolved_daemon_stays_unknown_after_failed_disable(runtime):
    runtime.start()
    with mismatched_inode(runtime, "tailscaled"):
        before = runtime.status()
        assert runtime.run_command("disable").returncode != 0
        after = runtime.status()
        assert before["lifecycle"] not in ("running", "stopped")
        assert after["lifecycle"] == "disabled"
        for status in (before, after):
            assert status["components"]["daemon"] == "unknown"
            assert status["components"]["dataPlane"] == "unknown"
            assert status["tailscale"] is None and status["prefs"] is None
            codes = {item["code"] for item in status["diagnostics"]}
            assert "daemon-ownership-unknown" in codes
            assert "daemon-stopped" not in codes


@pytest.mark.parametrize("name", ["web", "inotifyd"])
def test_unresolved_helper_ownership_degrades_running_runtime(runtime, name):
    runtime.start()
    with mismatched_inode(runtime, name):
        status = runtime.status()
        assert status["components"][name] == "unknown"
        assert status["components"]["daemon"] == "running"
        assert status["lifecycle"] == "degraded"
        assert f"{name}-ownership-unknown" in {item["code"] for item in status["diagnostics"]}


def test_web_status_does_not_follow_config_to_another_listener(runtime):
    runtime.start()
    with socket.socket() as other:
        other.bind(("127.0.0.1", 0))
        other.listen()
        runtime.set_config(runtime.config.replace(
            f"127.0.0.1:{runtime.port}", f"127.0.0.1:{other.getsockname()[1]}"))
        status = runtime.status()
        assert status["components"]["web"] == "unknown"
        assert status["lifecycle"] == "degraded"
        assert "web-unavailable" in {item["code"] for item in status["diagnostics"]}
        runtime.set_config(runtime.config)
        assert runtime.status()["components"]["web"] == "running"


def test_web_start_requires_the_panel_to_own_the_listener(runtime):
    # The CLI is alive with the right argv, but has not bound the port.
    replace_once(runtime.bin / "tailscale", "        sock.bind((host, int(port)))",
                 "        sock.bind((host, 0))")
    runtime.set_config(runtime.config.replace("WEB_AUTOSTART=true", "WEB_AUTOSTART=false"))
    runtime.start()
    with socket.socket() as other:
        other.bind(("127.0.0.1", runtime.port))
        other.listen()
        assert runtime.run_command("web-restart").returncode != 0
        assert runtime.status()["components"]["web"] == "stopped"


def test_confirmed_daemon_exit_still_reports_stopped(runtime):
    runtime.start()
    record = runtime.state / "run/tailscaled.pid"
    original = record.read_text()
    assert runtime.run_command("stop").returncode == 0
    record.write_text(original)
    (runtime.state / "run/wanted").write_text("1\n")
    status = runtime.status()
    assert status["components"]["daemon"] == "stopped"
    assert "daemon-stopped" in {item["code"] for item in status["diagnostics"]}
