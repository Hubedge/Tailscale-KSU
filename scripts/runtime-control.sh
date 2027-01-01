#!/system/bin/sh

MODDIR=${MODDIR:-/data/adb/modules/tailscale-ksu}
MODDIR=$(cd "$MODDIR" && pwd -P) || exit 1
TS_DIR=${TS_DIR:-/data/adb/tailscale-ksu}
KST_STAGED_DIR=${KST_STAGED_DIR:-/data/adb/modules_update/tailscale-ksu}
export MODDIR TS_DIR KST_STAGED_DIR

BUNDLE_DIR=${BUNDLE_DIR:-${0%/scripts/*}}
export BUNDLE_DIR
. "$BUNDLE_DIR/scripts/bundle-lib.sh"
kst_private_root || exit 1
. "$BUNDLE_DIR/tailscale/scripts/common.sh"
. "$BUNDLE_DIR/scripts/activate-runtime.sh"
. "$BUNDLE_DIR/tailscale/scripts/engine-update.sh"

kst_finalize_current() {
  # Boot may have switched generations while holding the controller lock.
  selected=$(kst_current) || return 1
  [ -z "$selected" ] || BUNDLE_DIR=$selected sh "$selected/scripts/hot-finalize.sh"
}

kst_dispatch() {
  # Turning the module off must never consume a pending Enable or start recovery.
  if [ "$1" = toggle ] && ! module_disabled; then set -- disable; fi
  # A later explicit stop must supersede the running intent saved by an
  # interrupted engine update. A marker leaves the journal metadata intact.
  if [ -d "$TS_DIR/engine-transaction" ]; then
    case "$1" in
      stop|disable) : > "$TS_DIR/engine-transaction/no-restart" || return 1 ;;
    esac
  fi
  case "$1" in
    install-finalize) kst_finalize_current ;;
    engine-check) engine_check ;;
    engine-prepare) engine_prepare ;;
    engine-apply) engine_apply ;;
    engine-status) engine_status ;;
    engine-recover) engine_recover ;;
    boot)
      engine_recover || return 1
      if module_disabled; then
        remember_module_state
        set_lifecycle disabled
        return 0
      fi
      identity_ready || return 1
      awaiting_enable && return 0
      kst_prepare_manager "$locked_current"
      ;;
    start|enable|restart|toggle)
      engine_recover || return 1
      identity_ready || return 1
      if awaiting_enable && [ "$1" != enable ]; then kst_error awaiting-enable; return 1; fi
      if [ -z "$locked_current" ]; then
        kst_activate "$BUNDLE_DIR" 0 || return 1
        locked_current=$(kst_current) || return 1
      fi
      [ -n "$locked_current" ] && kst_runtime "$locked_current" "$1"
      ;;
    stop|disable|status|status-json|logs|diagnostics|web-restart|web-stop|inotify-start|inotify-stop|inotify-refresh|module-event)
      kst_runtime "${locked_current:-$BUNDLE_DIR}" "$1"
      ;;
    *) kst_error unsupported-command; return 2 ;;
  esac
}

[ "$#" -eq 1 ] || { kst_error one-command-required; exit 2; }
# Keep follow-up readers serialized with selection and pruning as well.
# Invoked indirectly by with_control_lock.
# shellcheck disable=SC2317,SC2329
kst_command() {
  locked_current=$(kst_current) || return 1
  if [ "$1" != boot ] && [ -n "$locked_current" ] && [ "$locked_current" != "$BUNDLE_DIR" ]; then
    BUNDLE_DIR=$locked_current sh "$locked_current/scripts/runtime-control.sh" "$1" 9>&9
    return $?
  fi
  kst_dispatch "$1" || return $?
  case "$1" in boot|engine-recover) kst_cleanup_versions ;; esac
  case "$1" in boot|start|enable|restart) kst_finalize_current >/dev/null 2>&1 || true ;; esac
}

# Filesystem callbacks have no caller to retry on timeout. Wait without
# polling, then recheck the selected generation and the current manager flags.
case "$1" in
  module-event|inotify-refresh) with_control_lock --wait kst_command "$1" ;;
  *) with_control_lock kst_command "$1" ;;
esac
