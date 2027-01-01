#!/system/bin/sh

[ "$#" -eq 1 ] || exit 2
BUNDLE_DIR=$(cd "$1" && pwd -P) || exit 1
MODDIR=${KST_ACTIVE_DIR:-/data/adb/modules/tailscale-ksu}
TS_DIR=${TS_DIR:-/data/adb/tailscale-ksu}
KST_LEGACY_DIR=${KST_LEGACY_DIR:-/data/adb/tailscale}
export BUNDLE_DIR MODDIR TS_DIR KST_LEGACY_DIR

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
  prepared=$(mktemp -d "$MODDIR/.install.XXXXXX") || exit 1
  committed=0
  activated=
  was_wanted=0
  cleared_flags=
  # Invoked indirectly by the exit and signal traps.
  # shellcheck disable=SC2317,SC2329
  cleanup_install() {
    if [ "$committed" = 0 ]; then
      # Never overwrite a new manager decision with a saved marker.
      for flag in $cleared_flags; do
        if [ ! -e "$MODDIR/$flag" ] && [ ! -L "$MODDIR/$flag" ]; then
          ln "$prepared/$flag" "$MODDIR/$flag" || kst_error "restore-$flag-failed"
        fi
      done
      # Activation handles its own start failure. Also undo a successful
      # start if reinstall or manager publication subsequently failed.
      if [ -n "$activated" ] && { [ "$was_wanted" = 0 ] || module_disabled; }; then
        kst_runtime "$activated" stop || kst_error rollback-stop-failed
      fi
    fi
    if [ -d "$prepared/previous-webroot" ] && [ ! -e "$MODDIR/webroot" ]; then
      mv "$prepared/previous-webroot" "$MODDIR/webroot" || return 1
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
  # Finish a pending engine rollback using the installed controller before
  # activating a different module generation or touching its manager view.
  existing=$(kst_current) || exit 1
  if [ -d "$TS_DIR/engine-transaction" ] && [ -n "$existing" ]; then
    BUNDLE_DIR="$existing" sh "$existing/scripts/runtime-control.sh" engine-recover 9>&9 || exit 1
  fi

  # Prepare the entire manager view before stopping or selecting any runtime.
  for name in control.sh tailscale.sh action.sh service.sh uninstall.sh module.prop; do
    [ ! -d "$MODDIR/$name" ] && [ ! -L "$MODDIR/$name" ] || exit 1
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
  fi
  cp "$BUNDLE_DIR/scripts/service-entry.sh" "$prepared/service-entry.sh" || exit 1
  chmod 0755 "$prepared/service-entry.sh" || exit 1

  wanted=1
  if ! kst_require_identity_choice; then wanted=0; fi
  if ! module_disabled && [ "$(cat "$RUN_DIR/wanted" 2>/dev/null)" = 1 ]; then
    was_wanted=1
  fi
  selected=$(kst_checked_generation "$existing" "$BUNDLE_DIR") || exit 1
  for flag in disable remove; do
    if [ "$prepared/$flag" -ef "$MODDIR/$flag" ]; then
      cleared_flags="$cleared_flags $flag"
      rm "$MODDIR/$flag" || exit 1
    fi
  done
  module_disabled && exit 1
  kst_switch_generation "$existing" "$selected" "$wanted" "$was_wanted" || exit 1
  activated=$selected
  if [ "$wanted" = 1 ]; then
    if [ "$selected" = "$existing" ]; then kst_runtime "$selected" start || exit 1; fi
  else
    kst_runtime "$selected" stop || exit 1
    set_lifecycle migration-required || exit 1
  fi

  for name in control.sh tailscale.sh action.sh service.sh uninstall.sh module.prop; do
    mv -f "$prepared/$name" "$MODDIR/$name" || exit 1
  done
  if [ -e "$MODDIR/webroot" ]; then
    mv "$MODDIR/webroot" "$prepared/previous-webroot" || exit 1
  fi
  mv "$prepared/webroot" "$MODDIR/webroot" || exit 1
  mv -f "$prepared/service-entry.sh" "$hook" || exit 1
  kst_runtime "$selected" inotify-start || exit 1
  module_disabled && exit 1
  if [ "$wanted" = 1 ]; then rm -f "$TS_DIR/migration-awaiting-enable" || exit 1; fi
  committed=1
  if [ "$wanted" = 1 ]; then
    printf '%s\n' '- Runtime installed and started; existing identity and configuration preserved'
  else
    printf '%s\n' '- Runtime and manager installed; service stopped pending explicit identity migration'
  fi
)

with_control_lock kst_install_complete
