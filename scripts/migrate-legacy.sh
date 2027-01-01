#!/system/bin/sh

KST_LEGACY_MODULE=${KST_LEGACY_MODULE:-/data/adb/modules/magisk-tailscaled}

kst_migration_in_use() (
  for proc in /proc/[0-9]*; do
    [ -r "$proc/cmdline" ] || continue
    executable=$(readlink "$proc/exe" 2>/dev/null)
    case "$executable" in
      "$KST_LEGACY_DIR/"*|"$KST_LEGACY_MODULE/"*|"$TS_DIR/releases/"*|"$TS_DIR/engines/"*) exit 0 ;;
    esac
    if tr '\000' '\n' < "$proc/cmdline" 2>/dev/null | (
      while IFS= read -r argument; do
        case "$argument" in
          "$KST_LEGACY_DIR"|"$KST_LEGACY_DIR/"*|"$KST_LEGACY_MODULE"|"$KST_LEGACY_MODULE/"*) exit 0 ;;
          "$TS_DIR/releases/"*|"$TS_DIR/engines/"*)
            # The current controller and switch listener can stay up.
            case "${argument##*/}" in
              tailscale|tailscaled|tailscale-supervisor|tailscale-process|tailscale-daemon|tailscale-web|tailscale-tunnel|hev-socks5-tunnel) exit 0 ;;
            esac ;;
        esac
      done
      exit 1
    ); then exit 0; fi
  done
  exit 1
)

kst_migration_status() {
  read_migration_state
  printf '{"state":"%s"}\n' "$MIGRATION_STATE"
}

# Reproduce the original journal in its fixed order. Only these files may
# be published, and an optional configuration must also be covered.
kst_migration_hashes() (
  cd "$1" || exit 1
  set -- tailscaled.state migration-origin migration-awaiting-enable
  if [ -e module.conf ]; then set -- "$@" module.conf; fi
  for file in "$@"; do [ -f "$file" ] && [ ! -L "$file" ] || exit 1; done
  sha256sum "$@"
)

# Publish without overwriting a destination. Keep the journal independent
# of edits to an already published file until the whole copy commits.
kst_publish_migration_file() (
  source="$pending/$1"
  destination="$TS_DIR/$2"
  [ ! -L "$destination" ] || exit 1
  if [ -e "$destination" ]; then
    if [ ! -f "$destination" ] || ! cmp -s "$source" "$destination"; then
      kst_error "migration-$3-changed"
      exit 1
    fi
  else
    copy=$(mktemp "$pending/.publish.XXXXXX") || exit 1
    trap 'rm -f "$copy"' EXIT
    cp "$source" "$copy" && ln "$copy" "$destination"
  fi
)

kst_finish_migration() (
  pending="$TS_DIR/migration.pending"
  [ -d "$pending" ] && [ ! -L "$pending" ] && [ -f "$pending/journal.sha256" ] || exit 1
  [ -z "$(find "$pending" -type l -print)" ] || exit 1
  hashes=$(kst_migration_hashes "$pending") || { kst_error invalid-migration-journal; exit 1; }
  printf '%s\n' "$hashes" | cmp -s - "$pending/journal.sha256" || { kst_error migration-journal-changed; exit 1; }
  for marker in migration-origin migration-awaiting-enable; do
    kst_publish_migration_file "$marker" "$marker" marker || exit 1
  done
  if [ -f "$pending/module.conf" ]; then
    kst_publish_migration_file module.conf config/module.conf config || exit 1
  fi
  # Persist preference and explicit-enable gates before making the identity visible.
  sync
  kst_publish_migration_file tailscaled.state tailscaled.state identity || exit 1
  sync
  completed="$TS_DIR/.migration-complete.$$"
  [ ! -e "$completed" ] && [ ! -L "$completed" ] || exit 1
  mv "$pending" "$completed" || exit 1
  sync
  rm -rf "$completed" || true
  printf '%s\n' 'Legacy identity copied; legacy files preserved; runtime awaits explicit enable.'
)

kst_migrate_legacy() (
  read_migration_state
  case "$MIGRATION_STATE" in
    migration-incomplete|migration-required) ;;
    no-legacy-identity) kst_error no-legacy-identity; exit 1 ;;
    *) kst_error destination-identity-exists; exit 1 ;;
  esac
  [ ! -e "$TS_DIR/engine-transaction" ] || { kst_error engine-recovery-required; exit 1; }
  [ ! -e "$KST_LEGACY_MODULE" ] || [ -f "$KST_LEGACY_MODULE/disable" ] || [ -f "$KST_LEGACY_MODULE/remove" ] || { kst_error legacy-module-must-be-disabled; exit 1; }
  if kst_migration_in_use; then
    kst_error migration-requires-stopped-runtimes
    exit 1
  fi
  # Resume from the verified snapshot even if the old module has gone.
  if [ "$MIGRATION_STATE" = migration-incomplete ]; then
    kst_finish_migration
    exit $?
  fi
  source=$LEGACY_STATE
  if [ -L "$KST_LEGACY_DIR" ] || [ -L "${source%/*}" ] || [ -L "$source" ]; then
    kst_error symlink-legacy-state
    exit 1
  fi
  [ -f "$source" ] && [ ! -L "$STATE_FILE" ] || exit 1
  temporary=$(mktemp -d "$TS_DIR/.migration.XXXXXX") || exit 1
  trap 'rm -rf "$temporary"' EXIT HUP INT TERM
  if [ -e "$KST_LEGACY_DIR/config/module.conf" ]; then
    [ ! -L "$KST_LEGACY_DIR/config" ] && [ ! -L "$KST_LEGACY_DIR/config/module.conf" ] || exit 1
    if [ -e "$TS_DIR/config/module.conf" ] || [ -L "$TS_DIR/config/module.conf" ]; then
      kst_error destination-config-exists
      exit 1
    fi
    cp "$KST_LEGACY_DIR/config/module.conf" "$temporary/module.conf" || exit 1
    (CONFIG_DIR=$temporary; load_config) || { kst_error invalid-legacy-config; exit 1; }
  fi
  cp "$source" "$temporary/tailscaled.state" || exit 1
  chmod 0600 "$temporary/tailscaled.state" || exit 1
  cmp -s "$source" "$temporary/tailscaled.state" || exit 1
  printf '%s\n' legacy-copy-preserve-prefs > "$temporary/migration-origin"
  : > "$temporary/migration-awaiting-enable"
  kst_migration_hashes "$temporary" > "$temporary/journal.sha256" || exit 1
  find "$temporary" -type f -exec chmod 0600 {} \; || exit 1
  mv "$temporary" "$TS_DIR/migration.pending" || exit 1
  trap - EXIT HUP INT TERM
  sync
  kst_finish_migration
)
