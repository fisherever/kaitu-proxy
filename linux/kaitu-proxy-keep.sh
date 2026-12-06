#!/bin/bash
# B-mode keepalive (Linux, systemd timer every 120s)
#   healthy = state=connected and mode=proxy -> exit silently
#   connected but mode=tun (a node was picked and connected in the web UI) -> rewrite that
#       node's URL into proxy mode, preserving the chosen node
#   offline -> reconnect using the saved credentials
# Pure bash + sed, no python/yaml dependency.

H=/home/fisherpeter
pgrep -f "$H/.local/bin/mihomo" >/dev/null 2>&1 || exit 0

K=/usr/local/bin/k2
Y=$H/.config/mihomo-tun/kaitu-proxy.yaml

# k2 talks to the root daemon; this timer runs as root so no sudo needed.
S=$($K status 2>/dev/null)
ST=$(printf '%s' "$S" | sed -n 's/.*"state"[[:space:]]*:[[:space:]]*"\([a-z]*\)".*/\1/p' | head -1)
M=$(printf '%s' "$S" | sed -n 's/.*"mode"[[:space:]]*:[[:space:]]*"\([a-z]*\)".*/\1/p' | head -1)

[ "$ST" = "connected" ] && [ "$M" = "proxy" ] && exit 0

# k2 is mid-recovery: do NOT touch it. Forcing k2 up here would reset a tunnel that is already
# recovering on its own, manufacturing the egress churn this script exists to prevent.
case "$ST" in
  connecting|reconnecting) exit 0 ;;
esac

# Alive but in tun mode: take the current node URL and rewrite it as proxy mode
if [ "$ST" = "connected" ]; then
  # Parse the JSON; do not text-process it. `tr ',' '\n'` splits the URL at commas inside the
  # account JWT, so the match returns empty and the rewrite never fires — and Go escapes & as
  # the literal \u0026, which text extraction keeps verbatim and corrupts the yaml.
  PY=$(command -v python3 || echo /usr/bin/python3)
  URL=$(printf '%s' "$S" | "$PY" -c '
import sys, json
try:
    d = json.load(sys.stdin)
except Exception:
    sys.exit(0)
for r in (d.get("config", {}).get("routes") or []):
    v = str(r.get("via") or "")
    if v.startswith("k2v5://"):
        print(v)
        break
' 2>/dev/null)
  if [ -n "$URL" ]; then
    umask 077
    cat > "$Y" <<EOF
server: "$URL"
mode: proxy
proxy:
  listen: 127.0.0.1:1080
dns:
  direct:
    - 114.114.114.114:53
    - 223.5.5.5:53
  proxy:
    - 8.8.8.8:53
    - 1.1.1.1:53
routes:
  - match:
      all: true
    via: "$URL"
EOF
    chmod 600 "$Y"
    $K up "$Y" >/dev/null 2>&1
  fi
  # Connected either way: never fall through to the offline branch, which would overwrite a
  # fresh App pick with the stale saved yaml.
  exit 0
fi

# Offline: fall back to the saved credentials
[ -s "$Y" ] && $K up "$Y" >/dev/null 2>&1
exit 0
