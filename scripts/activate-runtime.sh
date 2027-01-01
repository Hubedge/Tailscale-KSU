#!/system/bin/sh

kst_check_stoppable() {
  owned_alive "$@" || record_process_gone "$1"
}

kst_stop_generation() (
  old=$1
  old_engine=$(BUNDLE_DIR="$old" engine_select && printf '%s\n' "$ENGINE_DIR") || exit 1
  handler="$old/tailscale/scripts/tailscale-inotify-handler"
  # Reject ambiguous records before revoking recovery or dismantling a
  # working service. stop_owned rechecks each identity at the point of use.
  kst_check_stoppable "$INOTIFY_PID" "$handler" "$MODDIR" || exit 1
  for action in kst_check_stoppable stop_owned; do
    if [ "$action" = stop_owned ]; then printf '0\n' > "$RUN_DIR/wanted" || exit 1; fi
    # Older releases also own a watch-ipn subscriber and its filter.
    for name in notify web tunnel tailscaled; do
      if [ "$action" = stop_owned ]; then rm -f "$RUN_DIR/$name-committed" || exit 1; fi
      "$action" "$RUN_DIR/$name-parent.pid" "$old/tailscale/scripts/tailscale-process" "$name" || exit 1
      case "$name" in
        notify|web) "$action" "$RUN_DIR/$name.pid" "$old_engine/bin/tailscale" "--socket=$SOCKET_FILE" || exit 1 ;;
        tunnel) "$action" "$TUNNEL_PID" "$old/bin/hev-socks5-tunnel" || exit 1 ;;
        tailscaled) "$action" "$DAEMON_PID" "$old_engine/bin/tailscaled" "--socket=$SOCKET_FILE" || exit 1 ;;
      esac
      filter="$old/tailscale/scripts/log-filter.awk"
      [ "$name" != notify ] || filter="$old/tailscale/scripts/notify-filter.awk"
      "$action" "$RUN_DIR/$name-log.pid" "$filter" || exit 1
    done
  done
  # Keep manager events flowing until the old controller has also completed
  # route and socket cleanup. A failed stop must leave Disable usable.
  kst_runtime "$old" stop || exit 1
  stop_owned "$INOTIFY_PID" "$handler" "$MODDIR"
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

# A failed pointer update can leave either generation selected. Resume only
# the previous runtime, and keep the selected generation's switch operational
# even when a newer engine prevents a safe downgrade.
kst_resume_generation() (
  resume_dir=$(kst_current) || exit 1
  [ -n "$resume_dir" ] || exit 1
  if [ -f "$resume_dir/tailscale/scripts/tailscale-inotify" ]; then
    kst_runtime "$resume_dir" inotify-start || kst_error rollback-inotify-start-failed
  fi
  # A disable can land in the gap between watchers. Record it after attaching
  # the new watch so the next enable is recognized as a transition.
  if module_disabled; then
    remember_module_state disabled
  elif [ "$2" = 1 ]; then
    set_lifecycle failed || exit 1
    printf '1\n' > "$RUN_DIR/wanted" || exit 1
    if [ "$resume_dir" = "$1" ]; then
      kst_runtime "$resume_dir" start || printf '%s\n' rollback-start-failed > "$RUN_DIR/activation-failure"
    fi
  fi
)

kst_switch_generation() (
  old=$1
  new=$2
  wanted=$3
  # A successful install can enable a previously stopped runtime. Rollback
  # needs the earlier intent and must still honor a newer manager disable.
  restart_on_failure=$4
  install_dir=${5:-}
  if [ -n "$old" ] && [ "$new" != "$old" ]; then
    kst_stop_generation "$old" || { kst_error current-stop-failed; exit 1; }
    trap 'kst_resume_generation "$old" "$restart_on_failure"' EXIT
  fi
  # Only ZIP installation enables a disabled module. Clear its original
  # markers after the old listener exits, or it can queue an old controller
  # that rewrites the new description. Keep the moved files for rollback.
  if [ -n "$install_dir" ]; then
    for flag in disable remove; do
      [ -e "$MODDIR/$flag" ] || [ -L "$MODDIR/$flag" ] || continue
      [ ! -L "$MODDIR/$flag" ] && [ "$install_dir/$flag" -ef "$MODDIR/$flag" ] || exit 1
      mv "$MODDIR/$flag" "$install_dir/saved/$flag" || exit 1
      [ "$install_dir/$flag" -ef "$install_dir/saved/$flag" ] || exit 1
    done
    module_disabled && exit 1
  fi
  [ "$new" != "$old" ] || exit 0
  if [ -n "$old" ]; then kst_pointer previous "$old" || exit 1; fi
  kst_pointer current "$new" || exit 1
  if [ "$wanted" = 1 ] && ! kst_runtime "$new" start; then
    printf '%s\n' candidate-start-failed > "$TS_DIR/run/activation-failure"
    kst_runtime "$new" stop || { kst_error candidate-stop-failed; exit 1; }
    if [ -f "$new/tailscale/scripts/tailscale-inotify" ]; then
      kst_runtime "$new" inotify-stop || exit 1
    fi
    if [ -n "$old" ] && cmp -s "$old/engine-version" "$new/engine-version"; then
      kst_pointer current "$old" || exit 1
    elif [ -z "$old" ] && [ "$restart_on_failure" = 1 ] && ! module_disabled; then
      set_lifecycle failed
      printf '1\n' > "$RUN_DIR/wanted"
    fi
    kst_error candidate-start-failed
    exit 1
  fi
  if [ "$wanted" != 1 ] && [ -f "$new/tailscale/scripts/tailscale-inotify" ]; then
    kst_runtime "$new" inotify-start || exit 1
  fi
  trap - EXIT
  rm -f "$RUN_DIR/activation-failure" || kst_error stale-activation-diagnostic
  kst_cleanup_versions
)

kst_prepare_manager() {
  existing=$1
  if [ -z "$existing" ]; then
    kst_activate "$MODDIR" 1
    return $?
  fi
  active_code=$(kst_prop "$existing" versionCode) || return 1
  [ -n "$active_code" ] || return 1
  if [ "$existing" = "$BUNDLE_DIR" ]; then
    [ -s "$existing/bundle.sha256" ] && [ -r "$existing/bundle.sha256" ] || return 1
  elif [ ! -f "$MODDIR/bundle.sha256" ]; then
    kst_verify_bundle "$existing" || return 1
  else
    manager_code=$(kst_prop "$MODDIR" versionCode) || return 1
    if [ "$manager_code" = "$active_code" ]; then
      cmp -s "$MODDIR/bundle.sha256" "$existing/bundle.sha256" || { kst_error equal-version-different-bundle; return 1; }
    else
      kst_verify_bundle "$MODDIR" || return 1
      if [ "$manager_code" -gt "$active_code" ]; then
        kst_activate "$MODDIR" 1
        return $?
      fi
    fi
  fi
  kst_runtime "$existing" start
}
