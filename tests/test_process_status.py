from contextlib import contextmanager
from pathlib import Path

import pytest


@contextmanager
def mismatched_inode(runtime, name):
    record = runtime.state / "run" / f"{name}.pid"
    original = record.read_text()
    lines = original.splitlines()
    lines[5] = "0:1"
    record.write_text("\n".join(lines) + "\n")
    try:
        yield
        assert Path(f"/proc/{lines[0]}").exists()
        assert record.exists()
    finally:
        record.write_text(original)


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
