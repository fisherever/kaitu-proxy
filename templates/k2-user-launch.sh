#!/bin/bash
# Non-root k2 LaunchAgent wrapper: starts `k2 run`, waits for the control port, then runs `k2 up`.
#
# Two failure modes shaped this script, and both are silent:
#   1. `k2 run` without -c loads the default config (mode: tun); a non-root daemon cannot create a
#      TUN device, so it exits immediately and prints nothing.
#   2. `k2 run -c` whose ports are still held by the previous daemon also exits immediately and
#      prints nothing. During a cutover the old root daemon has just been SIGTERMed, and launchd
#      gives that job a 5 s cleanup window — the replacement can start inside it. Measured: old
#      daemon SIGTERMed 16:07:06.949, wrapper spawned 16:07:07.006, dead 16:07:07.564.
# Hence: pass the config, retry on immediate exit, and log every attempt.
# Per-device: substitute __HOME__ (or let templates/switch-k2-nonroot.sh install it).
set -uo pipefail
export LANG=C

H="__HOME__"
K2_BIN="${H}/.local/bin/k2"
K2_APP="/Applications/Kaitu.app/Contents/MacOS/k2"
YAML="${H}/.config/mihomo-tun/kaitu-proxy.yaml"

if [ ! -f "${YAML}" ]; then
  echo "k2-user-launch: missing ${YAML}; run 'k2b-node sync' first" >&2
  exit 1
fi

# Control port from the config when it declares one, else the binary's default.
PORT=$(awk '/^listen:/{sub(/.*:/,"");print;exit}' "${YAML}" 2>/dev/null)
[ -n "${PORT}" ] || PORT=1777

K2_PID=""
SLEEP_PID=""
cleanup() {
  [ -n "${SLEEP_PID}" ] && kill -TERM "${SLEEP_PID}" 2>/dev/null
  [ -n "${K2_PID}" ] && kill -TERM "${K2_PID}" 2>/dev/null
  [ -n "${K2_PID}" ] && wait "${K2_PID}" 2>/dev/null
  exit 0
}
trap cleanup TERM INT

resolve_k2_bin() {
  if [ -x "${K2_BIN}" ]; then
    printf '%s' "${K2_BIN}"
  elif [ -x "${K2_APP}" ]; then
    printf '%s' "${K2_APP}"
  fi
}

# D9 mitigation: if ~/.local/bin/k2 is a dangling symlink (e.g. during an app upgrade or removal),
# fall back to Kaitu.app; if neither is executable, stay resident and re-check every 60s instead
# of exiting into launchd's 2s ThrottleInterval respawn loop (~3.8 MB/day log storm).
ACTIVE_BIN="$(resolve_k2_bin)"
while [ -z "${ACTIVE_BIN}" ]; do
  echo "k2-user-launch: no executable k2 at ${K2_BIN} or ${K2_APP}; retrying in 60s" >&2
  sleep 60 &
  SLEEP_PID=$!
  wait "${SLEEP_PID}" 2>/dev/null || true
  SLEEP_PID=""
  ACTIVE_BIN="$(resolve_k2_bin)"
done

K2_VER=$("${ACTIVE_BIN}" version 2>/dev/null | head -n 1 || echo "unknown")
echo "k2-user-launch: starting ${K2_VER} via ${ACTIVE_BIN}" >&2

ready=0
attempt=0
while [ "${attempt}" -lt 6 ]; do
  attempt=$((attempt + 1))
  "${ACTIVE_BIN}" run -c "${YAML}" &
  K2_PID=$!
  for _ in 1 2 3 4 5 6; do
    sleep 0.5
    kill -0 "${K2_PID}" 2>/dev/null || break
    if curl -s -m 1 -X POST -d '{"action":"status"}' "http://127.0.0.1:${PORT}/api/core" >/dev/null 2>&1; then
      ready=1
      break
    fi
  done
  [ "${ready}" = "1" ] && break
  echo "k2-user-launch: attempt ${attempt}/6 did not come up (k2 exited or :${PORT} silent) - retrying in 2s" >&2
  kill -TERM "${K2_PID}" 2>/dev/null
  wait "${K2_PID}" 2>/dev/null
  K2_PID=""
  sleep 2
done

if [ "${ready}" != "1" ]; then
  echo "k2-user-launch: gave up after ${attempt} attempts; is :${PORT} held by another process? (lsof -nP -iTCP:${PORT} -sTCP:LISTEN)" >&2
  exit 1
fi

"${ACTIVE_BIN}" up "${YAML}" >/dev/null 2>&1 || echo "k2-user-launch: k2 up returned non-zero; the keepalive will retry" >&2
wait "${K2_PID}"
