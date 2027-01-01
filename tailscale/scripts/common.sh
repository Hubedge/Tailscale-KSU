#!/system/bin/sh
# Android mksh, BusyBox ash, and the test shell support function-local variables.
# shellcheck disable=SC3043

SCRIPT_DIR=$(CDPATH='' cd -- "${SCRIPT_DIR:-${0%/*}}" 2>/dev/null && pwd -P)
BUNDLE_DIR=${BUNDLE_DIR:-${SCRIPT_DIR%/tailscale/scripts}}
MODDIR=${MODDIR:-/data/adb/modules/tailscale-ksu}
TS_DIR=${TS_DIR:-/data/adb/tailscale-ksu}
. "$BUNDLE_DIR/tailscale/scripts/engine-lib.sh"
CONFIG_DIR="$TS_DIR/config"
LOG_DIR="$TS_DIR/logs"
RUN_DIR="$TS_DIR/run"
STATE_FILE="$TS_DIR/tailscaled.state"
SOCKET_FILE="$RUN_DIR/tailscaled.sock"
TUNNEL_BIN="$BUNDLE_DIR/bin/hev-socks5-tunnel"
SCRIPT_DIR="$BUNDLE_DIR/tailscale/scripts"
LAUNCH_SCRIPT="$SCRIPT_DIR/tailscale-launch"
DAEMON_SCRIPT="$SCRIPT_DIR/tailscale-daemon"
WEB_SCRIPT="$SCRIPT_DIR/tailscale-web"
TUNNEL_SCRIPT="$SCRIPT_DIR/tailscale-tunnel"
PROCESS_SCRIPT="$SCRIPT_DIR/tailscale-process"
INOTIFY_SCRIPT="$SCRIPT_DIR/tailscale-inotify"
INOTIFY_HANDLER="$SCRIPT_DIR/tailscale-inotify-handler"
INOTIFY_PID="$RUN_DIR/inotifyd.pid"
KST_SERVICE_DIR=${KST_SERVICE_DIR:-/data/adb/service.d}
DAEMON_PID="$RUN_DIR/tailscaled.pid"
WEB_PID="$RUN_DIR/web.pid"
TUNNEL_PID="$RUN_DIR/tunnel.pid"
KST_SHELL=${KST_SHELL:-/system/bin/sh}
KST_BUSYBOX=${KST_BUSYBOX:-/data/adb/ksu/bin/busybox}
KST_LOCK_TIMEOUT=${KST_LOCK_TIMEOUT:-15}
KST_CLI_TIMEOUT=${KST_CLI_TIMEOUT:-3}
KST_START_TIMEOUT=${KST_START_TIMEOUT:-15}
KST_STOP_TIMEOUT=${KST_STOP_TIMEOUT:-3}
KST_STAGED_DIR=${KST_STAGED_DIR:-/data/adb/modules_update/tailscale-ksu}
export BUNDLE_DIR MODDIR TS_DIR KST_SHELL KST_BUSYBOX
umask 077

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
ANDROID_NATIVE=false

ensure_dirs() {
  mkdir -p "$TS_DIR" "$RUN_DIR" "$LOG_DIR" "$CONFIG_DIR" || return 1
  chmod 0700 "$TS_DIR" "$RUN_DIR" "$LOG_DIR" "$CONFIG_DIR"
}

flock_command() {
  # Android mksh closes exec-created descriptors unless each external call keeps them.
  local fd="$2"
  set -- flock "$@"
  if [ -x "$KST_BUSYBOX" ]; then set -- "$KST_BUSYBOX" "$@"; fi
  case "$fd" in
    4) "$@" 4>&4 ;;
    5) "$@" 5>&5 ;;
    6) "$@" 6>&6 ;;
    8) "$@" 8>&8 ;;
    9) "$@" 9>&9 ;;
    *) return 2 ;;
  esac
}

# Directory leases survive partial deletion without adding files to a bundle.
# Recheck the inode after locking: cleanup may have won the race to this path.
# FD 6 protects bundle readers; FD 5 protects engine users across exec and stop.
runtime_leases() {
  local expected actual
  exec 6<"$BUNDLE_DIR" || return 1
  flock_command -sn 6 || return 1
  expected=$(stat -Lc '%d:%i' "$BUNDLE_DIR") || return 1
  actual=$(stat -Lc '%d:%i' /proc/self/fd/6 6>&6) || return 1
  [ "$actual" = "$expected" ] || return 1
  engine_select || return 1
  exec 5<"$ENGINE_DIR" || return 1
  flock_command -sn 5 || return 1
  expected=$(stat -Lc '%d:%i' "$ENGINE_DIR") || return 1
  actual=$(stat -Lc '%d:%i' /proc/self/fd/5 5>&5) || return 1
  [ "$actual" = "$expected" ]
}

runtime_leases || { echo 'Runtime selection is unavailable or being pruned' >&2; exit 1; }
BIN_DIR="$ENGINE_DIR/bin"
TAILSCALE_BIN="$BIN_DIR/tailscale"
TAILSCALED_BIN="$BIN_DIR/tailscaled"

awk_command() {
  if [ -x "$KST_BUSYBOX" ]; then "$KST_BUSYBOX" awk "$@"; else command awk "$@"; fi
}

with_control_lock() (
  exec 8>&-
  ensure_dirs || exit 1
  local expected actual deadline wait_for_lock=false
  if [ "$1" = --wait ]; then wait_for_lock=true; shift; fi
  expected=$(stat -Lc '%d:%i' "$RUN_DIR/control.lock" 2>/dev/null)
  actual=$(stat -Lc '%d:%i' /proc/self/fd/9 2>/dev/null 9>&9)
  if [ "${KST_LOCK_HELD:-}" = 1 ] && [ -n "$expected" ] && [ "$actual" = "$expected" ]; then
    "$@" 9>&9
    exit $?
  fi
  unset KST_LOCK_HELD
  exec 9>"$RUN_DIR/control.lock" || exit 1
  if [ "$wait_for_lock" = true ]; then
    flock_command -x 9 || exit 1
  else
    deadline=$(($(date +%s) + KST_LOCK_TIMEOUT))
    until flock_command -n 9; do
      if [ "$(date +%s)" -ge "$deadline" ]; then
        echo 'Runtime control lock timed out' >&2
        exit 75
      fi
      sleep 0.1
    done
  fi
  KST_LOCK_HELD=1
  export KST_LOCK_HELD
  "$@" 9>&9
)

bounded() (
  local seconds="$1"
  shift
  exec 9>&- 8>&- 7>&-
  unset KST_LOCK_HELD
  if [ -x "$KST_BUSYBOX" ]; then exec "$KST_BUSYBOX" timeout -s KILL "$seconds" "$@" 6>&6 5>&5; fi
  exec timeout -s KILL "$seconds" "$@" 6>&6 5>&5
)

valid_number() {
  case "$1" in '' | *[!0-9]* | 0[0-9]*) return 1 ;; esac
  [ "${#1}" -le 6 ] && [ "$1" -ge "$2" ] && [ "$1" -le "$3" ]
}

valid_loopback() {
  case "$1" in 127.0.0.1:*) valid_number "${1#*:}" 1 65535 ;; *) return 1 ;; esac
}

parse_config() {
  # Function-local values keep a failed reload from changing the live settings.
  # Every snapshot starts from defaults, including keys omitted by the file.
  local MODE=native TUN_NAME=tailscale0 TAILSCALE_PORT=41641
  local WEB_LISTEN=127.0.0.1:8088 SOCKS_LISTEN=127.0.0.1:1055
  local CONTROL_PROXY='' DEVICE_HOSTNAME='' RESTART_BACKOFF_MAX=60
  local WEB_AUTOSTART=false NETFILTER_MODE=off
  local ENABLE_PORTLIST=false ENABLE_TUNDEVSTATS=false
  local line key value
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in '' | \#*) continue ;; *=*) ;; *) CONFIG_ERROR='Malformed configuration line'; return 1 ;; esac
    key=${line%%=*}
    value=${line#*=}
    case "$key" in
      MODE) case "$value" in native | userspace) MODE=$value ;; *) CONFIG_ERROR='Invalid MODE'; return 1 ;; esac ;;
      TUN_NAME) case "$value" in '' | *[!a-zA-Z0-9_.-]*) CONFIG_ERROR='Invalid TUN_NAME'; return 1 ;; esac
        [ "${#value}" -le 15 ] || { CONFIG_ERROR='TUN_NAME exceeds interface limit'; return 1; }; TUN_NAME=$value ;;
      TAILSCALE_PORT) valid_number "$value" 1 65535 || { CONFIG_ERROR='Invalid TAILSCALE_PORT'; return 1; }; TAILSCALE_PORT=$value ;;
      WEB_LISTEN) valid_loopback "$value" || { CONFIG_ERROR='Invalid loopback WEB_LISTEN'; return 1; }; WEB_LISTEN=$value ;;
      WEB_AUTOSTART) case "$value" in true | false) WEB_AUTOSTART=$value ;; *) CONFIG_ERROR='Invalid WEB_AUTOSTART'; return 1 ;; esac ;;
      NETFILTER_MODE) case "$value" in off | on) NETFILTER_MODE=$value ;; *) CONFIG_ERROR='Invalid NETFILTER_MODE'; return 1 ;; esac ;;
      ENABLE_PORTLIST) case "$value" in true | false) ENABLE_PORTLIST=$value ;; *) CONFIG_ERROR='Invalid ENABLE_PORTLIST'; return 1 ;; esac ;;
      ENABLE_TUNDEVSTATS) case "$value" in true | false) ENABLE_TUNDEVSTATS=$value ;; *) CONFIG_ERROR='Invalid ENABLE_TUNDEVSTATS'; return 1 ;; esac ;;
      SOCKS_LISTEN) valid_loopback "$value" || { CONFIG_ERROR='Invalid loopback SOCKS_LISTEN'; return 1; }; SOCKS_LISTEN=$value ;;
      CONTROL_PROXY)
        case "$value" in '') ;; http://127.0.0.1:* | socks5://127.0.0.1:*)
          valid_loopback "${value#*://}" || { CONFIG_ERROR='Invalid loopback CONTROL_PROXY'; return 1; } ;;
          *) CONFIG_ERROR='Invalid loopback CONTROL_PROXY'; return 1 ;; esac
        CONTROL_PROXY=$value ;;
      DEVICE_HOSTNAME) case "$value" in *[!a-zA-Z0-9_.\ -]*) CONFIG_ERROR='Invalid DEVICE_HOSTNAME'; return 1 ;; esac
        [ "${#value}" -le 63 ] || { CONFIG_ERROR='DEVICE_HOSTNAME exceeds DNS label limit'; return 1; }; DEVICE_HOSTNAME=$value ;;
      # Retired polling settings remain valid in existing configuration files.
      SUPERVISOR_INTERVAL) valid_number "$value" 1 300 || { CONFIG_ERROR='Invalid SUPERVISOR_INTERVAL'; return 1; } ;;
      SUMMARY_INTERVAL) valid_number "$value" 60 3600 || { CONFIG_ERROR='Invalid SUMMARY_INTERVAL'; return 1; } ;;
      RESTART_BACKOFF_MAX) valid_number "$value" 1 300 || { CONFIG_ERROR='Invalid RESTART_BACKOFF_MAX'; return 1; }; RESTART_BACKOFF_MAX=$value ;;
      *) CONFIG_ERROR='Unknown configuration key'; return 1 ;;
    esac
  done
  CONFIG_VALUES="$MODE
$TUN_NAME
$TAILSCALE_PORT
$WEB_LISTEN
$SOCKS_LISTEN
$CONTROL_PROXY
$DEVICE_HOSTNAME
$RESTART_BACKOFF_MAX
$WEB_AUTOSTART
$NETFILTER_MODE
$ENABLE_PORTLIST
$ENABLE_TUNDEVSTATS"
}

load_config() {
  local config="$CONFIG_DIR/module.conf" android_native=false CONFIG_VALUES
  CONFIG_ERROR=
  [ -f "$config" ] || config="$BUNDLE_DIR/tailscale/config/module.conf"
  [ -f "$config" ] || { CONFIG_ERROR='Configuration file is missing'; return 1; }
  parse_config < "$config" || { CONFIG_ERROR=${CONFIG_ERROR:-'Cannot read configuration file'}; return 1; }
  # Classify native mode before committing this configuration snapshot. A
  # failed probe must not silently skip netfilter preparation during recovery.
  case "$CONFIG_VALUES" in
    native*)
      if is_android_runtime; then
        android_native=true
      elif [ "$?" != 1 ]; then
        CONFIG_ERROR='Cannot determine Android runtime for native networking'
        return 1
      fi ;;
  esac
  {
    IFS= read -r MODE; IFS= read -r TUN_NAME; IFS= read -r TAILSCALE_PORT
    IFS= read -r WEB_LISTEN; IFS= read -r SOCKS_LISTEN; IFS= read -r CONTROL_PROXY
    IFS= read -r DEVICE_HOSTNAME; IFS= read -r RESTART_BACKOFF_MAX
    IFS= read -r WEB_AUTOSTART; IFS= read -r NETFILTER_MODE
    IFS= read -r ENABLE_PORTLIST; IFS= read -r ENABLE_TUNDEVSTATS
  } <<EOF
$CONFIG_VALUES
EOF
  ANDROID_NATIVE=$android_native
  # Official Linux binaries otherwise mark sockets into main, which Android
  # commonly leaves without a default route. Let upstream discover and bind
  # the actual outbound interface rather than copying Android routes.
  if [ "$ANDROID_NATIVE" = true ]; then
    export TS_FORCE_LINUX_BIND_TO_DEVICE=true
  else
    unset TS_FORCE_LINUX_BIND_TO_DEVICE
  fi
  return 0
}

redact() { awk_command -f "$SCRIPT_DIR/log-filter.awk"; }

log_size() {
  if [ -f "$1" ]; then stat -Lc %s "$1" 2>/dev/null; else printf '0\n'; fi
}

log() {
  local level="$1" file="$LOG_DIR/supervisor.log"
  shift
  [ -d "$LOG_DIR" ] || mkdir -p "$LOG_DIR" || return 1
  printf '%s [%s] %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$level" "$*" |
    LC_ALL=C awk_command -v destination="$file" -v initial_size="$(log_size "$file")" -f "$SCRIPT_DIR/log-filter.awk"
}

read_pid() {
  local pid
  [ -r "$1" ] || return 1
  IFS= read -r pid < "$1" || return 1
  case "$pid" in '' | *[!0-9]*) return 1 ;; esac
  [ "$pid" -gt 1 ] || return 1
  printf '%s\n' "$pid"
}

read_process_starttime() {
  local stat rest state skip start
  PROCESS_STARTTIME=
  IFS= read -r stat < "/proc/$1/stat" 2>/dev/null || return 1
  # comm may contain spaces or parentheses; strip through the last closing ).
  rest=${stat##*) }
  [ "$rest" != "$stat" ] || return 1
  read -r state skip skip skip skip skip skip skip skip skip skip skip skip skip skip skip skip skip skip start skip <<EOF
$rest
EOF
  case "$state" in Z|X) return 1 ;; esac
  case "$start" in ''|*[!0-9]*) return 1 ;; esac
  PROCESS_STARTTIME=$start
}

process_starttime() { read_process_starttime "$1" && printf '%s\n' "$PROCESS_STARTTIME"; }

process_arguments() (
  # Toybox tr can spin on a read error when the process exits mid-read. Use
  # one bounded reader instead of an unbounded tr/grep pipeline. The reader
  # also drops the controller's locks before inspecting procfs.
  exec 9>&- 8>&-
  unset KST_LOCK_HELD
  KST_PROCESS_IDENTITY=$2
  KST_PROCESS_ARGUMENT=$3
  export KST_PROCESS_IDENTITY KST_PROCESS_ARGUMENT
  if [ -x "$KST_BUSYBOX" ]; then
    bounded 1 "$KST_BUSYBOX" awk -f "$SCRIPT_DIR/process-args.awk" "/proc/$1/cmdline"
  else
    bounded 1 awk -f "$SCRIPT_DIR/process-args.awk" "/proc/$1/cmdline"
  fi
)

pid_matches() {
  local pid="$1" expected="$2" required_arg="${3:-}" start="${4:-}" executable="${5:-}" inode="${6:-}" current arguments actual_executable
  case "$pid" in '' | *[!0-9]*) return 1 ;; esac
  [ -r "/proc/$pid/cmdline" ] || return 1
  current=$(process_starttime "$pid") || return 1
  if [ -n "$start" ]; then [ "$current" = "$start" ] || return 1; fi
  if [ -n "$executable" ]; then
    actual_executable=$(readlink "/proc/$pid/exe") || return 1
    if [ "$actual_executable" != "$executable" ]; then
      # Root managers atomically replace BusyBox during normal operation. Linux
      # then appends this suffix to the old executable's /proc symlink. The
      # running process has not changed: retain starttime, argv and inode checks.
      [ -n "$start" ] && [ "$actual_executable" = "$executable (deleted)" ] || return 1
    fi
    [ -n "$inode" ] || return 1
    [ "$(stat -Lc '%d:%i' "/proc/$pid/exe" 2>/dev/null)" = "$inode" ] || return 1
  fi
  arguments=$(process_arguments "$pid" "$expected" "$required_arg" 2>/dev/null) || return 1
  case "$arguments" in
    '1 1') ;;
    '0 1') [ "$(readlink "/proc/$pid/exe" 2>/dev/null)" = "$(readlink -f "$expected")" ] || return 1 ;;
    *) return 1 ;;
  esac
  # Do not accept a process that vanished or changed identity during the read.
  [ "$(process_starttime "$pid")" = "$current" ]
}

write_pid() {
  local pid_file="$1" pid="$2" expected="$3" required_arg="${4:-}" original_start="${5:-}" start executable inode count=0
  while ! pid_matches "$pid" "$expected" "$required_arg" "$original_start"; do
    [ "$count" -lt 20 ] || return 1
    sleep 0.05
    count=$((count + 1))
  done
  start=$(process_starttime "$pid")
  executable=$(readlink "/proc/$pid/exe")
  inode=$(stat -Lc '%d:%i' "/proc/$pid/exe" 2>/dev/null)
  [ -n "$start" ] && [ -n "$executable" ] && [ -n "$inode" ] || return 1
  [ -z "$original_start" ] || [ "$start" = "$original_start" ] || return 1
  pid_matches "$pid" "$expected" "$required_arg" "$start" "$executable" "$inode" || return 1
  printf '%s\n' "$pid" "$start" "$executable" "$expected" "$required_arg" "$inode" > "$pid_file.new"
  mv -f "$pid_file.new" "$pid_file"
}

owned_alive() {
  local file="$1" expected="$2" required="${3:-}" pid start executable identity recorded_arg inode
  [ -r "$file" ] || return 1
  {
    IFS= read -r pid && IFS= read -r start && IFS= read -r executable &&
    IFS= read -r identity && IFS= read -r recorded_arg && IFS= read -r inode
  } < "$file" || return 1
  case "$start" in '' | *[!0-9]*) return 1 ;; esac
  [ -n "$executable" ] && [ "$identity" = "$expected" ] && [ "$recorded_arg" = "$required" ] || return 1
  pid_matches "$pid" "$expected" "$required" "$start" "$executable" "$inode"
}

record_process_gone() {
  local file="$1" pid recorded snapshot state current
  [ -e "$file" ] || return 0
  pid=$(read_pid "$file") || return 1
  [ -d "/proc/$pid" ] || return 0
  recorded=$(sed -n '2p' "$file")
  # A failed identity check is not proof of exit. Retain ambiguous live records.
  # shellcheck disable=SC2016
  snapshot=$(sed 's/^.*) //' "/proc/$pid/stat" 2>/dev/null | awk_command '{print $1, $20}')
  # The process may exit while procfs is being read, leaving no or stale data.
  [ -d "/proc/$pid" ] || return 0
  state=${snapshot%% *}
  current=${snapshot#* }
  case "$state" in Z | X) return 0 ;; esac
  case "$recorded" in '' | *[!0-9]*) return 1 ;; esac
  case "$current" in '' | *[!0-9]*) return 1 ;; esac
  [ "$current" != "$recorded" ]
}

stop_owned() {
  local file="$1" expected="$2" required="${3:-}" pid deadline count=0 name
  name=${file##*/}
  cancel_pending_background "${name%.pid}" || return 1
  if owned_alive "$file" "$expected" "$required"; then
    pid=$(read_pid "$file")
    kill -TERM "$pid" 2>/dev/null || true
    deadline=$(($(date +%s) + KST_STOP_TIMEOUT))
    while owned_alive "$file" "$expected" "$required" && [ "$(date +%s)" -lt "$deadline" ]; do sleep 0.1; done
    if owned_alive "$file" "$expected" "$required"; then
      kill -KILL "$pid" 2>/dev/null || true
      while owned_alive "$file" "$expected" "$required" && [ "$count" -lt 10 ]; do
        sleep 0.05
        count=$((count + 1))
      done
      if owned_alive "$file" "$expected" "$required"; then
        log ERROR 'Owned process survived bounded stop; ownership record retained'
        return 1
      fi
    fi
  fi
  if ! record_process_gone "$file"; then
    log ERROR "Process identity unresolved; retained ${file##*/} and blocked replacement"
    return 1
  fi
  rm -f "$file"
}

cancel_background() {
  local handoff="$1" pid start count=0
  [ -d "$handoff" ] || return 0
  # This private, per-attempt record remains valid across the launcher's exec.
  { IFS= read -r pid && IFS= read -r start; } < "$handoff/owner" 2>/dev/null || pid=
  # Revocation also covers a setsid wrapper that has not reached the launcher.
  : > "$handoff/cancelled" || return 1
  case "$pid:$start" in *[!0-9:]*|:*|*:) rm -rf "$handoff"; return $? ;; esac
  while [ "$pid" -gt 1 ] && read_process_starttime "$pid" && [ "$PROCESS_STARTTIME" = "$start" ]; do
    if [ "$count" -ge 10 ]; then
      log ERROR 'Cancelled background process is still alive; retained launch ownership'
      return 1
    fi
    kill -KILL "$pid" 2>/dev/null || true
    sleep 0.05
    count=$((count + 1))
  done
  if ! record_process_gone "$handoff/owner"; then
    log ERROR 'Cancelled background identity is unresolved; retained launch ownership'
    return 1
  fi
  rm -rf "$handoff"
}

cancel_pending_background() {
  local handoff
  for handoff in "$RUN_DIR/$1.launch."*; do
    [ -d "$handoff" ] || continue
    cancel_background "$handoff" || return 1
  done
}

spawn_background() {
  local name="$1" mode="$2" stream="$3" handoff deadline pid start
  shift 3
  LAUNCHED_HANDOFF=
  cancel_pending_background "$name" || return 1
  handoff=$(mktemp -d "$RUN_DIR/$name.launch.XXXXXX") || return 1
  (exec 9>&- 8>&- 7>&-; unset KST_LOCK_HELD; trap '' HUP
    exec "$KST_SHELL" "$LAUNCH_SCRIPT" "$name" "$mode" "$stream" "$handoff" "$@"
  ) </dev/null >/dev/null 2>&1 &
  # setsid may fork when its caller is a process-group leader. The launcher
  # reports its final PID instead of assuming that $! still owns the command.
  deadline=$(($(date +%s) + KST_START_TIMEOUT))
  while [ ! -f "$handoff/ready" ]; do
    if [ "$(date +%s)" -ge "$deadline" ]; then
      cancel_background "$handoff"
      log ERROR "Background launcher timed out: $name"
      return 1
    fi
    sleep 0.05
  done
  if ! { IFS= read -r pid && IFS= read -r start; } < "$handoff/owner" ||
    ! pid_matches "$pid" "$LAUNCH_SCRIPT" "$handoff" "$start"; then
    cancel_background "$handoff"
    return 1
  fi
  # The final PID is now owned even if opening a FIFO or exec later stalls.
  if ! : > "$handoff/accepted"; then
    cancel_background "$handoff"
    return 1
  fi
  LAUNCHED_HANDOFF=$handoff
}

# A launcher's argv can include the eventual command while it waits on a FIFO.
# Wait for the old argv to disappear before write_pid verifies the new identity.
wait_for_exec() {
  local arguments count=0
  while [ "$count" -lt 20 ]; do
    arguments=$(process_arguments "$@" 2>/dev/null) || return 1
    [ "$arguments" = '1 1' ] || return 0
    sleep 0.05
    count=$((count + 1))
  done
  return 1
}

record_background() {
  local handoff="$1" record="$2" identity="$3" required="${4:-}" pid start
  { IFS= read -r pid && IFS= read -r start; } < "$handoff/owner" || return 1
  if wait_for_exec "$pid" "$LAUNCH_SCRIPT" "$handoff" &&
    write_pid "$record" "$pid" "$identity" "$required" "$start"; then
    rm -rf "$handoff"
    return 0
  fi
  cancel_background "$handoff"
  return 1
}

launch_log_writer() {
  local name="$1" fifo="$2" filter="$3" file="$LOG_DIR/$1.log"
  set -- awk -v persistent=1 -v destination="$file" -v initial_size="$(log_size "$file")" -f "$filter"
  if [ -x "$KST_BUSYBOX" ]; then set -- "$KST_BUSYBOX" "$@"; fi
  LC_ALL=C spawn_background "$name-log" input "$fifo" "$@"
}

launch_logged() {
  local name="$1" record="$2" identity="$3" required="$4" fifo logger_handoff child_handoff deadline filter
  shift 4
  filter="$SCRIPT_DIR/log-filter.awk"
  stop_process_parent "$name" || return 1
  fifo="$RUN_DIR/$name.fifo"
  stop_owned "$record" "$identity" "$required" || return 1
  stop_owned "$RUN_DIR/$name-log.pid" "$filter" || return 1
  rm -f "$fifo"
  mkfifo -m 0600 "$fifo" || return 1
  launch_log_writer "$name" "$fifo" "$filter" || return 1
  logger_handoff=$LAUNCHED_HANDOFF
  if ! spawn_background "$name" quiet /dev/null "$KST_SHELL" "$PROCESS_SCRIPT" "$name" "$fifo" "$record" "$identity" "$required" "${KST_PROCESS_RECOVERY:-true}" "$@"; then
    cancel_background "$logger_handoff" && rm -f "$fifo"
    return 1
  fi
  child_handoff=$LAUNCHED_HANDOFF
  if ! record_background "$child_handoff" "$RUN_DIR/$name-parent.pid" "$PROCESS_SCRIPT" "$name" ||
    ! record_background "$logger_handoff" "$RUN_DIR/$name-log.pid" "$filter"; then
    cancel_background "$child_handoff"
    cancel_background "$logger_handoff"
    stop_process_parent "$name"
    stop_owned "$record" "$identity" "$required"
    stop_logger "$name"
    return 1
  fi
  deadline=$(($(date +%s) + KST_START_TIMEOUT))
  until owned_alive "$record" "$identity" "$required"; do
    if ! owned_alive "$RUN_DIR/$name-parent.pid" "$PROCESS_SCRIPT" "$name" ||
      [ "$(date +%s)" -ge "$deadline" ]; then
      stop_process_parent "$name"
      stop_owned "$record" "$identity" "$required"
      stop_logger "$name"
      return 1
    fi
    sleep 0.05
  done
}

stop_process_parent() {
  rm -f "$RUN_DIR/$1-committed" "$RUN_DIR/$1-recovery-failure"
  stop_owned "$RUN_DIR/$1-parent.pid" "$PROCESS_SCRIPT" "$1"
}

commit_process() {
  read_pid "$RUN_DIR/$1-parent.pid" > "$RUN_DIR/$1-committed"
}

inotify_health() { owned_alive "$INOTIFY_PID" "$INOTIFY_HANDLER" "$MODDIR"; }
inotify_stop() { stop_owned "$INOTIFY_PID" "$INOTIFY_HANDLER" "$MODDIR"; }
inotify_start() {
  inotify_health && return 0
  inotify_stop || return 1
  [ -f "$RUN_DIR/module-state" ] || remember_module_state
  spawn_background inotifyd quiet /dev/null "$KST_SHELL" "$INOTIFY_SCRIPT" || return 1
  record_background "$LAUNCHED_HANDOFF" "$INOTIFY_PID" "$INOTIFY_HANDLER" "$MODDIR"
}

remember_module_state() {
  # While applying a switch, remember the transition being handled. Sampling
  # the flags again could consume the next queued event before acting on it.
  local state="${1:-}"
  if [ -z "$state" ]; then
    if module_disabled; then state=disabled; else state=enabled; fi
  fi
  printf '%s\n' "$state" > "$RUN_DIR/module-state"
}

stop_logger() {
  stop_owned "$RUN_DIR/$1-log.pid" "$SCRIPT_DIR/log-filter.awk" || return 1
  rm -f "$RUN_DIR/$1.fifo"
}

json_read() { awk_command -v action="$1" -f "$SCRIPT_DIR/json.awk"; }

json_escape() {
  # shellcheck disable=SC2016
  printf '%s' "$1" | awk_command 'BEGIN {ORS=""} {if (NR>1) printf "\\n"; gsub(/\\/,"\\\\"); gsub(/"/,"\\\""); gsub(/\t/,"\\t"); gsub(/\r/,"\\r"); printf "%s",$0}'
}

cli_json() (
  local action="$1" file size result=0
  shift
  ensure_dirs || exit 1
  file=$(mktemp "$RUN_DIR/query.XXXXXX") || exit 1
  trap 'rm -f "$file"' EXIT HUP INT TERM
  # Raw replies have a disk cap and timeout. Raw prefs never leave this scope.
  (ulimit -f 1024; bounded "$KST_CLI_TIMEOUT" "$TAILSCALE_BIN" --socket="$SOCKET_FILE" "$@" > "$file" 2>/dev/null) || result=$?
  # Reserve exit 2 for oversized replies, including a writer cut off at the
  # file limit. Callers can retry a smaller query without retrying timeouts.
  size=$(wc -c < "$file") || exit 1
  if [ "$size" -gt 524288 ] || { [ "$size" -eq 524288 ] && [ "$result" != 0 ]; }; then exit 2; fi
  [ "$result" = 0 ] && json_read "$action" < "$file" || exit 1
)

# Readiness and engine transitions only need the local backend. A peer list can
# exceed the bounded JSON reader even when the daemon is fully operational.
backend_status() { TAILSCALE_BIN="$1" cli_json backend status --json --peers=false; }
socket_ready() { [ -S "$SOCKET_FILE" ] && backend_status "$TAILSCALE_BIN" >/dev/null 2>&1; }

verify_android_netfilter() {
  local expected=0 prefs current
  [ "$NETFILTER_MODE" != on ] || expected=2
  prefs=$(cli_json prefs debug prefs) || return 1
  current=$(printf '%s' "$prefs" | json_read netfilter-mode) || return 1
  [ "$current" = "$expected" ]
}

apply_android_netfilter() {
  bounded "$KST_CLI_TIMEOUT" "$TAILSCALE_BIN" --socket="$SOCKET_FILE" set --netfilter-mode="$NETFILTER_MODE" >/dev/null 2>&1 &&
    verify_android_netfilter
}

add_userspace_route() {
  # Add only our explicit userspace route; never replace an existing route.
  bounded 1 ip route add 100.64.0.0/10 dev "$TUN_NAME" metric 5 >/dev/null 2>&1 || return 1
  printf '%s\n' "$TUN_NAME" > "$RUN_DIR/userspace-route"
}

remove_userspace_route() {
  local owned_tun
  # Recorded creation, not current config, establishes route cleanup ownership.
  if [ -r "$RUN_DIR/userspace-route" ]; then
    owned_tun=$(cat "$RUN_DIR/userspace-route")
    case "$owned_tun" in '' | *[!a-zA-Z0-9_.-]*) ;; *)
      bounded 1 ip route del 100.64.0.0/10 dev "$owned_tun" metric 5 >/dev/null 2>&1 || true ;;
    esac
    rm -f "$RUN_DIR/userspace-route"
  fi
}

tcp_ready() {
  local host="${1%:*}" port="${1##*:}"
  if [ -x "$KST_BUSYBOX" ]; then
    bounded 1 "$KST_BUSYBOX" nc -z -w 1 "$host" "$port" </dev/null >/dev/null 2>&1
  else
    bounded 1 nc -z -w 1 "$host" "$port" </dev/null >/dev/null 2>&1
  fi
}

module_disabled() { [ -f "$MODDIR/disable" ] || [ -f "$MODDIR/remove" ]; }

# Older installations can still have an unfinished import. Leave its files
# and controller intact so the user can resolve it before upgrading.
identity_ready() {
  if [ -e "$TS_DIR/migration.pending" ] || [ -L "$TS_DIR/migration.pending" ]; then
    echo 'Unfinished identity import. Resolve it with the previous version before upgrading.' >&2
    return 1
  fi
  [ ! -L "$STATE_FILE" ] || { echo 'Symlinked Tailscale identity refused' >&2; return 1; }
  if { [ -f "$TS_DIR/migration-origin" ] || [ -f "$TS_DIR/migration-awaiting-enable" ]; } && [ ! -f "$STATE_FILE" ]; then
    echo 'Previously imported Tailscale identity is missing' >&2
    return 1
  fi
}

awaiting_enable() {
  [ -e "$TS_DIR/awaiting-enable" ] || [ -L "$TS_DIR/awaiting-enable" ] ||
    [ -e "$TS_DIR/migration-awaiting-enable" ] || [ -L "$TS_DIR/migration-awaiting-enable" ]
}

daemon_running() { owned_alive "$DAEMON_PID" "$TAILSCALED_BIN" "--socket=$SOCKET_FILE"; }
web_running() { owned_alive "$WEB_PID" "$TAILSCALE_BIN" "--socket=$SOCKET_FILE"; }

# The PID record authenticates the CLI and its daemon socket. Check the
# listener separately so an edited configuration or a port collision cannot
# direct the dashboard to an unrelated loopback service.
web_listener_ready() {
  local pid port address inode fd
  pid=$(read_pid "$WEB_PID") || return 1
  port=${WEB_LISTEN#127.0.0.1:}
  valid_number "$port" 1 65535 || return 1
  [ "$(process_arguments "$pid" "$TAILSCALE_BIN" "--listen=$WEB_LISTEN" 2>/dev/null)" = '1 1' ] || return 1
  # /proc/PID/net/tcp lists the whole network namespace. Match the single
  # IPv4 LISTEN socket for 127.0.0.1 to an open descriptor of this process.
  address=$(printf '0100007F:%04X' "$port") || return 1
  # shellcheck disable=SC2016
  inode=$(awk_command -v address="$address" '
    $2 == address && $4 == "0A" { found++; inode=$10 }
    END { if (found != 1 || inode !~ /^[1-9][0-9]*$/) exit 1; print inode }
  ' "/proc/$pid/net/tcp" 2>/dev/null) || return 1
  for fd in /proc/"$pid"/fd/*; do
    [ -S "$fd" ] || continue
    [ "$(readlink "$fd" 2>/dev/null)" = "socket:[$inode]" ] || continue
    tcp_ready "$WEB_LISTEN" && web_running
    return $?
  done
  return 1
}

web_requested() {
  local requested
  if [ -f "$RUN_DIR/web-wanted" ]; then
    IFS= read -r requested < "$RUN_DIR/web-wanted" || return 1
    [ "$requested" = 1 ]
  else
    [ "$WEB_AUTOSTART" = true ]
  fi
}

set_lifecycle() {
  printf '%s\n' "$1" > "$RUN_DIR/lifecycle.new"
  mv -f "$RUN_DIR/lifecycle.new" "$RUN_DIR/lifecycle"
}

diagnostic() {
  [ -z "${DIAGNOSTICS:-}" ] || DIAGNOSTICS="$DIAGNOSTICS,"
  DIAGNOSTICS="$DIAGNOSTICS{\"code\":\"$1\",\"severity\":\"$2\",\"message\":\"$(json_escape "$3")\"}"
}

is_android_runtime() {
  local sdk
  # Android's system files remain identifiable even if getprop is unavailable
  # or the property service is slow. Other hosts can expose getprop via PATH.
  if [ -x /system/bin/getprop ] || [ -x /system/bin/sh ]; then return 0; fi
  command -v getprop >/dev/null 2>&1 || return 1
  sdk=$(bounded 1 getprop ro.build.version.sdk absent 2>/dev/null) || return 2
  case "$sdk" in
    absent) return 1 ;;
    '' | 0* | *[!0-9]*) return 2 ;;
    *) return 0 ;;
  esac
}

android_login_diagnostics() {
  [ "$ANDROID_NATIVE" = true ] || return 0

  if [ -f "$LOG_DIR/tailscaled.log" ] && tail -c 32768 "$LOG_DIR/tailscaled.log" 2>/dev/null |
      grep -F 'on [::1]:53' >/dev/null 2>&1; then
    diagnostic android-resolver-unavailable error 'Android DNS resolution is unavailable; verify the bundled engine and dnsproxyd access'
  fi
  # Native Android sockets use SO_BINDTODEVICE, not the bypass mark. Testing
  # the unused marked path here would diagnose a route the daemon never uses.
}

backend_running() {
  local backend
  DATA_PLANE=unknown
  backend=$(printf '%s' "$1" | json_read backend) || return 1
  case "$backend" in
    NeedsLogin) diagnostic login-required info 'Tailscale login is required'; android_login_diagnostics; return 1 ;;
    NeedsMachineAuth) diagnostic approval-required info 'Device approval is required'; android_login_diagnostics; return 1 ;;
    NoState | Starting) diagnostic backend-starting info 'Tailscale is starting'; return 1 ;;
    Stopped) diagnostic backend-stopped info 'Tailscale is stopped'; return 1 ;;
    Running) ;;
    *) diagnostic backend-unknown warning 'Backend state is not recognized'; return 1 ;;
  esac
}

native_health() {
  local status="$1" peers_omitted="${2:-false}" addresses own_ips address peers peer route deadline
  [ "$peers_omitted" = false ] || return 1
  DATA_PLANE=stopped
  if ! bounded 1 ip link show dev "$TUN_NAME" >/dev/null 2>&1; then
    diagnostic native-interface-missing error 'Native Tailscale interface is missing'; return 1
  fi
  addresses=$(bounded 1 ip -o address show dev "$TUN_NAME" 2>/dev/null) || {
    DATA_PLANE=unknown; diagnostic native-address-query warning 'Native address query failed'; return 1;
  }
  own_ips=$(printf '%s' "$status" | json_read ips) || {
    DATA_PLANE=unknown; diagnostic native-address-query warning 'Cannot read assigned Tailscale addresses'; return 1
  }
  [ -n "$own_ips" ] || { diagnostic native-address-missing error 'Backend has no assigned Tailscale address'; return 1; }
  for address in $own_ips; do
    # shellcheck disable=SC2016
    printf '%s\n' "$addresses" | awk_command -v expected="$address" '{for(i=1;i<=NF;i++) if(index($i,expected "/")==1) found=1} END {exit !found}' || {
      diagnostic native-address-missing error 'An assigned Tailscale address is missing from the native interface'; return 1;
    }
  done
  peers=$(printf '%s' "$status" | json_read peer-ips) || {
    DATA_PLANE=unknown; diagnostic native-peer-query warning 'Cannot read peer addresses for route inspection'; return 1
  }
  deadline=$(($(date +%s) + KST_CLI_TIMEOUT))
  for peer in $peers; do
    if [ "$(date +%s)" -ge "$deadline" ]; then
      DATA_PLANE=unknown; diagnostic native-route-timeout warning 'Peer route inspection exceeded its time budget'; return 1
    fi
    route=$(bounded 1 ip route get "$peer" 2>/dev/null) || {
      DATA_PLANE=unknown; diagnostic native-route-query warning 'Peer route query failed'; return 1
    }
    # shellcheck disable=SC2016
    printf '%s\n' "$route" | awk_command -v dev="$TUN_NAME" '{for(i=1;i<NF;i++) if($i=="dev" && $(i+1)==dev) found=1} END {exit !found}' || {
      diagnostic native-route-missing error 'A peer route does not resolve to the native Tailscale interface'; return 1;
    }
  done
  DATA_PLANE=running
}

# Startup and recovery need this check before installing the route. The
# backend can still be waiting for login when the helper becomes ready.
userspace_helper_ready() {
  owned_alive "$TUNNEL_PID" "$TUNNEL_BIN" &&
    bounded 1 ip link show dev "$TUN_NAME" >/dev/null 2>&1 &&
    tcp_ready "$SOCKS_LISTEN"
}

userspace_route_ready() {
  local routes
  if [ "$(cat "$RUN_DIR/userspace-route" 2>/dev/null)" != "$TUN_NAME" ]; then
    DATA_PLANE=unknown
    diagnostic userspace-route-unowned warning 'No userspace route ownership record matches the configured interface'
    return 1
  fi
  routes=$(bounded 1 ip route show 100.64.0.0/10 2>/dev/null) || {
    DATA_PLANE=unknown; diagnostic userspace-route-query warning 'Userspace route query failed'; return 1
  }
  # shellcheck disable=SC2016
  printf '%s\n' "$routes" | awk_command -v dev="$TUN_NAME" '
    $1=="100.64.0.0/10" {
      iface=metric=0
      for(i=2;i<NF;i++) {
        if($i=="dev" && $(i+1)==dev) iface=1
        if($i=="metric" && $(i+1)=="5") metric=1
      }
      if(iface && metric) found=1
    }
    END {exit !found}' || {
    DATA_PLANE=stopped
    diagnostic userspace-route-missing error 'The recorded userspace route is missing from the configured interface'
    return 1
  }
}

data_plane_health() {
  backend_running "$1" || return 1
  if [ "$MODE" = native ]; then native_health "$@"; return $?; fi
  if ! userspace_helper_ready; then
    if record_process_gone "$TUNNEL_PID"; then DATA_PLANE=stopped; fi
    diagnostic userspace-not-ready warning 'Cannot confirm userspace helper, interface, or SOCKS listener readiness'
    return 1
  fi
  userspace_route_ready || return 1
  DATA_PLANE=running
}
