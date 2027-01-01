import hashlib
import json
import os
import re
import shutil
import subprocess
import zipfile
from pathlib import Path

import pytest

from tests.runtime import busybox_for_runtime
from tests.support.package import build, make_source, write_bundle_manifest

ROOT = Path(__file__).resolve().parents[1]
HOOKS = ("control.sh", "tailscale.sh", "action.sh", "service.sh", "uninstall.sh", "module.prop")
SERVICE = r'''#!/bin/sh
. "$BUNDLE_DIR/tailscale/scripts/common.sh"
fixture_command() {
  printf '%s:%s\n' "$(sed -n 's/^versionCode=//p' "$BUNDLE_DIR/module.prop")" "$1" >> "$TRACE"
  case "$1" in
    start|enable)
      [ ! -f "$MODDIR/disable" ] && [ ! -f "$MODDIR/remove" ] || return 41
      touch "$RUN_DIR/fake-watching"
      remember_module_state
      printf '1\n' > "$RUN_DIR/wanted"
      [ ! -f "$BUNDLE_DIR/fail-start" ] || return 42
      touch "$RUN_DIR/fake-running"
      ;;
    stop|disable)
      for flag in disable remove; do
        if [ -f "$MODDIR/$flag" ]; then echo "stop-with-$flag" >> "$TRACE"; fi
      done
      printf '0\n' > "$RUN_DIR/wanted"
      remember_module_state
      rm -f "$RUN_DIR/fake-running"
      ;;
    inotify-start) touch "$RUN_DIR/fake-watching" ;;
    inotify-stop) rm -f "$RUN_DIR/fake-watching" ;;
    toggle)
      if [ -f "$RUN_DIR/fake-running" ]; then fixture_command stop; else fixture_command start; fi
      ;;
    status-json) printf '{"schemaVersion":2}\n' ;;
  esac
}
with_control_lock fixture_command "$1"
'''


@pytest.mark.skipif(os.name != "posix", reason="Execute under Linux/WSL for POSIX installer behavior")
class TestCompleteInstall:
    @pytest.fixture(autouse=True)
    def setup_install(self, tmp_path):
        self.base = tmp_path
        self.source = self.base / "source"
        make_source(self.source)
        for name in (*HOOKS, "customize.sh"):
            shutil.copyfile(ROOT / name, self.source / name)
        for name in ("scripts", "tailscale", "webroot"):
            shutil.copytree(ROOT / name, self.source / name, dirs_exist_ok=True)
        (self.source / "tailscale/scripts/tailscale-service").write_text(SERVICE)
        (self.source / "files/VERSION.txt").write_text("1.102.3\n")
        for arch in ("arm", "arm64"):
            for name in ("tailscale", "tailscaled", "hev-socks5-tunnel-linux"):
                (self.source / f"files/{name}-{arch}").write_text("#!/bin/sh\nprintf '1.102.3\\n'\n")
        self.archive = self.build("first")

    def build(self, name):
        output = self.base / name
        built = build(self.source, output)
        assert built.returncode == 0, built.stdout + built.stderr
        return next(output.glob("Tailscale-KSU-v*.zip"))

    def prepare_update(self):
        metadata = self.source / "module.prop"
        metadata.write_text(re.sub(r"(?m)^versionCode=(\d+)$",
                                   lambda match: f"versionCode={int(match[1]) + 1}",
                                   metadata.read_text()))
        for name in (*HOOKS, "scripts/service-entry.sh"):
            if name.endswith(".sh"):
                with (self.source / name).open("a") as script:
                    script.write("\n# updated\n")
        (self.source / "webroot/index.html").write_text("<title>Updated WebUI</title>")

    def failed_update(self, *, disable_during_start=False):
        self.prepare_update()
        service = self.source / "tailscale/scripts/tailscale-service"
        fail = 'printf later > "$MODDIR/disable"; return 42' if disable_during_start else 'return 42'
        service.write_text(SERVICE.replace('[ ! -f "$BUNDLE_DIR/fail-start" ] || return 42', fail))
        return self.build("failed-update")

    def device(self, name):
        base = self.base / name
        active = base / "modules/tailscale-ksu"
        active.mkdir(parents=True)
        (active / "module.prop").write_text("id=tailscale-ksu\n")
        (active / "update").touch()
        commands = base / "commands"
        commands.mkdir()
        # Manager ownership operations are simulated on unprivileged Linux CI.
        if os.geteuid() != 0:
            (commands / "chown").write_text("#!/bin/sh\nexit 0\n")
            (commands / "chown").chmod(0o755)
        return dict(os.environ, KST_ACTIVE_DIR=str(active), MODDIR=str(active),
                    KST_SERVICE_DIR=str(base / "service.d"),
                    TS_DIR=str(base / "state"),
                    MODPATH=str(base / "modules_update/tailscale-ksu"),
                    KST_STAGED_DIR=str(base / "modules_update/tailscale-ksu"),
                    TRACE=str(base / "trace"), BOOTMODE="true", ARCH="arm64",
                    KST_LOCK_TIMEOUT="2", PATH=str(commands) + ":" + os.environ["PATH"])

    def install(self, env, archive=None, ok=True):
        archive = archive or self.archive
        staging = Path(env["MODPATH"])
        if staging.exists():
            shutil.rmtree(staging)
        staging.mkdir(parents=True)
        with zipfile.ZipFile(archive) as package:
            (staging / "customize.sh").write_bytes(package.read("customize.sh"))
        harness = r'''
abort() { echo "$*" >&2; exit 1; }
ui_print() { echo "$*"; }
set_perm() { chmod "$4" "$1"; }
set_perm_recursive() {
  find "$1" -type d -exec chmod "$4" {} \;
  find "$1" -type f -exec chmod "$5" {} \;
}
. "$MODPATH/customize.sh"
# KernelSU retains only its active placeholder and does not promote staged files.
rm -f "$MODPATH/customize.sh" "$KST_ACTIVE_DIR/disable" "$KST_ACTIVE_DIR/remove"
cp -f "$MODPATH/module.prop" "$KST_ACTIVE_DIR/module.prop"
touch "$KST_ACTIVE_DIR/update"
'''
        result = subprocess.run(["sh", "-c", harness], env=dict(env, ZIPFILE=str(archive)),
                                capture_output=True, text=True, timeout=30)
        assert ok == (result.returncode == 0), result.stdout + result.stderr
        return result

    def install_with_failed_move(self, env, archive, destination):
        # Fail only the first move into place so rollback can use the same destination.
        command = Path(env["KST_ACTIVE_DIR"]).parents[1] / "commands/mv"
        command.write_text('#!/bin/sh\ncase "$*" in *" $FAIL_MOVE_TO")\n'
                           '  mkdir "$TRACE.failed-move" 2>/dev/null && exit 47 ;;\nesac\n'
                           f'exec "{shutil.which("mv")}" "$@"\n')
        command.chmod(0o755)
        self.install(dict(env, FAIL_MOVE_TO=str(destination)), archive, ok=False)
        assert Path(env["TRACE"] + ".failed-move").is_dir()

    def presentation(self, env):
        active = Path(env["KST_ACTIVE_DIR"])
        files = [active / name for name in HOOKS]
        files.extend(file for file in (active / "webroot").rglob("*") if file.is_file())
        hashes = {file.relative_to(active).as_posix(): hashlib.sha256(file.read_bytes()).hexdigest()
                  for file in files if file.exists()}
        hook = Path(env["KST_SERVICE_DIR"]) / "tailscale-ksu.sh"
        hashes["service.d/tailscale-ksu.sh"] = hashlib.sha256(hook.read_bytes()).hexdigest()
        return hashes

    def assert_usable(self, env):
        active = Path(env["KST_ACTIVE_DIR"])
        current = (Path(env["TS_DIR"]) / "current").resolve()
        assert Path(env["TS_DIR"]) / "releases" == current.parent
        assert active.stat().st_mode & 0o777 == 0o755
        assert (active / "webroot").stat().st_mode & 0o777 == 0o755
        if os.geteuid() == 0:
            assert (active.stat().st_uid, active.stat().st_gid) == (0, 0)
            for file in active.rglob("*"):
                assert (file.stat().st_uid, file.stat().st_gid) == (0, 0)
        assert (Path(env["TS_DIR"]) / "run/fake-running").is_file()
        assert not (active / "scripts").exists(), "Manager publication must remain thin"
        hook = Path(env["KST_SERVICE_DIR"]) / "tailscale-ksu.sh"
        assert (current / "scripts/service-entry.sh").read_bytes() == hook.read_bytes()
        assert hook.stat().st_mode & 0o777 == 0o755
        with zipfile.ZipFile(self.archive) as package:
            for name in package.namelist():
                if name in HOOKS or name.startswith("webroot/"):
                    assert package.read(name) == (active / name).read_bytes(), name
        for name in HOOKS:
            expected_mode = 0o644 if name == "module.prop" else 0o755
            assert (active / name).stat().st_mode & 0o777 == expected_mode
        for file in (active / "webroot").rglob("*"):
            assert (0o755 if file.is_dir() else 0o644) == file.stat().st_mode & 0o777
        status = subprocess.run(["sh", str(active / "control.sh"), "status-json"], env=env,
                                capture_output=True, text=True, timeout=10)
        assert status.returncode == 0, status.stdout + status.stderr
        assert json.loads(status.stdout)["schemaVersion"] == 2
        cli = subprocess.run(["sh", str(active / "tailscale.sh"), "version"], env=env,
                             capture_output=True, text=True, timeout=10)
        assert cli.returncode == 0, cli.stderr
        assert cli.stdout == "1.102.3\n"
        action = subprocess.run(["sh", str(active / "action.sh")], env=env,
                                capture_output=True, text=True, timeout=10)
        assert action.returncode == 0, action.stdout + action.stderr
        assert not (Path(env["TS_DIR"]) / "run/fake-running").exists()

    def test_same_zip_completes_two_independent_fresh_installs(self):
        first = self.device("device-a")
        second = self.device("device-b")
        archive_hash = hashlib.sha256(self.archive.read_bytes()).hexdigest()
        for env in (first, second):
            self.install(env)
            self.assert_usable(env)
            assert not (Path(env["MODPATH"]) / "customize.sh").exists()
        assert self.presentation(first) == self.presentation(second)
        assert (
            (Path(first["TS_DIR"]) / "current").resolve().name
            == (Path(second["TS_DIR"]) / "current").resolve().name
        )
        assert archive_hash == hashlib.sha256(self.archive.read_bytes()).hexdigest()

    @pytest.mark.parametrize("upgrade", [False, True], ids=["thin-manager", "previous-full-manager"])
    def test_boot_uses_installed_controller_while_update_is_pending(self, upgrade):
        env = self.device("pending-update")
        self.install(env)
        active = Path(env["KST_ACTIVE_DIR"])
        state = Path(env["TS_DIR"])
        if upgrade:
            shutil.copytree((state / "current").resolve(), active, dirs_exist_ok=True)
            self.prepare_update()
            self.install(env, self.build("upgrade"))
            assert (active / "bundle.sha256").read_bytes() != (state / "current/bundle.sha256").read_bytes()
        else:
            assert not (active / "scripts").exists()
        assert (active / "update").is_file()
        (state / "run/fake-running").unlink()
        subprocess.run(["sh", str(active / "control.sh"), "boot"], env=env, check=True, timeout=10)
        assert (state / "run/fake-running").is_file()

    def test_reinstall_starts_identical_generation_and_preserves_identity_config(self):
        env = self.device("existing")
        state = Path(env["TS_DIR"])
        (state / "config").mkdir(parents=True)
        identity = b'{"fixture":"existing-identity"}\n'
        config = b"MODE=userspace\nDEVICE_HOSTNAME=unchanged\n"
        (state / "tailscaled.state").write_bytes(identity)
        (state / "config/module.conf").write_bytes(config)
        self.install(env)
        before = (state / "current").resolve()
        (state / "run/fake-running").unlink()
        active = Path(env["KST_ACTIVE_DIR"])
        (active / "webroot/obsolete.js").write_text("stale asset")
        (active / "disable").touch()
        (active / "remove").touch()
        self.install(env)
        assert before == (state / "current").resolve()
        assert (state / "run/fake-running").exists()
        assert identity == (state / "tailscaled.state").read_bytes()
        assert config == (state / "config/module.conf").read_bytes()
        assert not (active / "disable").exists()
        assert not (active / "remove").exists()
        assert not (active / "webroot/obsolete.js").exists()

    def test_fresh_install_ignores_other_modules_login(self):
        env = self.device("fresh")
        legacy = self.base / "fresh/tailscale"
        (legacy / "tmp").mkdir(parents=True)
        old = legacy / "tmp/tailscaled.state"
        old.write_text("unrelated login")
        self.install(dict(env, KST_LEGACY_DIR=str(legacy)))
        state = Path(env["TS_DIR"])
        assert (state / "run/fake-running").exists()
        assert not (state / "tailscaled.state").exists()
        assert old.read_text() == "unrelated login"

    @pytest.mark.parametrize("published", [False, True])
    def test_unfinished_import_keeps_previous_controller_and_data(self, published):
        env = self.device("unfinished")
        self.install(env)
        state = Path(env["TS_DIR"])
        current = (state / "current").resolve()
        before = self.presentation(env)
        trace = Path(env["TRACE"]).read_bytes()
        pending = state / "migration.pending"
        pending.mkdir()
        (pending / "tailscaled.state").write_text("saved")
        if published:
            (state / "tailscaled.state").write_text("published")
            (state / "migration-awaiting-enable").touch()
        (state / "config/module.conf").write_text("MODE=native\n")
        self.prepare_update()
        result = self.install(env, self.build("update"), ok=False)
        assert "Unfinished identity import" in result.stderr
        assert (state / "current").resolve() == current
        assert self.presentation(env) == before
        assert Path(env["TRACE"]).read_bytes() == trace
        assert (pending / "tailscaled.state").read_text() == "saved"
        assert (state / "config/module.conf").read_text() == "MODE=native\n"
        if published:
            assert (state / "tailscaled.state").read_text() == "published"
        else:
            assert not (state / "tailscaled.state").exists()

    def test_upgrade_from_unresolved_login_waits_for_enable(self):
        env = self.device("no-login")
        self.install(env)
        state = Path(env["TS_DIR"])
        # Simulate the previous importer-capable generation waiting for a choice.
        (state / "current/scripts/migrate-legacy.sh").write_text("exit 91\n")
        write_bundle_manifest((state / "current").resolve())
        (state / "run/wanted").write_text("0\n")
        (state / "run/fake-running").unlink()
        Path(env["TRACE"]).write_text("")
        self.prepare_update()
        update = self.build("update")
        self.install_with_failed_move(env, update, state / "current")
        assert not (state / "awaiting-enable").exists()
        self.install(env, update)
        assert (state / "awaiting-enable").exists()
        assert ":start\n" not in Path(env["TRACE"]).read_text()
        assert not (state / "tailscaled.state").exists()

    def test_upgrade_preserves_login_awaiting_enable_during_engine_recovery(self):
        env = self.device("awaiting-enable")
        state = Path(env["TS_DIR"])
        (state / "config").mkdir(parents=True)
        (state / "config/module.conf").write_text("DEVICE_HOSTNAME=migrated\n")
        (state / "migration-origin").write_text("legacy-copy-preserve-prefs\n")
        (state / "migration-awaiting-enable").touch()
        (state / "tailscaled.state").write_text("imported")
        self.install(env)
        # The snapshot predates the old import and recorded no identity.
        journal = state / "engine-transaction"
        journal.mkdir()
        (journal / "previous").write_text("bundled\n")
        (journal / "wanted").write_text("0\n")
        (journal / "snapshot-ready").touch()
        self.prepare_update()
        self.install(env, self.build("update"))
        assert not journal.exists()
        assert (state / "run/fake-watching").exists()
        assert ":start\n" not in Path(env["TRACE"]).read_text()
        assert (state / "migration-awaiting-enable").is_file()
        assert (state / "migration-origin").is_file()
        assert (state / "config/module.conf").read_text() == "DEVICE_HOSTNAME=migrated\n"
        assert (state / "tailscaled.state").read_text() == "imported"

    def test_tampered_zip_preserves_active_presentation_and_runtime(self):
        env = self.device("tamper")
        self.install(env)
        before = self.presentation(env)
        current = (Path(env["TS_DIR"]) / "current").resolve()
        trace = Path(env["TRACE"]).read_bytes()
        tampered = self.base / "tampered.zip"
        with zipfile.ZipFile(self.archive) as source, zipfile.ZipFile(tampered, "w") as target:
            for info in source.infolist():
                data = source.read(info)
                if info.filename == "webroot/index.html":
                    data += b"tampered"
                target.writestr(info, data)
        self.install(env, tampered, ok=False)
        assert before == self.presentation(env)
        assert current == (Path(env["TS_DIR"]) / "current").resolve()
        assert trace == Path(env["TRACE"]).read_bytes()

    def test_webroot_prepare_failure_preserves_active_presentation_and_runtime(self):
        env = self.device("copy-failure")
        self.install(env)
        before = self.presentation(env)
        trace = Path(env["TRACE"]).read_bytes()
        command = Path(env["KST_ACTIVE_DIR"]).parents[1] / "commands/cp"
        command.write_text('#!/bin/sh\ncase "$*" in *webroot*) exit 47;; esac\nexec /bin/cp "$@"\n')
        command.chmod(0o755)
        self.install(env, ok=False)
        assert before == self.presentation(env)
        assert trace == Path(env["TRACE"]).read_bytes()

    def test_foreign_general_script_blocks_install_before_runtime_changes(self):
        env = self.device("foreign-hook")
        self.install(env)
        trace = Path(env["TRACE"]).read_bytes()
        hook = Path(env["KST_SERVICE_DIR"]) / "tailscale-ksu.sh"
        hook.write_text("#!/bin/sh\n# independently owned\n")
        before = self.presentation(env)
        self.install(env, ok=False)
        assert before == self.presentation(env)
        assert trace == Path(env["TRACE"]).read_bytes()
        assert hook.read_text() == "#!/bin/sh\n# independently owned\n"

    @pytest.mark.parametrize("intent", ["running", "stopped", "disable", "remove", "late-disable"])
    def test_same_engine_failed_start_restores_runtime_and_preserves_presentation(self, intent):
        env = self.device("rollback")
        self.install(env)
        state = Path(env["TS_DIR"])
        active = Path(env["KST_ACTIVE_DIR"])
        if intent in ("disable", "remove"):
            (active / intent).write_text("original")
        if intent in ("stopped", "disable", "remove"):
            subprocess.run(["sh", str(active / "control.sh"), "stop"], env=env, check=True, timeout=10)
        before = self.presentation(env)
        current = (state / "current").resolve()
        trace = Path(env["TRACE"])
        trace.write_text("")
        update = self.failed_update(disable_during_start=intent == "late-disable")
        self.install(env, update, ok=False)
        assert current == (state / "current").resolve()
        assert before == self.presentation(env)
        assert (state / "run/fake-running").is_file() == (intent == "running")
        assert (state / "run/wanted").read_text().strip() == ("1" if intent == "running" else "0")
        assert (state / "run/fake-watching").is_file()
        assert (active / "disable").is_file() == (intent in ("disable", "late-disable"))
        assert (active / "remove").is_file() == (intent == "remove")
        if intent in ("disable", "remove"):
            # Clearing the flag while the old switch listener is still running
            # can queue an old controller that rewrites the new module.prop.
            assert f"stop-with-{intent}" in trace.read_text().splitlines()
            assert (active / intent).read_text() == "original"
        if intent == "late-disable":
            assert (active / "disable").read_text() == "later"
        if intent != "running":
            assert trace.read_text().count(":start\n") == 1
        assert (state / "run/activation-failure").is_file()

    def test_rejected_same_version_update_preserves_manager_flags(self):
        env = self.device("rejected")
        self.install(env)
        active = Path(env["KST_ACTIVE_DIR"])
        (active / "disable").touch()
        (active / "remove").touch()
        trace = Path(env["TRACE"])
        trace.write_text("")
        (self.source / "webroot/index.html").write_text("changed")
        result = self.install(env, self.build("same-version"), ok=False)
        assert "version-not-increasing" in result.stderr
        assert (active / "disable").is_file()
        assert (active / "remove").is_file()
        assert trace.read_text() == ""

    @pytest.mark.parametrize("flag", ["disable", "remove"])
    def test_manager_decision_during_preparation_aborts_reinstall(self, flag):
        env = self.device("manager-decision")
        self.install(env)
        active = Path(env["KST_ACTIVE_DIR"])
        if flag == "disable":
            (active / flag).write_text("original")
        trace = Path(env["TRACE"])
        trace.write_text("")
        command = active.parents[1] / "commands/cp"
        command.write_text('#!/bin/sh\ncase "$*" in *webroot*)\n'
                           f'  rm -f "$MODDIR/{flag}"\n  printf later > "$MODDIR/{flag}" ;;\nesac\n'
                           f'exec "{shutil.which("cp")}" "$@"\n')
        command.chmod(0o755)
        self.install(env, ok=False)
        assert (active / flag).read_text() == "later"
        assert trace.read_text() == ""

    def test_failed_engine_upgrade_keeps_manager_watcher_without_downgrading(self):
        env = self.device("engine-upgrade")
        self.install(env)
        state = Path(env["TS_DIR"])
        before = (state / "current").resolve()
        (self.source / "files/VERSION.txt").write_text("1.102.4\n")
        self.install(env, self.failed_update(), ok=False)
        assert (state / "current").resolve() != before
        assert (state / "run/fake-watching").is_file()
        assert not (state / "run/fake-running").exists()

    @pytest.mark.parametrize("target", ["module.prop", "webroot", "boot-hook", "current"])
    def test_failed_update_preserves_running_generation_and_view(self, target):
        env = self.device("failed-update-publication")
        self.install(env)
        active = Path(env["KST_ACTIVE_DIR"])
        state = Path(env["TS_DIR"])
        current = (state / "current").resolve()
        before = self.presentation(env)
        self.prepare_update()
        update = self.build("update")

        destination = {
            "boot-hook": Path(env["KST_SERVICE_DIR"]) / "tailscale-ksu.sh",
            "current": state / "current",
        }.get(target, active / target)
        self.install_with_failed_move(env, update, destination)

        assert self.presentation(env) == before
        assert (state / "current").resolve() == current
        assert (state / "run/wanted").read_text().strip() == "1"
        assert (state / "run/fake-running").is_file()
        assert (state / "run/fake-watching").is_file()

    def test_failed_first_publication_restores_manager_placeholder(self):
        env = self.device("first-publication")
        active = Path(env["KST_ACTIVE_DIR"])
        hook = Path(env["KST_SERVICE_DIR"]) / "tailscale-ksu.sh"
        self.install_with_failed_move(env, self.archive, hook)
        assert {item.name for item in active.iterdir()} == {"module.prop", "update"}
        assert (active / "module.prop").read_text() == "id=tailscale-ksu\n"
        assert not hook.exists()
        assert not (Path(env["TS_DIR"]) / "current").is_symlink()

    def test_failed_reinstall_publication_restores_disabled_state(self):
        env = self.device("failed-publication")
        self.install(env)
        active = Path(env["KST_ACTIVE_DIR"])
        state = Path(env["TS_DIR"])
        (active / "disable").touch()
        subprocess.run(["sh", str(active / "control.sh"), "stop"], env=env, check=True, timeout=10)
        self.install_with_failed_move(env, self.archive, Path(env["KST_SERVICE_DIR"]) / "tailscale-ksu.sh")
        assert (active / "disable").is_file()
        assert (state / "run/wanted").read_text().strip() == "0"
        assert not (state / "run/fake-running").exists()
        assert (state / "run/fake-watching").is_file()

    @pytest.mark.skipif(not (shutil.which("mksh") and shutil.which("busybox")), reason="Requires mksh and BusyBox")
    def test_complete_install_under_mksh_and_busybox_preserves_control_lock(self):
        env = self.device("android-shell")
        commands = Path(env["KST_ACTIVE_DIR"]).parents[1] / "commands"
        (commands / "sh").symlink_to(shutil.which("mksh"))
        env["KST_BUSYBOX"] = busybox_for_runtime(commands / "busybox")
        self.install(env)
        before = self.presentation(env)
        self.install(env, self.failed_update(), ok=False)
        assert self.presentation(env) == before
        self.assert_usable(env)
