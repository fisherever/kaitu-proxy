#!/bin/bash
# Migrate macOS k2 daemon from root (/Library/LaunchDaemons/kaitu.plist) to a non-root user
# LaunchAgent (~/.local/bin/k2 via k2-user-launch.sh), eliminating dual-TUN route collisions (#9).
#
# Usage (from repo root, zero manual template substitution required):
#   sudo bash templates/switch-k2-nonroot.sh          # install & cut over (auto-rollback on failure)
#   bash templates/switch-k2-nonroot.sh --check       # read-only 5-gate verification (no sudo)
#
# macOS bash 3.2 hardening notes:
#   1) export LANG=C and always brace ${VAR} so UTF-8 punctuation is never parsed into variable names.
#   2) Under bash 3.2 `set -u`, unbound variable aborts do NOT trigger ERR trap; rollback is bound
#      to EXIT trap gated by SUCCESS=1 so any abnormal exit restores root system/kaitu automatically.
set -euo pipefail
export LANG=C

MODE="switch"
[ "${1:-}" = "--check" ] && MODE="check"

if [ "${MODE}" = "switch" ] && [ "$(id -u)" -ne 0 ]; then
  echo "FAIL: run with sudo: sudo bash $0 (or --check without sudo)"
  exit 1
fi

USER_NAME="${SUDO_USER:-$(stat -f %Su /dev/console)}"
if [ -z "${USER_NAME}" ] || [ "${USER_NAME}" = "root" ]; then
  USER_NAME="$(id -un)"
fi
[ "${USER_NAME}" != "root" ] || { echo "FAIL: cannot infer logged-in user; run via sudo"; exit 1; }

USER_UID=$(id -u "${USER_NAME}")
USER_HOME="/Users/${USER_NAME}"
SRC_DIR="$(cd "$(dirname "$0")" && pwd)"
K2_BIN="${USER_HOME}/.local/bin/k2"
K2_APP="/Applications/Kaitu.app/Contents/MacOS/k2"
CFG_DIR="${USER_HOME}/.config/mihomo-tun"
YAML="${CFG_DIR}/kaitu-proxy.yaml"
WRAPPER="${CFG_DIR}/k2-user-launch.sh"
ROLLBACK_DST="${CFG_DIR}/rollback-k2-root.sh"
AGENT_LABEL="local.mihomo.k2-user"
AGENT_PLIST="${USER_HOME}/Library/LaunchAgents/${AGENT_LABEL}.plist"

SUCCESS=0
ROLLED_BACK=0

fail() {
  echo "FAIL: $*"
  exit 1
}

rollback() {
  trap - EXIT
  ROLLED_BACK=1
  echo ""
  echo "WARN: cutover did not pass all gates; rolling back to root system/kaitu..."
  launchctl bootout "gui/${USER_UID}/${AGENT_LABEL}" 2>/dev/null || true
  launchctl disable "gui/${USER_UID}/${AGENT_LABEL}" 2>/dev/null || true
  launchctl enable system/kaitu 2>/dev/null || true
  launchctl enable system/kaitu-watchdog 2>/dev/null || true
  launchctl bootstrap system /Library/LaunchDaemons/kaitu.plist 2>/dev/null || true
  launchctl bootstrap system /Library/LaunchDaemons/kaitu-watchdog.plist 2>/dev/null || true
  for _ in 1 2 3 4 5 6 7 8 9 10; do
    lsof -nP -iTCP:1777 -sTCP:LISTEN >/dev/null 2>&1 && break
    sleep 0.5
  done
  sudo -u "${USER_NAME}" "${K2_APP}" up "${YAML}" >/dev/null 2>&1 || true
  echo "OK: rolled back to root system/kaitu"
  exit 1
}

on_exit() {
  rc=$?
  trap - EXIT
  [ "${SUCCESS}" -ne 1 ] && [ "${rc}" -eq 0 ] && rc=1
  if [ "${MODE}" = "switch" ] && [ "${SUCCESS}" -ne 1 ] && [ "${ROLLED_BACK}" -eq 0 ]; then
    rollback
  fi
  exit "${rc}"
}
trap on_exit EXIT

if [ "${MODE}" = "switch" ]; then
  [ -f "${YAML}" ] || fail "missing ${YAML} (connect Kaitu and run k2b-node sync first)"
  [ -x "${K2_APP}" ] || [ -x "${K2_BIN}" ] || fail "missing k2 binary at ${K2_APP} or ${K2_BIN}"

  echo "[0/5] Staging k2 symlink, wrapper, LaunchAgent, and rollback script for ${USER_NAME}..."
  mkdir -p "${USER_HOME}/.local/bin" "${USER_HOME}/Library/LaunchAgents" "${CFG_DIR}"
  if [ -x "${K2_APP}" ]; then
    # Symlink (D9): avoids binary staleness after Kaitu app upgrades; k2-user-launch.sh handles
    # dangling-link backoff if the bundle is temporarily missing during an upgrade or uninstall.
    ln -sfn "${K2_APP}" "${K2_BIN}"
    chown -h "${USER_NAME}" "${K2_BIN}"
  fi
  if [ -f "${SRC_DIR}/k2-user-launch.sh" ]; then
    sed "s|__HOME__|${USER_HOME}|g" "${SRC_DIR}/k2-user-launch.sh" > "${WRAPPER}"
    chown "${USER_NAME}" "${WRAPPER}"
    chmod 755 "${WRAPPER}"
  fi
  if [ -f "${SRC_DIR}/local.mihomo.k2-user.plist" ]; then
    sed "s|__HOME__|${USER_HOME}|g" "${SRC_DIR}/local.mihomo.k2-user.plist" > "${AGENT_PLIST}"
    chown "${USER_NAME}" "${AGENT_PLIST}"
    chmod 644 "${AGENT_PLIST}"
  fi
  if [ -f "${SRC_DIR}/rollback-k2-root.sh" ]; then
    cp "${SRC_DIR}/rollback-k2-root.sh" "${ROLLBACK_DST}"
    chown "${USER_NAME}" "${ROLLBACK_DST}"
    chmod 755 "${ROLLBACK_DST}"
  fi
  # Refresh local start-b.sh with 85b8a1b+ coverage_ok() and standalone k2 preference if present
  if [ -f "${SRC_DIR}/start-b.sh" ] && [ -f "${CFG_DIR}/start-b.sh" ]; then
    cp "${CFG_DIR}/start-b.sh" "${CFG_DIR}/start-b.sh.bak-$(date +%Y%m%d-%H%M%S)"
    sed "s|__HOME__|${USER_HOME}|g" "${SRC_DIR}/start-b.sh" > "${CFG_DIR}/start-b.sh"
    chown "${USER_NAME}" "${CFG_DIR}/start-b.sh"
    chmod 755 "${CFG_DIR}/start-b.sh"
  fi
  if [ -f "${SRC_DIR}/kaitu-proxy-keep.sh" ] && [ -f "${CFG_DIR}/kaitu-proxy-keep.sh" ]; then
    cp "${CFG_DIR}/kaitu-proxy-keep.sh" "${CFG_DIR}/kaitu-proxy-keep.sh.bak-$(date +%Y%m%d-%H%M%S)"
    sed "s|__HOME__|${USER_HOME}|g" "${SRC_DIR}/kaitu-proxy-keep.sh" > "${CFG_DIR}/kaitu-proxy-keep.sh"
    chown "${USER_NAME}" "${CFG_DIR}/kaitu-proxy-keep.sh"
    chmod 755 "${CFG_DIR}/kaitu-proxy-keep.sh"
  fi

  [ -x "${WRAPPER}" ] || fail "missing ${WRAPPER}"
  [ -f "${AGENT_PLIST}" ] || fail "missing ${AGENT_PLIST}"
  plutil -lint "${AGENT_PLIST}" >/dev/null || fail "invalid plist ${AGENT_PLIST}"

  echo "[1/5] Disabling and stopping root system/kaitu and system/kaitu-watchdog..."
  # Disconnect cleanly first (proxy mode owns no TUN or routes) and record root k2 PIDs before bootout.
  if [ -x "${K2_APP}" ]; then
    sudo -u "${USER_NAME}" "${K2_APP}" down >/dev/null 2>&1 || true
  fi
  OLD_ROOT_PIDS=$(pgrep -u 0 -f '/Applications/Kaitu\.app/Contents/MacOS/k2 run' 2>/dev/null || true)
  launchctl disable system/kaitu-watchdog 2>/dev/null || true
  launchctl disable system/kaitu 2>/dev/null || true
  launchctl bootout system/kaitu-watchdog 2>/dev/null || true
  launchctl bootout system/kaitu 2>/dev/null || true

  # Two traps blocked earlier Air cutovers (#10):
  #   1) Root k2 logs "engine: stop" in ~1ms on SIGTERM, then hangs 11-35s holding :1777 while
  #      draining k2app's ESTABLISHED control connection.
  #   2) Once closed, k2app's connection leaves :1777 in TIME_WAIT for 2*MSL (30s on macOS).
  #      Go's net.Listen sets SO_REUSEADDR and binds immediately over TIME_WAIT, whereas a bare
  #      socket.bind() without SO_REUSEADDR falsely reports BUSY for the entire 30s TIME_WAIT.
  # Fix: probe with SO_REUSEADDR (still returns BUSY while any listener is alive, FREE over
  # TIME_WAIT), wait 5s gracefully, then SIGKILL any surviving root-only k2 process.
  port_free() {
    /usr/bin/python3 -c '
import socket,sys
s = socket.socket()
s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
try:
    s.bind(("127.0.0.1", int(sys.argv[1])))
    s.close()
    sys.exit(0)
except OSError:
    sys.exit(1)
' "$1" 2>/dev/null
  }
  root_k2_alive() {
    pgrep -u 0 -f '/Applications/Kaitu\.app/Contents/MacOS/k2 run' >/dev/null 2>&1
  }
  released=0
  for _ in $(seq 1 10); do
    if ! root_k2_alive && port_free 1777 && port_free 1080; then
      released=1
      break
    fi
    sleep 0.5
  done
  if [ "${released}" != "1" ]; then
    echo "    old root k2 still alive or holding :1777/:1080 after 5s; escalating to SIGKILL..."
    launchctl kill SIGKILL system/kaitu 2>/dev/null || true
    if [ -n "${OLD_ROOT_PIDS}" ]; then
      # shellcheck disable=SC2086
      kill -9 ${OLD_ROOT_PIDS} 2>/dev/null || true
    fi
    pkill -9 -u 0 -f '/Applications/Kaitu\.app/Contents/MacOS/k2 run' 2>/dev/null || true
    for _ in $(seq 1 20); do
      if ! root_k2_alive && port_free 1777 && port_free 1080; then
        released=1
        break
      fi
      sleep 0.5
    done
  fi
  [ "${released}" = "1" ] || fail "old k2 still holds :1777 or :1080 after SIGKILL (bind probe failed)"

  echo "[2/5] Bootstrapping non-root LaunchAgent (${AGENT_LABEL}, uid=${USER_UID})..."
  launchctl bootout "gui/${USER_UID}/${AGENT_LABEL}" 2>/dev/null || true
  launchctl enable "gui/${USER_UID}/${AGENT_LABEL}" 2>/dev/null || true
  launchctl bootstrap "gui/${USER_UID}" "${AGENT_PLIST}" || fail "bootstrap ${AGENT_LABEL} failed"

  # The wrapper retries for ~30 s (6 attempts), so the gate must wait at least that long. Use a
  # connect probe: `nc -z` works regardless of which user owns the listener.
  for _ in $(seq 1 80); do
    nc -z 127.0.0.1 1777 >/dev/null 2>&1 && break
    sleep 0.5
  done

  echo "[3/5] Verifying k2 process owner (expect ${USER_NAME})..."
  if ! nc -z 127.0.0.1 1777 >/dev/null 2>&1; then
    echo "    no listener on :1777 after bootstrap"
    echo "    agent state:"
    launchctl print "gui/${USER_UID}/${AGENT_LABEL}" 2>/dev/null \
      | grep -E "state = |last exit code|runs = " | sed 's/^/      /' || true
    echo "    k2-user.log tail:"
    tail -n 15 "${CFG_DIR}/k2-user.log" 2>/dev/null | sed 's/^/      /' || true
    echo "    k2 daemon log tail (this is where the real error is):"
    tail -n 10 "${USER_HOME}/Library/Logs/kaitu/k2.log" 2>/dev/null | cut -c1-150 | sed 's/^/      /' || true
    echo "    (k2 logs to ~/Library/Logs/kaitu/k2.log, not to stdout; a bind error there means the"
    echo "     old daemon had not released the port, or the daemon was started without -c)"
  fi
  # -sTCP:LISTEN matters: without it this also matches k2app's established client connection.
  K2_PID=$(lsof -nP -tiTCP:1777 -sTCP:LISTEN 2>/dev/null | head -n 1 || true)
  if [ -z "${K2_PID}" ]; then
    # root-owned listeners are visible to lsof; a user-owned one should be too. Fall back to pgrep.
    K2_PID=$(pgrep -f "${K2_BIN} run -c" 2>/dev/null | head -n 1 || true)
  fi
  K2_OWNER=$([ -n "${K2_PID}" ] && ps -o user= -p "${K2_PID}" | tr -d ' ' || echo "none")
  echo "    pid=${K2_PID:-none} owner=${K2_OWNER}"
  [ "${K2_OWNER}" = "${USER_NAME}" ] || fail "k2 owner is ${K2_OWNER}, expected ${USER_NAME}"

  echo "[4/5] Ensuring proxy tunnel is connected with existing kaitu-proxy.yaml..."
  ST=$(curl -s -m 2 -X POST -d '{"action":"status"}' http://127.0.0.1:1777/api/core || true)
  if ! echo "${ST}" | grep -q '"state":"connected"'; then
    sudo -u "${USER_NAME}" "${K2_BIN}" up "${YAML}" || fail "k2 up failed"
  fi
  for _ in $(seq 1 24); do
    ST=$(curl -s -m 2 -X POST -d '{"action":"status"}' http://127.0.0.1:1777/api/core || true)
    echo "${ST}" | grep -q '"state":"connected"' && break
    sleep 0.5
  done
  echo "[5/5] Running 5 hard verification gates..."
else
  [ -x "${K2_BIN}" ] || fail "missing ${K2_BIN}"
  echo "[check] Read-only 5-gate verification (no changes):"
fi

K2_PID=$(lsof -nP -tiTCP:1777 -sTCP:LISTEN 2>/dev/null | head -n 1 || true)
K2_OWNER=$([ -n "${K2_PID}" ] && ps -o user= -p "${K2_PID}" | tr -d ' ' || echo "none")

# Gate 1: state=connected and mode=proxy
ST=$(curl -s -m 2 -X POST -d '{"action":"status"}' http://127.0.0.1:1777/api/core || true)
echo "${ST}" | grep -q '"state":"connected"' || fail "state != connected: ${ST}"
echo "${ST}" | grep -q '"mode":"proxy"' || fail "mode != proxy: ${ST}"
echo "  [PASS] Gate 1: state=connected, mode=proxy (owner=${K2_OWNER}, pid=${K2_PID:-none})"

# Gate 2: SOCKS5 :1080 real egress probe
RES=$(curl -s -o /dev/null -m 6 -x socks5h://127.0.0.1:1080 -w '%{http_code}' https://cp.cloudflare.com/generate_204 || echo "000")
[ "${RES}" = "204" ] || fail ":1080 probe failed: http_code=${RES}"
echo "  [PASS] Gate 2: :1080 SOCKS5 egress HTTP ${RES}"

# Gate 3: half-space IPv4 TUN coverage intact
TUN=$(ifconfig -a 2>/dev/null | awk '/^utun[0-9]+:/{n=$1} /inet 198\.18\.0\.1 /{sub(":","",n); print n; exit}')
[ -n "${TUN}" ] || fail "mihomo TUN (198.18.0.1) not found"
for ip in 1.1.1.1 8.8.8.8 200.0.0.1; do
  iface=$(route -n get "${ip}" 2>/dev/null | awk '/interface:/{print $2; exit}')
  [ "${iface}" = "${TUN}" ] || fail "tunnel coverage broken: ${ip} -> ${iface} (expected ${TUN})"
done
echo "  [PASS] Gate 3: half-space coverage intact (1.1.1.1 / 8.8.8.8 / 200.0.0.1 -> ${TUN})"

# Gate 4: negative privilege proof (uid != 0 and zero /dev/utun fds)
[ -n "${K2_PID}" ] || fail "no listener on :1777"
PUID=$(ps -o uid= -p "${K2_PID}" | tr -d ' ')
[ "${PUID}" != "0" ] || fail "k2 is still running as root (uid=0)"
if lsof -p "${K2_PID}" 2>/dev/null | grep -q '/dev/utun'; then
  fail "k2 holds a /dev/utun handle (must be pure proxy mode)"
fi
echo "  [PASS] Gate 4: non-root uid=${PUID}, zero /dev/utun handles (cannot alter routes)"

# Gate 5: no root k2 process and system/kaitu disabled
pgrep -f '/Applications/Kaitu\.app/Contents/MacOS/k2 run' >/dev/null 2>&1 && fail "root k2 run process still alive"
launchctl print-disabled system 2>/dev/null | grep -q '"kaitu" => enabled' && fail "system/kaitu is still enabled"
echo "  [PASS] Gate 5: no root k2 daemon; system/kaitu and kaitu-watchdog disabled"

SUCCESS=1
echo ""
if [ "${MODE}" = "check" ]; then
  echo "OK: k2 is running non-root (${K2_BIN}); proxy egress and TUN coverage healthy."
else
  echo "OK: migrated to non-root k2 (${K2_BIN}) with auto-connect LaunchAgent."
  echo "    Rollback anytime: sudo bash ${ROLLBACK_DST}"
fi
