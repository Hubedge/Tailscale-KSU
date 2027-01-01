import json
import os
import shutil
import signal
import socket
import subprocess
from pathlib import Path

from tests.support import replace_once

ROOT = Path(__file__).resolve().parents[2]


class RuntimeHarness:
    def prepare(self, root):
        self.root = root
        self.bundle = self.root / 'bundle'
        self.state = self.root / 'state'
        self.mod = self.root / 'module'
        self.bin = self.bundle / 'bin'
        self.mod.mkdir()
        self.bin.mkdir(parents=True)
        shutil.copytree(ROOT / 'tailscale', self.bundle / 'tailscale')
        for file in (self.bundle / 'tailscale/scripts').iterdir():
            if file.is_file():
                file.write_bytes(file.read_bytes().replace(b'#!/system/bin/sh', b'#!/bin/sh'))
                file.chmod(0o755)
        for directory in (self.bundle, self.mod):
            (directory / 'module.prop').write_text(
                'id=tailscale-ksu\nversion=2.1.0\nversionCode=20100000\ndescription=Test module\n')
        for name in ['tailscale', 'tailscaled', 'ip', 'nc', 'settings', 'getprop']:
            shutil.copy(ROOT / 'tests/runtime/fake_runtime.py', self.bin / name)
            (self.bin / name).chmod(0o755)
        shutil.copy(ROOT / 'tests/runtime/inotifyd.py', self.bin / 'inotifyd')
        if os.environ.get('KST_TEST_INOTIFY_BUSYBOX'):
            import shlex
            (self.bin / 'inotifyd').write_text(
                '#!/bin/sh\nexec ' + shlex.quote(os.environ['KST_TEST_INOTIFY_BUSYBOX']) + ' inotifyd "$@"\n')
        (self.bin / 'inotifyd').chmod(0o755)
        (self.state / 'config').mkdir(parents=True)
        (self.state / 'run').mkdir()
        with socket.socket() as sock:
            sock.bind(('127.0.0.1', 0))
            self.port = sock.getsockname()[1]
        self.config = (
            (ROOT / 'tailscale/config/module.conf').read_text()
            .replace('127.0.0.1:8088', f'127.0.0.1:{self.port}')
            .replace('RESTART_BACKOFF_MAX=60', 'RESTART_BACKOFF_MAX=4')
        )
        self.set_config(self.config)
        self.write_status()
        (self.root / 'prefs.json').write_text(json.dumps({'Hostname': '', 'CorpDNS': False, 'RouteAll': False, 'Persist': {'PrivateNodeKey': 'PRIVATE_SENTINEL'}}))
        (self.root / 'link').touch()
        (self.root / 'addresses').write_text('7: tailscale0 inet 100.100.1.1/32 scope global tailscale0\n')
        (self.root / 'routes').write_text('100.100.1.2 dev tailscale0 table 52 src 100.100.1.1\n')
        # Keep the real CLI budget. With a one-second budget, two consecutive
        # whole-second clock reads can exhaust it before the first route query.
        self.env = dict(
            os.environ, BUNDLE_DIR=str(self.bundle), TS_DIR=str(self.state), MODDIR=str(self.mod),
            FIXTURE_ROOT=str(self.root), PATH=str(self.bin) + ':' + os.environ['PATH'],
            KST_SHELL='/bin/sh', KST_START_TIMEOUT='3', KST_STOP_TIMEOUT='1', KST_LOCK_TIMEOUT='2',
            KST_STAGED_DIR=str(self.root / 'staged'),
        )
        self.scripts = self.bundle / 'tailscale/scripts'
        self.service = self.scripts / 'tailscale-service'
        # Use the same controller path that inotifyd invokes on Android.
        (self.mod / 'control.sh').write_text('#!/bin/sh\nexec "$KST_SHELL" "$BUNDLE_DIR/tailscale/scripts/tailscale-service" "$@"\n')

    def install_controller(self):
        """Exercise the installed control.sh, including selection and locking."""
        shutil.copyfile(ROOT / 'control.sh', self.mod / 'control.sh')
        shutil.copytree(ROOT / 'scripts', self.bundle / 'scripts')
        (self.state / 'releases').mkdir()
        selected = self.state / 'releases/fixture'
        self.bundle.rename(selected)
        self.bundle = selected
        self.bin = selected / 'bin'
        self.scripts = selected / 'tailscale/scripts'
        self.service = self.mod / 'control.sh'
        self.env.update(BUNDLE_DIR=str(selected), PATH=str(self.bin) + ':' + os.environ['PATH'],
                        KST_LEGACY_DIR=str(self.root / 'absent-legacy'))
        (self.state / 'current').symlink_to(selected)

    def close(self):
        try:
            self.run_command('stop', timeout=15)
        finally:
            for proc in Path('/proc').iterdir():
                if proc.name.isdigit() and int(proc.name) != os.getpid():
                    try:
                        if str(self.root).encode() in (proc / 'cmdline').read_bytes():
                            os.kill(int(proc.name), signal.SIGKILL)
                    except (OSError, ProcessLookupError):
                        pass

    def set_config(self, text):
        (self.state / 'config/module.conf').write_text(text)

    def write_status(self, backend='Running', peers=True, **extra):
        status = {'BackendState': backend, 'TailscaleIPs': ['100.100.1.1'], 'Self': {'DNSName': 'fixture.example.ts.net.'}, 'Peer': {'peer': {'TailscaleIPs': ['100.100.1.2']}} if peers else {}, 'Health': []}
        status.update(extra)
        (self.root / 'status.json').write_text(json.dumps(status))

    def run_command(self, command, timeout=15, env=None):
        return subprocess.run(['/bin/sh', str(self.service), command], env=env or self.env, capture_output=True, text=True, timeout=timeout)

    def status(self):
        result = self.run_command('status-json')
        assert result.returncode == 0, result.stderr
        return json.loads(result.stdout)

    def enable_web_autostart(self):
        replace_once(self.state / 'config/module.conf', 'WEB_AUTOSTART=false', 'WEB_AUTOSTART=true')

    def start(self, *, web_autostart=False):
        if web_autostart:
            self.enable_web_autostart()
        result = self.run_command('start')
        assert result.returncode == 0, result.stdout + result.stderr

    def common(self, body):
        return subprocess.run(['/bin/sh', '-c', '. "$BUNDLE_DIR/tailscale/scripts/common.sh"; ' + body], env=self.env, capture_output=True, text=True, timeout=10)
