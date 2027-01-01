# Usage

## Configuration

The module reads `/data/adb/tailscale-ksu/config/module.conf` as data, not
shell code. Defaults are created at install:

```ini
MODE=native
TUN_NAME=tailscale0
TAILSCALE_PORT=41641
WEB_LISTEN=127.0.0.1:8088
WEB_AUTOSTART=false
NETFILTER_MODE=off
ENABLE_PORTLIST=false
ENABLE_TUNDEVSTATS=false
SOCKS_LISTEN=127.0.0.1:1055
CONTROL_PROXY=
DEVICE_HOSTNAME=
RESTART_BACKOFF_MAX=60
```

- `MODE` selects `native` or explicitly configured `userspace`. Interface
  failure does not silently change modes. If the module cannot determine
  whether Android network preparation is required, native startup fails.
- `NETFILTER_MODE=off` is the Android native default. It avoids upstream
  firewall management; advertised subnet and exit routes then require separately
  configured forwarding/NAT. Set it to `on` to opt into upstream netfilter
  management at the next restart. Userspace mode and non-Android hosts retain
  their Tailscale preferences.
- Set `ENABLE_PORTLIST=true` to let Tailscale discover local listening ports
  when your tailnet requests service collection.
- Set `ENABLE_TUNDEVSTATS=true` to restore periodic sampling of transmit
  queue drops on supported TUN devices.
- `CONTROL_PROXY` optionally configures a loopback HTTP/SOCKS5 proxy for
  control-plane requests; it does not proxy direct WireGuard traffic.
- `WEB_AUTOSTART=false` starts the official loopback panel when opened from the
  dashboard. Set it to `true` for boot-time panel startup.
- `TUN_NAME`, `TAILSCALE_PORT`, `WEB_LISTEN`, `SOCKS_LISTEN`,
  `DEVICE_HOSTNAME`, and `RESTART_BACKOFF_MAX` configure the interface,
  listeners, initial hostname, and bounded recovery backoff.

Upgrades keep your configuration. If either `ENABLE_PORTLIST` or
`ENABLE_TUNDEVSTATS` is missing, that feature defaults to off. An inherited
`TS_DISABLE_FEATURE` exclusion still applies even when the setting is `true`.
Restart the module after changing configuration.

The module preserves existing identity preferences. Fresh identities start
with DNS, subnet routes, and exit routing disabled. With netfilter off,
advertised routes do not gain forwarding/NAT automatically.

The legacy `SUPERVISOR_INTERVAL` and `SUMMARY_INTERVAL` keys are validated for
configuration compatibility and otherwise ignored; they schedule no periodic
checks.

## Lifecycle

An enabled module starts at boot. The KernelSU switch and Action button control
the module and runtime together. If an update holds the controller lock, switch
events wait and then follow the current manager flags. Stop revokes automatic
recovery permission. Explicit Restart resumes the service. If an owned process
exits unexpectedly, recovery makes up to five attempts before requiring an
explicit Restart.

The KernelSU module list shows a static description. Open the dashboard for
the current Tailscale IPv4 address, backend state, and panel availability. It
also reports lifecycle, owned processes, interface and applicable routes,
upstream health warnings, preferences, and runtime versions.
Disabled reflects the manager setting. If a recorded process may still be alive
but its ownership cannot be confirmed, its component shows unknown. Check the
diagnostic before assuming shutdown completed.

Enable and Disable can change the manager setting even if startup or shutdown
fails. The dashboard checks the resulting state when the command returns.
If it times out or the dashboard still shows the last known state, refresh
before retrying the action.

Opening the official panel refreshes its status. The dashboard starts a stopped
panel on demand and opens it only when the module can verify that the panel
process owns the configured listener. If the panel shows unknown, check
`WEB_LISTEN` for a port conflict and restart the module after any change.

Large tailnets can exceed the 512 KiB status reply limit. Startup checks only
the local backend. The dashboard retries an oversized reply without peers and
shows native data-plane health as unknown when it cannot check peer routes.
Userspace health requires a running backend, the owned tunnel helper, its
interface and SOCKS listener, and the recorded route to `100.64.0.0/10`.
Local health checks cannot establish end-to-end peer connectivity.

Use the dashboard for warnings and recent logs. The daemon, web panel and
tunnel logs show the first message immediately. Consecutive matches after
redaction count as repeats even if the timestamps differ. The logger reports
the count every 100 repeats, when the message changes, or when the stream
closes. A forced shutdown can lose the pending count.

For full diagnostics, run the controller from a root shell.

```sh
/data/adb/modules/tailscale-ksu/control.sh diagnostics
```

Supported actions include `start`, `stop`, `restart`, `enable`, `disable`,
`toggle`, `status`, `status-json`, `logs`, `web-restart`, `web-stop` and `diagnostics`.
Diagnostics may contain device or network names.

## Tailscale commands

From a root shell, invoke the module's private launcher:

```sh
su
/data/adb/modules/tailscale-ksu/tailscale.sh status
/data/adb/modules/tailscale-ksu/tailscale.sh up
/data/adb/modules/tailscale-ksu/tailscale.sh ping my-server
```

The launcher selects the active module's engine, including separately applied
engine updates, and supplies the module socket. It preserves interactive input,
output, and exit codes, with no command timeout. Version leases protect files
used by a running command during updates and cleanup.

CLI calls do not start or enable the module. `version` and `help` work with the
module stopped; commands requiring the daemon report upstream connection errors
when it is unavailable. Use `control.sh start` or `control.sh restart` explicitly
when needed. Socket overrides (`--socket` or `-socket`) are rejected.

For a shorter command, define this function in your root shell or its startup
configuration:

```sh
tailscale() {
  /data/adb/modules/tailscale-ksu/tailscale.sh "$@"
}
```

The module does not edit shell configuration, install a global command, or add
a system mount. It retains `skip_mount` and does not configure SUSFS.

## Switching from another module

Stop and disable `magisk-tailscaled` or `kernelsu-tailscaled`, install
Tailscale for KSU and sign in again through the official panel. The module
uses its own data directory and leaves the other module's files untouched.
Keep the old module disabled while testing. Some versions
[delete their data on uninstall](https://github.com/ryukora/Magisk-Tailscaled/blob/v1.106.6.0/uninstall.sh#L1).

Upgrading an existing `tailscale-ksu` installation preserves its login and
configuration, including a login already copied by an earlier build.

- If the dashboard asks for **Enable**, choose it or run `control.sh enable`.
  This applies to completed imports awaiting activation and older stopped
  installations that had no login. Sign in if the panel asks.
- If installation reports **Unfinished identity import**, it leaves the
  previous controller and saved data in place. Finish the interrupted copy
  with the [previous version](https://github.com/Hubedge/Tailscale-KSU/blob/b8be7a5ffc6209549a7600a2044bba4383829ca7/docs/usage.md#legacy-migration)
  before retrying the upgrade. Do not delete `migration.pending` to bypass
  the check. It can contain the only complete copy of the login.
- To abandon an unfinished import and sign in afresh, stop and uninstall
  Tailscale for KSU. After confirming shutdown and removal, archive its entire
  `/data/adb/tailscale-ksu` directory under a different private name. Keep it
  accessible only to root. Then install the new ZIP and sign in.

## Data and uninstall

Persistent identity, configuration, and logs are separate from manager files.
Checked runtime generations live under `releases/`; `current` selects the active
generation and `previous` records the prior one. Successful module activation,
engine preparation or application, and boot remove unreferenced completed
versions. Cleanup retains both release pointers, engines selected by
`engine-current` and `engine-ready`, and versions still in use by module
commands or processes. A pending engine transaction defers cleanup until recovery
completes. Cleanup failures are reported without failing an otherwise successful
operation and are retried at the next opportunity. Temporary staging directories
are outside this cleanup policy.

Uninstall stops owned processes but preserves this module's data. If shutdown
fails, the uninstall script reports failure and retains its boot hook. Resolve
the reported problem and retry uninstall. To discard a login, first confirm
that the runtime has stopped, then manually remove
`/data/adb/tailscale-ksu`. Previous modules' data belongs to those modules and
is never purged by Tailscale for KSU.

## Module updates

Install module ZIPs through KernelSU Manager. Installation verifies and
activates the runtime automatically. If the dashboard still shows an update
pending reboot, reboot to let the manager finish applying it. The dashboard's
engine update action changes only the Tailscale engine.

When the service is set to run, the engine updater checks the backend before stopping
it. If the backend is starting or unavailable, retry once it settles. If the
backend was `Running` and fails to regain that state, the controller restores
the previous engine and saved identity. Re-enabling after an interrupted
update finishes recovery before starting the service. A stopped or disabled
service can update its engine without starting it.

A successful reinstall enables the service unless it is
[waiting for explicit Enable](#switching-from-another-module).
The installer replaces the manager files, dashboard, and boot hook before
switching runtimes. If this step fails, it restores the previous files and
leaves the running service in place. If a process record is ambiguous, the
upgrade stops before shutting down the service or its KernelSU switch listener.
If the candidate fails to start, rollback respects a previous Stop or Disable
and any newer disable flag.

KernelSU Manager uses the catalog-hosted update feed for `tailscale-ksu`. It
becomes available after the module is listed with a valid stable release.
Before listing, obtain packages from this project's GitHub releases.
