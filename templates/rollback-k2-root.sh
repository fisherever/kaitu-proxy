#!/bin/bash
# One-shot rollback from non-root local.mihomo.k2-user back to root system/kaitu + kaitu-watchdog.
#   sudo bash templates/rollback-k2-root.sh
set -euo pipefail
export LANG=C

[ "$(id -u)" -eq 0 ] || { echo "Run with sudo: sudo bash $0"; exit 1; }
USER_NAME="${SUDO_USER:-$(stat -f %Su /dev/console)}"
[ "${USER_NAME}" != "root" ] || { echo "Cannot infer console user; run via sudo, not as root directly"; exit 1; }
USER_UID=$(id -u "${USER_NAME}")
USER_HOME="/Users/${USER_NAME}"
YAML="${USER_HOME}/.config/mihomo-tun/kaitu-proxy.yaml"

launchctl bootout "gui/${USER_UID}/local.mihomo.k2-user" 2>/dev/null || true
launchctl disable "gui/${USER_UID}/local.mihomo.k2-user" 2>/dev/null || true
launchctl enable system/kaitu 2>/dev/null || true
launchctl enable system/kaitu-watchdog 2>/dev/null || true
launchctl bootstrap system /Library/LaunchDaemons/kaitu.plist 2>/dev/null || true
launchctl bootstrap system /Library/LaunchDaemons/kaitu-watchdog.plist 2>/dev/null || true

for _ in 1 2 3 4 5 6 7 8 9 10; do
  lsof -nP -iTCP:1777 -sTCP:LISTEN >/dev/null 2>&1 && break
  sleep 0.5
done

if [ -f "${YAML}" ]; then
  sudo -u "${USER_NAME}" /Applications/Kaitu.app/Contents/MacOS/k2 up "${YAML}"
fi
echo "OK: restored root system/kaitu and reconnected proxy mode"
