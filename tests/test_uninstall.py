import os
import shutil
import subprocess
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parents[1]


@pytest.mark.skipif(os.name != "posix", reason="POSIX shell required")
@pytest.mark.parametrize("failure", ["stop", "inotify-stop"])
def test_uninstall_reports_failed_shutdown_and_preserves_hook(tmp_path, failure):
    uninstall = tmp_path / "uninstall.sh"
    shutil.copy(ROOT / "uninstall.sh", uninstall)
    (tmp_path / "control.sh").write_text(
        'echo "$1" >> "$TRACE"\n'
        '[ "$FAIL" != "$1" ] || exit 75\n'
    )
    hook = tmp_path / "tailscale-ksu.sh"
    shutil.copy(ROOT / "scripts/service-entry.sh", hook)
    trace = tmp_path / "trace"
    env = dict(os.environ, KST_SERVICE_DIR=str(tmp_path), TRACE=str(trace), FAIL=failure)
    result = subprocess.run(["sh", str(uninstall)], env=env, check=False, capture_output=True, text=True, timeout=5)
    assert result.returncode != 0
    assert trace.read_text().splitlines() == ["stop", "inotify-stop"]
    assert hook.is_file()


def test_uninstall_can_be_retried_after_control_lock_timeout(runtime):
    import fcntl

    runtime.install_controller()
    runtime.start()
    uninstall = runtime.mod / "uninstall.sh"
    shutil.copy(ROOT / "uninstall.sh", uninstall)
    hook = runtime.root / "tailscale-ksu.sh"
    shutil.copy(ROOT / "scripts/service-entry.sh", hook)
    env = dict(runtime.env, KST_SERVICE_DIR=str(runtime.root), KST_LOCK_TIMEOUT="1")

    def run_uninstall():
        return subprocess.run(["sh", str(uninstall)], env=env, check=False, capture_output=True, text=True, timeout=15)

    with (runtime.state / "run/control.lock").open("r") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        result = run_uninstall()
    assert result.returncode != 0
    assert result.stderr.count("Runtime control lock timed out") == 2
    assert hook.is_file()
    components = runtime.status()["components"]
    assert components["daemon"] == components["inotifyd"] == "running"

    result = run_uninstall()
    assert result.returncode == 0, result.stderr
    assert not hook.exists()
    components = runtime.status()["components"]
    assert components["daemon"] == components["inotifyd"] == "stopped"
