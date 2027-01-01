#!/system/bin/sh

kst_stop_generation() (
  old=$1
  # beta.1's own process checks reject BusyBox after manager replacement.
  # Use the new checker and the old generation's exact script/binary paths.
  # Pause recovery first; the old controller still owns route/socket cleanup.
  if [ -f "$old/tailscale/scripts/tailscale-inotify" ]; then
    printf '0\n' > "$RUN_DIR/wanted" || exit 1
    stop_owned "$INOTIFY_PID" "$old/tailscale/scripts/tailscale-inotify-handler" "$MODDIR" || exit 1
    old_engine=$(BUNDLE_DIR="$old" engine_select && printf '%s\n' "$ENGINE_DIR") || exit 1
    for name in notify web tunnel tailscaled; do
      rm -f "$RUN_DIR/$name-committed"
      stop_owned "$RUN_DIR/$name-parent.pid" "$old/tailscale/scripts/tailscale-process" "$name" || exit 1
      case "$name" in
        notify|web) stop_owned "$RUN_DIR/$name.pid" "$old_engine/bin/tailscale" "--socket=$SOCKET_FILE" || exit 1 ;;
        tunnel) stop_owned "$TUNNEL_PID" "$old/bin/hev-socks5-tunnel" || exit 1 ;;
        tailscaled) stop_owned "$DAEMON_PID" "$old_engine/bin/tailscaled" "--socket=$SOCKET_FILE" || exit 1 ;;
      esac
      filter="$old/tailscale/scripts/log-filter.awk"
      [ "$name" != notify ] || filter="$old/tailscale/scripts/notify-filter.awk"
      stop_owned "$RUN_DIR/$name-log.pid" "$filter" || exit 1
    done
  fi
  kst_runtime "$old" stop
)

# Finish candidate checks before the installer changes any manager flags.
kst_checked_generation() (
  old=$1
  new=$(kst_generation "$2") || exit 1
  if [ -n "$old" ] && [ "$new" != "$old" ]; then
    old_code=$(kst_prop "$old" versionCode)
    new_code=$(kst_prop "$new" versionCode)
    [ "$new_code" -gt "$old_code" ] || { kst_error version-not-increasing; exit 1; }
    engine_at_least "$(cat "$new/engine-version")" "$(cat "$old/engine-version")" ||
      { kst_error engine-downgrade-or-invalid-version; exit 1; }
  fi
  printf '%s\n' "$new"
)

kst_activate() (
  old=$(kst_current) || exit 1
  new=$(kst_checked_generation "$old" "$1") || exit 1
  kst_switch_generation "$old" "$new" "$2" "$2"
)

kst_switch_generation() (
  old=$1
  new=$2
  wanted=$3
  # A successful install can enable a previously stopped runtime. Rollback
  # needs the earlier intent and must still honor a newer manager disable.
  restart_on_failure=$4
  [ "$new" != "$old" ] || exit 0
  if [ -n "$old" ]; then
    kst_stop_generation "$old" || { kst_error current-stop-failed; exit 1; }
    if [ -f "$old/tailscale/scripts/tailscale-inotify" ]; then
      kst_runtime "$old" inotify-stop || exit 1
    fi
    kst_pointer previous "$old" || exit 1
  fi
  kst_pointer current "$new" || exit 1
  if [ "$wanted" = 1 ] && ! kst_runtime "$new" start; then
    printf '%s\n' candidate-start-failed > "$TS_DIR/run/activation-failure"
    kst_runtime "$new" stop || { kst_error candidate-stop-failed; exit 1; }
    if [ -f "$new/tailscale/scripts/tailscale-inotify" ]; then
      kst_runtime "$new" inotify-stop || exit 1
    fi
    selected=$new
    if [ -n "$old" ] && cmp -s "$old/engine-version" "$new/engine-version"; then
      kst_pointer current "$old" || exit 1
      selected=$old
    fi
    if [ "$restart_on_failure" = 1 ] && ! module_disabled; then
      set_lifecycle failed || exit 1
      printf '1\n' > "$RUN_DIR/wanted" || exit 1
      if [ "$selected" = "$old" ]; then
        kst_runtime "$old" start || printf '%s\n' rollback-start-failed > "$TS_DIR/run/activation-failure"
      fi
    fi
    # The manager must still be able to toggle a stopped generation, even
    # when a newer engine prevents a safe downgrade to the prior runtime.
    if [ -n "$old" ] && [ -f "$selected/tailscale/scripts/tailscale-inotify" ]; then
      kst_runtime "$selected" inotify-start || kst_error rollback-inotify-start-failed
    fi
    kst_error candidate-start-failed
    exit 1
  fi
  if [ "$wanted" != 1 ] && [ -f "$new/tailscale/scripts/tailscale-inotify" ]; then
    kst_runtime "$new" inotify-start || exit 1
  fi
  rm -f "$TS_DIR/run/activation-failure" || exit 1
  kst_cleanup_versions
)

kst_prepare_initial() {
  existing=$(kst_current) || return 1
  [ -n "$existing" ] || kst_activate "$BUNDLE_DIR" 0
}

kst_prepare_manager() {
  existing=$(kst_current) || return 1
  if [ -z "$existing" ]; then
    kst_activate "$MODDIR" 1
    return $?
  fi
  if [ ! -f "$MODDIR/bundle.sha256" ]; then
    kst_verify_bundle "$existing" || return 1
    kst_runtime "$existing" start
    return $?
  fi
  kst_verify_bundle "$MODDIR" || return 1
  manager_code=$(kst_prop "$MODDIR" versionCode)
  active_code=$(kst_prop "$existing" versionCode)
  if [ "$manager_code" -gt "$active_code" ]; then
    kst_activate "$MODDIR" 1
  elif [ "$manager_code" -eq "$active_code" ]; then
    cmp -s "$MODDIR/bundle.sha256" "$existing/bundle.sha256" || { kst_error equal-version-different-bundle; return 1; }
    kst_runtime "$existing" start
  else
    kst_runtime "$existing" start
  fi
}

kst_apply_staged() {
  [ -d "$KST_STAGED_DIR" ] || { kst_error no-staged-update; return 1; }
  kst_require_identity_choice || return 1
  wanted=0
  [ "$(cat "$TS_DIR/run/wanted" 2>/dev/null)" != 1 ] || wanted=1
  [ ! -f "$MODDIR/disable" ] && [ ! -f "$MODDIR/remove" ] || wanted=0
  kst_activate "$KST_STAGED_DIR" "$wanted"
}
