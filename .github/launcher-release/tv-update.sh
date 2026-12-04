#!/usr/bin/env bash
# Fork-only: update the TV's CleanYourTV launcher from this fork's latest release, keeping its settings.
# Runs on the Mac that holds ~/.android/debug.keystore and can reach the TV over ADB.
#
#   .github/launcher-release/tv-update.sh verify-key   installed APK's signing cert == keystore cert?
#   .github/launcher-release/tv-update.sh backup       copy the TV's config.json to $BACKUP_DIR (nothing on the TV changes)
#   .github/launcher-release/tv-update.sh install      backup, download latest.json + APK, check sha256 + cert, adb install -r
#   .github/launcher-release/tv-update.sh verify       version, config, Home, key helpers, launcherx disabled
#   .github/launcher-release/tv-update.sh restore FILE write FILE back through the launcher's provider
#
# Never uninstalls, never clears data, never prints the keystore (only the public cert fingerprint).
set -euo pipefail

TV_HOST="${TV_HOST:-192.168.0.18}"
TV_PORT="${TV_PORT:-5555}"
PKG=com.gathin.tvhome
STOCK=com.google.android.apps.tv.launcherx
URI="content://com.gathin.tvhome.theme/config.json"
REPO="${REPO:-DominikKraut/dominik-custom-cleanyourtv}"
LATEST_URL="https://github.com/$REPO/releases/latest/download/latest.json"
KEYSTORE="${KEYSTORE:-$HOME/.android/debug.keystore}"
BACKUP_DIR="${BACKUP_DIR:-$HOME/cleanyourtv-tv-backups}"
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
SERIAL="$TV_HOST:$TV_PORT"

adb_tv() { adb -s "$SERIAL" "$@"; }
sh_tv() { adb_tv shell "$@" | tr -d '\r'; }
ok()   { printf '  \033[32mPASS\033[0m %s\n' "$*"; }
bad()  { printf '  \033[31mFAIL\033[0m %s\n' "$*"; FAILED=1; }
note() { printf '  note %s\n' "$*"; }
die()  { echo "ERROR: $*" >&2; exit 1; }

connect() {
  adb connect "$SERIAL" >/dev/null 2>&1 || true
  [ "$(adb -s "$SERIAL" get-state 2>/dev/null)" = device ] \
    || die "TV $SERIAL is not ready (accept 'Allow USB debugging?' on the TV, then run again)"
}

apksigner_bin() {
  local sdk="${ANDROID_HOME:-${ANDROID_SDK_ROOT:-$HOME/Library/Android/sdk}}" b
  b=$(ls -d "$sdk"/build-tools/*/apksigner 2>/dev/null | sort -V | tail -n 1 || true)
  [ -n "$b" ] || b=$(command -v apksigner || true)
  [ -n "$b" ] || die "apksigner not found (set ANDROID_HOME)"
  echo "$b"
}
norm() { tr -d ': \n' | tr 'A-F' 'a-f'; }
apk_cert()      { "$(apksigner_bin)" verify --print-certs "$1" | sed -n 's/^Signer #1 certificate SHA-256 digest: //p' | head -n 1 | norm; }
keystore_cert() {
  [ -f "$KEYSTORE" ] || die "no keystore at $KEYSTORE"
  keytool -list -v -keystore "$KEYSTORE" -alias "${KEY_ALIAS:-androiddebugkey}" -storepass "${KEYSTORE_PASSWORD:-android}" 2>/dev/null \
    | sed -n 's/^[[:space:]]*SHA256: //p' | head -n 1 | norm
}

read_config() { sh_tv content read --uri "$URI"; }

cmd_verify_key() {
  connect
  local path; path=$(sh_tv pm path "$PKG" | sed -n 's/^package://p' | head -n 1)
  [ -n "$path" ] || die "$PKG is not installed"
  adb_tv pull "$path" "$WORK/installed.apk" >/dev/null
  local a k; a=$(apk_cert "$WORK/installed.apk"); k=$(keystore_cert)
  echo "installed APK cert SHA-256: $a"
  echo "keystore cert SHA-256:      $k"
  [ -n "$a" ] && [ "$a" = "$k" ] || die "certs DO NOT match: an update signed with this keystore would be refused. Stopping."
  echo "MATCH"
}

cmd_backup() {
  connect
  mkdir -p "$BACKUP_DIR"
  local f="$BACKUP_DIR/config-$(date +%Y%m%d-%H%M%S).json"
  read_config > "$f"
  python3 -m json.tool "$f" >/dev/null || die "config read from the TV is not valid JSON ($f)"
  # Second copy of the TV's own pre-change backup, if it is still there.
  sh_tv "cat /data/local/tmp/cyt-backup-config.json 2>/dev/null" > "$BACKUP_DIR/cyt-backup-config.from-tv.json" || true
  [ -s "$BACKUP_DIR/cyt-backup-config.from-tv.json" ] || rm -f "$BACKUP_DIR/cyt-backup-config.from-tv.json"
  ln -sf "$(basename "$f")" "$BACKUP_DIR/config-latest.json"
  echo "$f"
}

cmd_install() {
  connect
  cmd_verify_key
  local before; before=$(cmd_backup | tail -n 1)
  echo "config backed up to $before"
  curl -fsSL "$LATEST_URL" -o "$WORK/latest.json"
  local url sha vn
  url=$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1]))["apk_url"])' "$WORK/latest.json")
  sha=$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1]))["sha256"])' "$WORK/latest.json")
  vn=$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1]))["versionName"])' "$WORK/latest.json")
  curl -fsSL "$url" -o "$WORK/tvhome-release.apk"
  [ "$(shasum -a 256 "$WORK/tvhome-release.apk" | cut -d' ' -f1)" = "$sha" ] || die "APK sha256 does not match latest.json"
  [ "$(apk_cert "$WORK/tvhome-release.apk")" = "$(keystore_cert)" ] || die "downloaded APK is not signed with $KEYSTORE"
  # Android drops an app's accessibility services when it is reinstalled; remember them and put them back.
  local services flag
  services=$(sh_tv settings get secure enabled_accessibility_services)
  flag=$(sh_tv settings get secure accessibility_enabled)
  echo "installing launcher $vn over the existing one (adb install -r, data kept)"
  adb_tv install -r "$WORK/tvhome-release.apk"
  case "$services" in
    *"$PKG"*)
      sh_tv "settings put secure enabled_accessibility_services ''; settings put secure enabled_accessibility_services '$services'; settings put secure accessibility_enabled '$flag'" >/dev/null
      echo "accessibility services written back" ;;
  esac
  cmp -s <(read_config) "$before" && echo "config.json unchanged by the install" \
    || echo "WARNING: config.json differs from $before (run verify; restore with: $0 restore $before)"
}

cmd_verify() {
  connect
  FAILED=0
  local before="${1:-$BACKUP_DIR/config-latest.json}"
  echo "Checks on $SERIAL:"
  local vn; vn=$(sh_tv dumpsys package "$PKG" | sed -n 's/^[[:space:]]*versionName=//p' | head -n 1)
  [ "$vn" = "${EXPECT_VERSION:-3.6}" ] && ok "version $vn installed" || bad "version is '$vn', want ${EXPECT_VERSION:-3.6}"

  read_config > "$WORK/now.json"
  python3 - "$WORK/now.json" "$before" <<'PY' || FAILED=1
import json, os, sys
now = json.load(open(sys.argv[1]))
ok = lambda m: print(f"  \033[32mPASS\033[0m {m}")
bad = lambda m: (print(f"  \033[31mFAIL\033[0m {m}"), sys.exit(1))
# A user choice, not a health check: false lets a waking console's input stay on screen.
print(f"  note config.json: power_on_home_always is {json.dumps(now.get('power_on_home_always'))}")
if os.path.exists(sys.argv[2]):
    before = json.load(open(sys.argv[2]))
    if now != before:
        lost = sorted(set(before) - set(now)); changed = sorted(k for k in before if k in now and before[k] != now[k])
        bad(f"config.json differs from pre-install backup (missing keys: {lost}, changed: {changed})")
    ok(f"config.json identical to pre-install backup ({len(now)} top-level keys, tiles/labels included)")
else:
    print("  note no pre-install backup to compare tiles/labels with")
if "wake_owner_inputs" in now:
    print("  note config has 'wake_owner_inputs' (unknown to the launcher); left untouched")
PY

  local home; home=$(sh_tv cmd package resolve-activity --brief -a android.intent.action.MAIN -c android.intent.category.HOME | tail -n 1)
  case "$home" in "$PKG"/*) ok "Home resolves to $home" ;; *) bad "Home resolves to '$home'" ;; esac

  local bound
  bound=$(sh_tv dumpsys activity services "$PKG" | python3 -c '
import sys; sys.path.insert(0, sys.argv[1]); import theme_restart as t
print(" ".join(sorted(c.split("/")[-1].split(".")[-1] for c in t.bound_services(sys.stdin.read(), 0))))' "$ROOT/tools")
  for svc in HomeKeyService InputKeyService; do
    case " $bound " in *" $svc "*) ok "$svc bound" ;; *) bad "$svc not bound (try: TV_HOST=$TV_HOST tools/venv/bin/python tools/theme_restart.py)" ;; esac
  done

  if sh_tv pm list packages -d | grep -qx "package:$STOCK"; then ok "$STOCK still disabled"
  else bad "$STOCK is NOT disabled"; fi
  [ "$FAILED" = 0 ] && echo "All checks passed." || { echo "Some checks failed."; return 1; }
}

cmd_restore() {
  local f="${1:?usage: $0 restore FILE}"
  python3 -m json.tool "$f" >/dev/null || die "$f is not valid JSON"
  connect
  adb_tv push "$f" /data/local/tmp/cyt-restore.json >/dev/null
  sh_tv "content write --uri $URI < /data/local/tmp/cyt-restore.json; rm -f /data/local/tmp/cyt-restore.json"
  cmp -s <(read_config) "$f" && echo "restored $f" || die "provider did not take $f"
}

case "${1:-}" in
  verify-key) cmd_verify_key ;;
  backup)     cmd_backup ;;
  install)    cmd_install ;;
  verify)     shift; cmd_verify "$@" ;;
  restore)    shift; cmd_restore "$@" ;;
  *) sed -n '2,10p' "$0"; exit 2 ;;
esac
