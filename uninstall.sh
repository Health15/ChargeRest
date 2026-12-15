#!/bin/bash
# Removes the ChargeRest service and restores stock charging. Run as root.
#   sudo ./uninstall.sh          service + CLI (keeps the app, e.g. to reinstall later)
#   sudo ./uninstall.sh --all    also removes the app and its login item
set -uo pipefail

if [ "$(id -u)" -ne 0 ]; then
  echo "❌ Нужны права администратора: sudo $0"
  exit 1
fi

LABEL="com.chargerest.daemon"
SUPPORT_DIR="/Library/Application Support/ChargeRest"
PLIST_PATH="/Library/LaunchDaemons/$LABEL.plist"

echo "🗑 Удаление службы ChargeRest и возврат стандартной зарядки..."
launchctl bootout "system/$LABEL" 2>/dev/null || true

# Clear the charge inhibit / adapter bypass before the binary disappears.
if [ -x "$SUPPORT_DIR/chargerestd" ]; then
  "$SUPPORT_DIR/chargerestd" --reset || true
fi

rm -f "$PLIST_PATH"
rm -rf "$SUPPORT_DIR"
rm -f /usr/local/bin/chargerest

# Leftovers of the previous name (ChargeLimit), if they were never migrated.
if [ -f /Library/LaunchDaemons/com.chargelimit.daemon.plist ]; then
  launchctl bootout system/com.chargelimit.daemon 2>/dev/null || true
  "/Library/Application Support/ChargeLimit/chargelimitd" --reset 2>/dev/null || true
  rm -f /Library/LaunchDaemons/com.chargelimit.daemon.plist
fi
rm -rf "/Library/Application Support/ChargeLimit"
rm -f /usr/local/bin/chargelimit

if [ "${1:-}" = "--all" ]; then
  pkill -x ChargeRest 2>/dev/null || true
  rm -rf /Applications/ChargeRest.app
  pkill -x ChargeLimit 2>/dev/null || true
  rm -rf /Applications/ChargeLimit.app
  if [ -n "${SUDO_USER:-}" ]; then
    USER_HOME="$(dscl . -read "/Users/$SUDO_USER" NFSHomeDirectory | awk '{print $2}')"
    rm -f "$USER_HOME/Library/LaunchAgents/com.chargerest.app.plist"
    rm -f "$USER_HOME/Library/LaunchAgents/com.chargelimit.app.plist"
  fi
fi

echo "✅ ChargeRest удалён. Стандартная зарядка macOS восстановлена."
