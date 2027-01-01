#!/system/bin/sh

[ "$#" -eq 1 ] || exit 2
BUNDLE_DIR=$(cd "$1" && pwd -P) || exit 1
MODDIR=${KST_ACTIVE_DIR:-/data/adb/modules/tailscale-ksu}
TS_DIR=${TS_DIR:-/data/adb/tailscale-ksu}
export BUNDLE_DIR MODDIR TS_DIR

. "$BUNDLE_DIR/scripts/bundle-lib.sh"
kst_verify_bundle "$BUNDLE_DIR" || exit 1
case "$MODDIR" in /*) ;; *) kst_error invalid-active-directory; exit 1 ;; esac
[ ! -L "$MODDIR" ] || { kst_error symlink-active-directory; exit 1; }
mkdir -p "$MODDIR" || exit 1
MODDIR=$(cd "$MODDIR" && pwd -P) || exit 1
export MODDIR
kst_private_root || exit 1
. "$BUNDLE_DIR/tailscale/scripts/common.sh"
. "$BUNDLE_DIR/scripts/activate-runtime.sh"

kst_install_complete() (
  identity_ready || exit 1
  prepared=$(mktemp -d "$MODDIR/.install.XXXXXX") || exit 1
  saved="$prepared/saved"
  entries='control.sh tailscale.sh action.sh service.sh uninstall.sh module.prop'
  publishing=0
  committed=0
  created_wait=0
  activated=
  was_wanted=0

  # Called only from the EXIT trap.
  # A file still in the prepared directory never replaced its destination.
  # shellcheck disable=SC2317,SC2329
  restore_entry() {
    [ ! -e "$prepared/$1" ] || return 0
    if [ -f "$saved/$1" ]; then
      mv -f "$saved/$1" "$2"
    else
      rm -f "$2"
    fi
  }

  # shellcheck disable=SC2317,SC2329
  restore_manager() {
    failed=0
    for name in $entries; do
      restore_entry "$name" "$MODDIR/$name" || failed=1
    done
    restore_entry service-entry.sh "$hook" || failed=1
    if [ ! -e "$prepared/webroot" ]; then
      mv "$MODDIR/webroot" "$prepared/webroot" || return 1
    fi
    if [ -d "$saved/webroot" ]; then
      mv "$saved/webroot" "$MODDIR/webroot" || return 1
    fi
    return "$failed"
  }

  # Invoked indirectly by the exit and signal traps.
  # shellcheck disable=SC2317,SC2329
  cleanup_install() {
    if [ "$committed" = 0 ]; then
      if [ "$created_wait" = 1 ] && [ "$(kst_current)" = "$existing" ]; then
        rm -f "$TS_DIR/awaiting-enable" || kst_error restore-enable-state-failed
      fi
      # Never overwrite a new manager decision with a saved marker.
      for flag in disable remove; do
        if [ -f "$saved/$flag" ] && [ ! -e "$MODDIR/$flag" ] && [ ! -L "$MODDIR/$flag" ]; then
          ln "$saved/$flag" "$MODDIR/$flag" || kst_error "restore-$flag-failed"
        fi
      done
      # Undo a successful start if a reinstall failed or a later switch
      # disabled the module.
      if [ -n "$activated" ] && { [ "$was_wanted" = 0 ] || module_disabled; }; then
        kst_runtime "$activated" stop || kst_error rollback-stop-failed
      fi
      # If activation had to retain a newer engine, keep its complete manager
      # view too. Otherwise undo every published entry, including the boot hook.
      if [ "$publishing" = 1 ] && { [ -z "$existing" ] || [ "$selected" = "$existing" ] ||
        [ "$(kst_current)" != "$selected" ]; }; then
        restore_manager || { kst_error "manager-restore-failed; retained $prepared"; return 1; }
      fi
    fi
    rm -rf "$prepared"
  }
  trap cleanup_install EXIT
  trap 'exit 1' HUP INT TERM

  # KernelSU enables this module ID after successful customize. Only the
  # markers already present when we acquired the lock may be cleared.
  for flag in disable remove; do
    [ ! -L "$MODDIR/$flag" ] || exit 1
    if [ -e "$MODDIR/$flag" ]; then
      [ -f "$MODDIR/$flag" ] && ln "$MODDIR/$flag" "$prepared/$flag" || exit 1
    fi
  done
  # Recover with the verified rollback logic and the installed runtime
  # that still owns the processes.
  existing=$(kst_current) || exit 1
  if [ -d "$TS_DIR/engine-transaction" ] && [ -n "$existing" ]; then
    . "$BUNDLE_DIR/tailscale/scripts/engine-update.sh"
    engine_recover "$existing" || exit 1
  fi

  # Prepare the entire manager view before stopping or selecting any runtime.
  mkdir "$saved" || exit 1
  for name in $entries; do
    [ ! -d "$MODDIR/$name" ] && [ ! -L "$MODDIR/$name" ] || exit 1
    if [ -e "$MODDIR/$name" ]; then ln "$MODDIR/$name" "$saved/$name" || exit 1; fi
    cp "$BUNDLE_DIR/$name" "$prepared/$name" || exit 1
    chmod 0755 "$prepared/$name" || exit 1
  done
  chmod 0644 "$prepared/module.prop" || exit 1
  [ ! -L "$MODDIR/webroot" ] || exit 1
  [ -f "$BUNDLE_DIR/webroot/index.html" ] || exit 1
  cp -R "$BUNDLE_DIR/webroot" "$prepared/webroot" || exit 1
  find "$prepared/webroot" -type d -exec chmod 0755 {} \; || exit 1
  find "$prepared/webroot" -type f -exec chmod 0644 {} \; || exit 1
  chown -R 0:0 "$prepared/webroot" "$prepared"/*.sh "$prepared/module.prop" || exit 1
  chown 0:0 "$MODDIR" || exit 1
  chmod 0755 "$MODDIR" || exit 1
  [ ! -L "$KST_SERVICE_DIR" ] || exit 1
  mkdir -p "$KST_SERVICE_DIR" || exit 1
  hook="$KST_SERVICE_DIR/tailscale-ksu.sh"
  [ ! -L "$hook" ] && [ ! -d "$hook" ] || exit 1
  if [ -e "$hook" ]; then
    grep -qx '# Tailscale for KSU owned general boot script.' "$hook" || exit 1
    cp -p "$hook" "$saved/service-entry.sh" || exit 1
  fi
  cp "$BUNDLE_DIR/scripts/service-entry.sh" "$prepared/service-entry.sh" || exit 1
  chmod 0755 "$prepared/service-entry.sh" || exit 1

  selected=$(kst_checked_generation "$existing" "$BUNDLE_DIR") || exit 1

  # Publish under the controller lock while current still selects the old
  # service. A failed rename can now be undone without restarting that service
  # or exposing its state to a newer engine.
  publishing=1
  for name in $entries; do
    mv -f "$prepared/$name" "$MODDIR/$name" || exit 1
  done
  if [ -e "$MODDIR/webroot" ]; then
    mv "$MODDIR/webroot" "$saved/webroot" || exit 1
  fi
  mv "$prepared/webroot" "$MODDIR/webroot" || exit 1
  mv -f "$prepared/service-entry.sh" "$hook" || exit 1

  wanted=1
  if awaiting_enable; then
    wanted=0
  elif [ "$(cat "$RUN_DIR/wanted" 2>/dev/null)" = 1 ]; then
    if ! module_disabled; then was_wanted=1; fi
  elif [ -n "$existing" ] && [ -f "$existing/scripts/migrate-legacy.sh" ] && [ ! -e "$STATE_FILE" ]; then
    # Older builds could wait for a login choice without recording it.
    # Ask before starting a new identity on such a stopped installation.
    (set -C; : > "$TS_DIR/awaiting-enable") || exit 1
    created_wait=1
    wanted=0
  fi
  kst_switch_generation "$existing" "$selected" "$wanted" "$was_wanted" "$prepared" || exit 1
  activated=$selected
  if [ "$wanted" = 1 ]; then
    if [ "$selected" = "$existing" ]; then kst_runtime "$selected" start || exit 1; fi
  else
    kst_runtime "$selected" stop || exit 1
  fi

  kst_runtime "$selected" inotify-start || exit 1
  module_disabled && exit 1
  committed=1
  if [ "$wanted" = 1 ]; then
    printf '%s\n' '- Runtime installed and started; existing identity and configuration preserved'
  else
    printf '%s\n' '- Service stopped. Choose Enable in the dashboard, then sign in if needed.'
  fi
)

with_control_lock kst_install_complete
