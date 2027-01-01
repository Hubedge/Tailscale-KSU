import os
import shutil
import socket
import subprocess
import zipfile
from pathlib import Path

import pytest

from tests.support.package import build, make_source, write_bundle_manifest

ROOT = Path(__file__).resolve().parents[1]


@pytest.mark.skipif(os.name != "posix", reason="Execute under Linux/WSL for POSIX lifecycle behavior")
class TestInstallLifecycle:
    @pytest.fixture(autouse=True)
    def setup_install(self, tmp_path):
        self.base = tmp_path
        self.module = self.base / "modules/tailscale-ksu"
        self.staged = self.base / "modules_update/tailscale-ksu"
        self.state = self.base / "state"
        self.trace = self.base / "trace"
        self.make_bundle(self.module, 20000001)
        self.env = dict(os.environ, MODDIR=str(self.module), TS_DIR=str(self.state),
                        KST_STAGED_DIR=str(self.staged), TRACE=str(self.trace))

    def make_bundle(self, path, code, engine="1.102.3", fail=False):
        path.mkdir(parents=True, exist_ok=True)
        for name in ("control.sh", "tailscale.sh", "action.sh", "service.sh", "uninstall.sh",
                     "scripts/bundle-lib.sh", "scripts/activate-runtime.sh",
                     "scripts/runtime-control.sh", "scripts/hot-finalize.sh",
                     "tailscale/scripts/common.sh", "tailscale/scripts/json.awk", "tailscale/scripts/engine-lib.sh",
                     "tailscale/scripts/engine-update.sh"):
            target = path / name
            target.parent.mkdir(parents=True, exist_ok=True)
            shutil.copyfile(ROOT / name, target)
        (path / "module.prop").write_text(
            f"id=tailscale-ksu\nversion=2.0.0-beta.{code - 20000000}\nversionCode={code}\n")
        (path / "engine-version").write_text(engine + "\n")
        start = ('exit 19' if fail else
                 'echo 1 > "$TS_DIR/run/wanted"; echo running > "$TS_DIR/run/lifecycle"; touch "$TS_DIR/run/fake-running"')
        (path / "tailscale/scripts/tailscale-service").write_text(
            '#!/bin/sh\n'
            'printf "%s:%s\\n" "$(sed -n "s/^versionCode=//p" "$BUNDLE_DIR/module.prop")" "$1" >> "$TRACE"\n'
            'case "$1" in\n'
            f'start|enable) {start};;\n'
            'stop|disable) echo 0 > "$TS_DIR/run/wanted"; rm -f "$TS_DIR/run/fake-running";;\n'
            'status-json) printf \'{"schemaVersion":2}\\n\';;\n'
            'esac\n')
        (path / "bin").mkdir(exist_ok=True)
        (path / "bin/tailscaled").write_text("#!/bin/sh\nexit 0\n")
        (path / "bin/tailscale").write_text('#!/bin/sh\necho "$0" > "$TS_DIR/run/probe-cli"\n')
        for file in path.rglob("*"):
            if file.is_file():
                file.chmod(0o755 if file.suffix == ".sh" or "scripts" in file.parts or "bin" in file.parts else 0o644)
        write_bundle_manifest(path)

    def manager_update(self, code=20000002, **options):
        shutil.rmtree(self.module)
        self.make_bundle(self.module, code, **options)
        (self.module / "update").touch()

    def run_control(self, action, ok=True, entry=None):
        result = subprocess.run(["sh", str((entry or self.module) / "control.sh"), action], env=self.env,
                                text=True, capture_output=True, timeout=20)
        if ok:
            assert result.returncode == 0, result.stderr + result.stdout
        else:
            assert result.returncode != 0, result.stderr + result.stdout
        return result

    def test_explicit_stop_cancels_restart_during_engine_recovery(self):
        self.run_control('boot')
        journal = self.state / 'engine-transaction'
        journal.mkdir()
        (journal / 'previous').write_text('bundled\n')
        (journal / 'wanted').write_text('1\n')
        self.run_control('stop')
        assert (journal / 'no-restart').is_file()
        self.trace.write_text('')
        self.run_control('engine-recover')
        assert ':start' not in self.trace.read_text()
        assert not journal.exists()
        assert not (self.state / 'run/fake-running').exists()

    def active(self):
        return (self.state / "current").resolve()

    def test_first_boot_creates_complete_private_generation(self):
        self.run_control("boot")
        assert self.state / "releases" == self.active().parent
        assert (self.active() / "bin/tailscaled").is_file()
        assert (self.active() / "control.sh").is_file()
        assert self.state.stat().st_mode & 0o777 == 0o700

    @pytest.mark.parametrize("pending", [False, True])
    def test_boot_and_status_from_installed_active_view_use_selected_controller(self, pending):
        self.run_control("boot")
        before = self.active()
        (self.module / "bundle.sha256").unlink()
        for directory in ("scripts", "tailscale", "bin"):
            shutil.rmtree(self.module / directory)
        if pending:
            (self.module / "update").touch()
        self.run_control("boot")
        self.run_control("status-json")
        assert self.trace.read_text().endswith("20000001:status-json\n")
        assert before == self.active()

    @pytest.mark.parametrize("missing", ["bundle.sha256", "versionCode"])
    def test_boot_requires_selected_generation_metadata(self, missing):
        self.run_control("boot")
        (self.module / "bundle.sha256").unlink()
        if missing == "versionCode":
            (self.active() / "module.prop").write_text("id=tailscale-ksu\n")
        else:
            (self.active() / "bundle.sha256").unlink()
        self.trace.write_text("")
        self.run_control("boot", ok=False)
        assert self.trace.read_text() == ""

    def test_first_install_staged_entry_works_with_manager_placeholder(self):
        self.make_bundle(self.staged, 20000001)
        shutil.rmtree(self.module)
        self.module.mkdir()
        shutil.copyfile(self.staged / "module.prop", self.module / "module.prop")
        (self.module / "update").touch()
        self.run_control("status-json", entry=self.staged)
        self.run_control("disable", entry=self.staged)
        self.run_control("enable", entry=self.staged)
        assert (self.active() / "bin/tailscaled").exists()
        assert (self.state / "run/fake-running").exists()

    def test_hash_failure_does_not_select_candidate(self):
        (self.module / "bin/tailscaled").write_text("tampered")
        self.run_control("boot", ok=False)
        assert not (self.state / "current").exists()

    def test_symlink_payload_rejected(self):
        binary = self.module / "bin/tailscaled"
        binary.unlink()
        binary.symlink_to(self.module / "bin/tailscale")
        self.run_control("boot", ok=False)

    def test_undeclared_executable_rejected(self):
        (self.module / "bin/injected").write_text("extra")
        self.run_control("boot", ok=False)

    def test_required_bundle_paths_are_literal(self):
        script = self.module / "scripts/hot-finalize.sh"
        script.rename(script.with_name("hot-finalizeXsh"))
        write_bundle_manifest(self.module)
        self.run_control("boot", ok=False)
        assert not (self.state / "current").exists()

    def test_incomplete_bundle_listing_cannot_pass_verification(self):
        result = subprocess.run(
            ["sh", "-c", '. "$MODDIR/scripts/bundle-lib.sh"; find() { return 1; }; kst_verify_bundle "$MODDIR"'],
            env=self.env, check=False, timeout=5,
        )
        assert result.returncode != 0

    def test_manager_disable_is_respected(self):
        (self.module / "disable").touch()
        self.run_control("boot")
        assert not self.trace.exists()

    def test_manager_upgrade_selects_new_generation_and_older_manager_cannot_downgrade(self):
        self.run_control("boot")
        before = self.active()
        self.manager_update(engine="1.102.10")
        self.run_control("boot")
        after = self.active()
        assert before != after
        assert before == (self.state / "previous").resolve()
        assert "versionCode=20000002" in (after / "module.prop").read_text()
        assert (after / "engine-version").read_text() == "1.102.10\n"
        assert self.trace.read_text().endswith("20000002:start\n")
        self.manager_update(20000001)
        self.trace.write_text("")
        self.run_control("boot")
        assert after == self.active()
        assert self.trace.read_text() == "20000002:start\n"

    def test_repeated_upgrades_prune_unreferenced_generations(self):
        self.run_control("boot")
        generations = [self.active()]
        for code in range(20000002, 20000005):
            self.manager_update(code)
            self.run_control("boot")
            generations.append(self.active())
        assert set((self.state / "releases").iterdir()) == set(generations[-2:])
        assert (self.state / "previous").resolve() == generations[-2]
        assert (self.state / "run/fake-running").exists()

    def test_cleanup_failure_does_not_fail_successful_activation(self):
        self.run_control("boot")
        self.manager_update()
        # Activation replaces previous, so use an invalid engine-ready pointer.
        (self.state / "engine-ready").symlink_to(self.state / "missing-engine")
        result = self.run_control("boot")
        assert "Version cleanup failed" in result.stderr
        assert "versionCode=20000002" in (self.active() / "module.prop").read_text()
        assert (self.state / "run/fake-running").exists()

    def test_blocked_finalization_releases_control_lock_for_stop(self):
        cli = self.module / "bin/tailscale"
        cli.write_text('''#!/bin/sh
case "$*" in
  *"ip -4"*)
    : > "$TS_DIR/run/probe-started"
    read -r ignored < "$TS_DIR/run/probe-block"
    ;;
esac
''')
        write_bundle_manifest(self.module)
        self.run_control("boot")
        current = self.active()
        shutil.copytree(current, self.staged)
        (self.module / "update").touch()
        os.mkfifo(self.state / "run/probe-block")
        self.env["KST_CLI_TIMEOUT"] = "1"
        with socket.socket(socket.AF_UNIX) as sock:
            sock.bind(str(self.state / "run/tailscaled.sock"))
            self.run_control("start")
        assert (self.state / "run/probe-started").exists()
        assert (self.module / "update").exists()
        assert self.staged.exists()
        self.env["KST_LOCK_TIMEOUT"] = "1"
        self.run_control("stop")
        assert not (self.state / "run/fake-running").exists()

    def test_equal_version_different_content_rejected(self):
        self.run_control("boot")
        before = self.active()
        (self.module / "engine-version").write_text("1.102.4\n")
        write_bundle_manifest(self.module)
        (self.module / "update").touch()
        self.run_control("boot", ok=False)
        assert before == self.active()

    @pytest.mark.parametrize("engine", ["1.102.2", "1.102.3\ninvalid"])
    def test_engine_downgrade_or_invalid_version_rejected_before_stop(self, engine):
        self.run_control("boot")
        before = self.trace.read_text()
        active = self.active()
        self.manager_update(engine=engine)
        result = self.run_control("boot", ok=False)
        assert "engine-downgrade-or-invalid-version" in result.stderr
        assert before == self.trace.read_text()
        assert active == self.active()

    @pytest.mark.parametrize("code,fail,applied", [
        pytest.param(20000002, True, False, id="rolled-back"),
        pytest.param(20000000, False, False, id="older-manager"),
        pytest.param(20000002, False, True, id="upgraded"),
    ])
    def test_boot_finalizes_only_the_selected_update(self, code, fail, applied):
        self.run_control("boot")
        before = self.active()
        self.manager_update(code, fail=fail)
        shutil.copytree(self.module, self.staged)
        # A restored or newer runtime can also answer the health probe.
        with socket.socket(socket.AF_UNIX) as sock:
            sock.bind(str(self.state / "run/tailscaled.sock"))
            self.run_control("boot", ok=not fail)
        assert (self.state / "run/fake-running").is_file()
        assert (self.state / "run/activation-failure").exists() == fail
        probe = self.state / "run/probe-cli"
        if applied:
            assert self.active() != before
            assert probe.read_text().strip() == str(self.active() / "bin/tailscale")
            assert not (self.module / "update").exists()
            assert not self.staged.exists()
        else:
            assert self.active() == before
            assert not probe.exists()
            assert (self.module / "update").exists()
            assert self.staged.exists()

    def test_failed_boot_skips_finalization_even_with_a_matching_healthy_runtime(self):
        self.run_control("boot")
        shutil.copytree(self.active(), self.staged)
        (self.module / "update").touch()
        (self.state / "migration.pending").mkdir()
        with socket.socket(socket.AF_UNIX) as sock:
            sock.bind(str(self.state / "run/tailscaled.sock"))
            self.run_control("boot", ok=False)
        assert not (self.state / "run/probe-cli").exists()
        assert (self.module / "update").exists()
        assert self.staged.exists()

    @pytest.mark.parametrize("command", ["migrate-legacy", "migration-status"])
    def test_removed_import_commands_are_rejected(self, command):
        result = self.run_control(command, ok=False)
        assert result.returncode == 2
        assert "unsupported-command" in result.stderr
        assert not self.trace.exists()

    def test_boot_rejects_symlinked_identity(self):
        external = self.base / "external-state"
        external.write_text("unrelated login")
        self.state.mkdir()
        (self.state / "tailscaled.state").symlink_to(external)
        self.run_control("boot", ok=False)
        assert not self.trace.exists()
        assert external.read_text() == "unrelated login"

    def test_real_zip_failed_activation_preserves_running_generation_and_view(self):
        self.run_control("boot")
        active_before = self.active()
        view_before = (self.module / "control.sh").read_bytes()
        source = self.base / "source"
        make_source(source)
        # Real hooks and runtime scripts; only executable binaries are host fixtures.
        for name in ("control.sh", "customize.sh", "service.sh", "action.sh", "uninstall.sh"):
            shutil.copyfile(ROOT / name, source / name)
        shutil.copytree(ROOT / "scripts", source / "scripts", dirs_exist_ok=True)
        shutil.copytree(ROOT / "tailscale", source / "tailscale", dirs_exist_ok=True)
        (source / "module.prop").write_text((ROOT / "module.prop").read_text())
        (source / "files/VERSION.txt").write_text("1.102.3\n")
        for arch in ("arm", "arm64"):
            for name in ("tailscale", "tailscaled", "hev-socks5-tunnel-linux"):
                (source / f"files/{name}-{arch}").write_text("#!/bin/sh\nexit 0\n")
        result = build(source, self.base / "packages")
        assert result.returncode == 0, result.stderr
        archive = next((self.base / "packages").glob("Tailscale-KSU-v*.zip"))
        assert zipfile.is_zipfile(archive)
        self.staged.mkdir(parents=True)
        harness = self.base / "install.sh"
        harness.write_text('''#!/bin/sh
abort() { echo "$*" >&2; exit 1; }
ui_print() { echo "$*"; }
set_perm() { chmod "$4" "$1"; }
set_perm_recursive() { find "$1" -type d -exec chmod "$4" {} \\;; find "$1" -type f -exec chmod "$5" {} \\;; }
. "$INSTALLER"
rm -f "$MODPATH/customize.sh"
''')
        env = dict(self.env, BOOTMODE="true", ARCH="arm64", ZIPFILE=str(archive),
                   KST_SERVICE_DIR=str(self.base / "service.d"),
                   MODPATH=str(self.staged), INSTALLER=str(ROOT / "customize.sh"),
                   KST_ACTIVE_DIR=str(self.module), KST_SHELL="/bin/sh",
                   KST_START_TIMEOUT="2", KST_STOP_TIMEOUT="1", KST_CLI_TIMEOUT="1")
        if os.geteuid() != 0:
            commands = self.base / "manager-commands"
            commands.mkdir()
            (commands / "chown").write_text("#!/bin/sh\nexit 0\n")
            (commands / "chown").chmod(0o755)
            env["PATH"] = str(commands) + ":" + env["PATH"]
        installed = subprocess.run(["sh", str(harness)], env=env, capture_output=True, text=True, timeout=30)
        assert installed.returncode != 0, installed.stdout + installed.stderr
        assert active_before == self.active()
        assert view_before == (self.module / "control.sh").read_bytes()
        assert (self.state / "run/activation-failure").is_file()
