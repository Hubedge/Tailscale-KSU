#!/system/bin/sh

ENTRY_DIR=$(cd "${0%/*}" && pwd -P) || exit 1
case "$ENTRY_DIR" in
  /data/adb/modules_update/tailscale-ksu) MODDIR=${MODDIR:-/data/adb/modules/tailscale-ksu} ;;
  *) MODDIR=${MODDIR:-$ENTRY_DIR} ;;
esac
MODDIR=$(cd "$MODDIR" && pwd -P) || exit 1
TS_DIR=${TS_DIR:-/data/adb/tailscale-ksu}
BUNDLE_DIR=$ENTRY_DIR
if [ -e "$TS_DIR/current" ] || [ -L "$TS_DIR/current" ]; then
  [ -L "$TS_DIR/current" ] || exit 1
  BUNDLE_DIR=$(readlink -f "$TS_DIR/current") || exit 1
  releases=$(cd "$TS_DIR/releases" && pwd -P) || exit 1
  [ "${BUNDLE_DIR%/*}" = "$releases" ] && [ -d "$BUNDLE_DIR" ] || exit 1
  # A full manager upgrade needs the incoming controller. A completed hot
  # install can still have the old manager scripts and manifest beside its
  # new entrypoints while KernelSU keeps the installed ZIP pending.
  if [ "${1:-}" = boot ] && [ -f "$ENTRY_DIR/update" ] && [ -f "$ENTRY_DIR/bundle.sha256" ]; then
    staged=${KST_STAGED_DIR:-/data/adb/modules_update/tailscale-ksu}
    if [ ! -f "$staged/bundle.sha256" ] || ! cmp -s "$ENTRY_DIR/module.prop" "$BUNDLE_DIR/module.prop" ||
      ! cmp -s "$staged/bundle.sha256" "$BUNDLE_DIR/bundle.sha256"; then
      BUNDLE_DIR=$ENTRY_DIR
    fi
  fi
fi
export MODDIR TS_DIR BUNDLE_DIR
exec sh "$BUNDLE_DIR/scripts/runtime-control.sh" "$@"
