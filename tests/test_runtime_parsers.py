import json
import os
import shutil
import subprocess
from pathlib import Path

import pytest

SCRIPTS = Path(__file__).resolve().parents[1] / "tailscale/scripts"


@pytest.fixture(params=["host", "busybox"])
def awk(request):
    binary = shutil.which("busybox" if request.param == "busybox" else "awk")
    if not binary:
        pytest.skip("Requested AWK implementation unavailable")
    return [binary, "awk"] if request.param == "busybox" else [binary]


def test_json_parser_handles_scalars_and_arrays(awk):
    payload = {
        "BackendState": "Running", "flag": True, "empty": None,
        "number": 123, "fraction": 1.25, "list": [False, None, 4],
    }
    result = subprocess.run(
        awk + ["-v", "action=backend", "-f", str(SCRIPTS / "json.awk")],
        input=json.dumps(payload), text=True, capture_output=True,
    )
    assert result.returncode == 0, result.stderr
    assert result.stdout.strip() == "Running"


@pytest.mark.parametrize(("payload", "valid"), [
    ({"Peer": None}, True),
    ({"Peer": {}}, True),
    ({"Peer": {"peer": {"TailscaleIPs": []}}}, True),
    ({}, False),
    ({"Peer": "unexpected"}, False),
    ({"Peer": {"peer": None}}, False),
    ({"Peer": {"peer": {}}}, False),
    ({"Peer": {"peer": {"TailscaleIPs": ["100.100.1.2", "invalid"]}}}, False),
])
def test_peer_address_extraction_distinguishes_empty_from_incomplete(awk, payload, valid):
    result = subprocess.run(
        awk + ["-v", "action=peer-ips", "-f", str(SCRIPTS / "json.awk")],
        input=json.dumps(payload), text=True, capture_output=True,
    )
    assert (result.returncode == 0) == valid
    if valid:
        assert result.stdout == ""


@pytest.mark.parametrize("persistent", ["0", "1"])
def test_log_writer_has_a_real_disk_limit(tmp_path, awk, persistent):
    target = tmp_path / "fixture.log"
    result = subprocess.run(
        awk + ["-v", "persistent=" + persistent, "-v", "destination=" + str(target),
               "-f", str(SCRIPTS / "log-filter.awk")],
        input="".join(f"{n} {'x' * 1000}\n" for n in range(1000)) + "tskey-auth-SECRET\nlast line\n",
        text=True, capture_output=True,
    )
    assert result.returncode == 0, result.stderr
    assert target.stat().st_size <= 262144
    assert target.read_text().endswith("[REDACTED sensitive log entry]\nlast line\n")


def test_component_log_counts_only_consecutive_sanitized_messages(tmp_path, awk):
    target = tmp_path / "component.log"
    subprocess.run(
        awk + ["-v", "persistent=1", "-v", f"destination={target}",
               "-f", str(SCRIPTS / "log-filter.awk")],
        input=(
            "2027/01/01 10:00:00 retry https://private/1\n"
            "2027/01/01 10:00:01.123 retry https://private/2\n"
            "2027/01/01 10:00:02 retry https://private/3\n"
            "2027/01/01 10:00:03 retry in 2s\n"
            "2027/01/01 10:00:04 retry https://private/4\n"
            "tskey-auth-SECRET\npassword=SECRET\n"
        ), text=True, check=True,
    )
    assert target.read_text().splitlines() == [
        "2027/01/01 10:00:00 retry [REDACTED_URL]",
        "2027/01/01 10:00:02 [repeated 2 more times]",
        "2027/01/01 10:00:03 retry in 2s",
        "2027/01/01 10:00:04 retry [REDACTED_URL]",
        "[REDACTED sensitive log entry]",
        "[repeated 1 more time]",
    ]


def test_component_log_reports_long_runs_across_rotation(tmp_path, awk):
    target = tmp_path / "component.log"
    target.write_bytes(b"x" * (262144 - 12) + b"\n")
    subprocess.run(
        awk + ["-v", "persistent=1", "-v", f"destination={target}",
               "-v", f"initial_size={target.stat().st_size}", "-f", str(SCRIPTS / "log-filter.awk")],
        input="warning\n" * 204, text=True, check=True,
    )
    assert target.read_text().splitlines() == [
        "[repeated 100 more times] warning",
        "[repeated 100 more times] warning",
        "[repeated 3 more times]",
    ]


def test_redact_preserves_repeated_lines_on_stdout(awk):
    result = subprocess.run(
        awk + ["-f", str(SCRIPTS / "log-filter.awk")],
        input="same\nsame\ntskey-auth-SECRET\n", text=True, capture_output=True, check=True,
    )
    assert result.stdout == "same\nsame\n[REDACTED sensitive log entry]\n"


def test_supervisor_log_appends_without_reading_old_entries(runtime):
    target = runtime.state / "logs/supervisor.log"
    target.parent.mkdir()
    target.write_text("existing\n")
    os.utime(target, (1, 2))
    result = runtime.common("log WARN 'retry https://private/1'")
    assert result.returncode == 0, result.stderr
    assert target.stat().st_atime == 1
    assert target.read_text().startswith("existing\n")
    assert target.read_text().endswith("[WARN] retry [REDACTED_URL]\n")


@pytest.mark.parametrize("stat_available", [True, False])
def test_supervisor_log_rotates_existing_file(runtime, stat_available):
    target = runtime.state / "logs/supervisor.log"
    target.parent.mkdir()
    target.write_bytes(b"x" * 262143 + b"\n")
    setup = "" if stat_available else "stat() { return 1; }; "
    result = runtime.common(setup + "log ERROR 'password=SECRET'")
    assert result.returncode == 0, result.stderr
    assert target.read_text() == "[REDACTED sensitive log entry]\n"


@pytest.mark.parametrize("text", [
    '{"BackendState":"Running","BackendState":"Stopped"}',
    '{"BackendState":"Running","x":01}',
    '{"BackendState":"Running","x":[1,]}',
    '{"BackendState":"Running"} garbage',
])
def test_json_parser_rejects_duplicate_keys_and_malformed_literals(awk, text):
    result = subprocess.run(
        awk + ["-v", "action=status", "-f", str(SCRIPTS / "json.awk")],
        input=text, text=True, capture_output=True,
    )
    assert result.returncode != 0, text
