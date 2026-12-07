#!/bin/bash
# Non-root k2 LaunchAgent wrapper: starts `k2 run`, waits for :1777, then immediately runs `k2 up`.
# Eliminates the up-to-120s cold-boot outage window (previously waiting on kaitu-proxy-keep).
# Per-device: substitute __HOME__ (or let templates/switch-k2-nonroot.sh install it).
set -euo pipefail
export LANG=C

H="__HOME__"
K2_BIN="${H}/.local/bin/k2"
YAML="${H}/.config/mihomo-tun/kaitu-proxy.yaml"

"${K2_BIN}" run &
K2_PID=$!

cleanup() {
  kill -TERM "${K2_PID}" 2>/dev/null || true
  wait "${K2_PID}" 2>/dev/null || true
  exit 0
}
trap cleanup TERM INT

for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16; do
  kill -0 "${K2_PID}" 2>/dev/null || exit 1
  if curl -s -m 1 -X POST -d '{"action":"status"}' http://127.0.0.1:1777/api/core >/dev/null 2>&1; then
    break
  fi
  sleep 0.5
done

if [ -f "${YAML}" ]; then
  "${K2_BIN}" up "${YAML}" >/dev/null 2>&1 || true
fi

wait "${K2_PID}"
