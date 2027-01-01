#!/system/bin/sh
MODDIR=${0%/*}
failed=0
for action in stop inotify-stop; do
  if ! sh "$MODDIR/control.sh" "$action"; then
    echo "Tailscale for KSU: $action failed during uninstall" >&2
    failed=1
  fi
done
[ "$failed" = 0 ] || exit 1
hook="${KST_SERVICE_DIR:-/data/adb/service.d}/tailscale-ksu.sh"
if [ -f "$hook" ] && [ ! -L "$hook" ] &&
  grep -qx '# Tailscale for KSU owned general boot script.' "$hook"; then
  rm -f "$hook"
fi
# Identity and generations are retained for an explicit reinstall or manual purge.
