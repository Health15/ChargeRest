#!/bin/bash
# Installs or updates the ChargeRest service. Run as root:
#   sudo scripts/install_helper.sh                       (from the project, after `make`)
#   install_helper.sh --bin DIR --res DIR --app PATH     (what the app runs from its bundle)
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BIN_DIR="$ROOT/build"
RES_DIR="$ROOT/scripts"
APP_SRC="$ROOT/build/ChargeRest.app"

while [ $# -gt 0 ]; do
  case "$1" in
    --bin) BIN_DIR="$2"; shift 2 ;;
    --res) RES_DIR="$2"; shift 2 ;;
    --app) APP_SRC="$2"; shift 2 ;;
    *) echo "usage: install_helper.sh [--bin DIR] [--res DIR] [--app PATH]"; exit 2 ;;
  esac
done

if [ "$(id -u)" -ne 0 ]; then
  echo "❌ Нужны права администратора: sudo $0"
  exit 1
fi

LABEL="com.chargerest.daemon"
SUPPORT_DIR="/Library/Application Support/ChargeRest"
CONFIG_DIR="$SUPPORT_DIR/Config"
PLIST_PATH="/Library/LaunchDaemons/$LABEL.plist"
APP_DST="/Applications/ChargeRest.app"

for f in "$BIN_DIR/chargerestd" "$BIN_DIR/chargerest" "$RES_DIR/$LABEL.plist"; do
  if [ ! -f "$f" ]; then
    echo "❌ Не найден $f — сначала выполните make"
    exit 1
  fi
done

echo "🔋 Установка службы ChargeRest..."
launchctl bootout "system/$LABEL" 2>/dev/null || true

# The daemon binary runs as root, so its directory must NOT be writable by others.
# (v1 made it chmod 777: any process could replace the binary and get root on the next start.)
mkdir -p "$SUPPORT_DIR"
chown root:wheel "$SUPPORT_DIR"
chmod 755 "$SUPPORT_DIR"

# Settings: writable by administrators (the app and CLI), only read by the daemon.
mkdir -p "$CONFIG_DIR"
chown root:admin "$CONFIG_DIR"
chmod 775 "$CONFIG_DIR"

# Migrate the v1 config that lived next to the daemon binary.
if [ -f "$SUPPORT_DIR/config.json" ]; then
  if [ ! -f "$CONFIG_DIR/config.json" ]; then
    mv -f "$SUPPORT_DIR/config.json" "$CONFIG_DIR/config.json"
  else
    rm -f "$SUPPORT_DIR/config.json"
  fi
fi
# Migrate from the project's previous name (ChargeLimit → ChargeRest): stop the old service,
# take over its settings and remove it. The charge inhibit it left in the SMC stays in place
# until the new service starts a few seconds later.
OLD_LABEL="com.chargelimit.daemon"
OLD_SUPPORT="/Library/Application Support/ChargeLimit"
if [ -f "/Library/LaunchDaemons/$OLD_LABEL.plist" ] || [ -d "$OLD_SUPPORT" ]; then
  echo "↪ Перенос настроек со старой версии (ChargeLimit)..."
  launchctl bootout "system/$OLD_LABEL" 2>/dev/null || true
  rm -f "/Library/LaunchDaemons/$OLD_LABEL.plist"
  if [ ! -f "$CONFIG_DIR/config.json" ]; then
    for OLD_CFG in "$OLD_SUPPORT/Config/config.json" "$OLD_SUPPORT/config.json"; do
      if [ -f "$OLD_CFG" ] && [ ! -L "$OLD_CFG" ]; then
        cp "$OLD_CFG" "$CONFIG_DIR/config.json"
        break
      fi
    done
  fi
  rm -rf "$OLD_SUPPORT"
  rm -f /usr/local/bin/chargelimit
  pkill -x ChargeLimit 2>/dev/null || true
  rm -rf /Applications/ChargeLimit.app
fi
if [ -f "$CONFIG_DIR/config.json" ]; then
  chown root:admin "$CONFIG_DIR/config.json"
  chmod 664 "$CONFIG_DIR/config.json"
fi
rm -f "$SUPPORT_DIR/status.json"

install -m 755 -o root -g wheel "$BIN_DIR/chargerestd" "$SUPPORT_DIR/chargerestd"
mkdir -p /usr/local/bin
install -m 755 -o root -g wheel "$BIN_DIR/chargerest" /usr/local/bin/chargerest
install -m 644 -o root -g wheel "$RES_DIR/$LABEL.plist" "$PLIST_PATH"
# A downloaded release carries the quarantine flag; launchd must not refuse the root binaries.
xattr -c "$SUPPORT_DIR/chargerestd" /usr/local/bin/chargerest "$PLIST_PATH" 2>/dev/null || true
touch "$SUPPORT_DIR/daemon.log"
chown root:wheel "$SUPPORT_DIR/daemon.log"
chmod 644 "$SUPPORT_DIR/daemon.log"

# Copy the app to /Applications unless it is already running from there.
if [ -d "$APP_SRC" ]; then
  if [ "$(cd "$APP_SRC" && pwd -P)" != "$APP_DST" ]; then
    rm -rf "$APP_DST"
    ditto "$APP_SRC" "$APP_DST"
    chown -R root:admin "$APP_DST"
  fi
fi

launchctl enable "system/$LABEL" 2>/dev/null || true
# bootout of the previous version can still be finishing: retry for a few seconds.
for attempt in 1 2 3 4 5; do
  if launchctl bootstrap system "$PLIST_PATH" 2>/dev/null; then break; fi
  if launchctl print "system/$LABEL" >/dev/null 2>&1; then break; fi
  if [ "$attempt" -eq 5 ]; then
    echo "❌ launchctl bootstrap не удался"
    exit 1
  fi
  sleep 1
done

echo "✅ Служба ChargeRest $("$SUPPORT_DIR/chargerestd" --version) установлена и запущена."
