#!/bin/bash
# B-mode keepalive (user-level LaunchAgent, StartInterval 120)
#   healthy = state=connected and mode=proxy -> exit silently
#   connected but mode=tun (a node was picked and connected in the App) -> rewrite that node's
#       URL into proxy mode, preserving the chosen node
#   offline -> reconnect using the saved credentials
# Pure bash + sed, no python/yaml dependency.
#
# Per-device: substitute __HOME__ (see README).
# The guard checks the mihomo process only, so it stays correct if the launchd label is renamed.
H=__HOME__
pgrep -f "$H/.local/bin/mihomo" >/dev/null 2>&1 || exit 0

K=$([ -x "$H/.local/bin/k2" ] && echo "$H/.local/bin/k2" || echo /Applications/Kaitu.app/Contents/MacOS/k2)
Y=$H/.config/mihomo-tun/kaitu-proxy.yaml

S=$($K status 2>/dev/null)
ST=$(printf '%s' "$S" | sed -n 's/.*"state"[[:space:]]*:[[:space:]]*"\([a-z]*\)".*/\1/p' | head -1)
M=$(printf '%s' "$S" | sed -n 's/.*"mode"[[:space:]]*:[[:space:]]*"\([a-z]*\)".*/\1/p' | head -1)

[ "$ST" = "connected" ] && [ "$M" = "proxy" ] && exit 0

# k2 is mid-recovery (network blip or server re-race): do NOT touch it.
# Falling through to `k2 up` here would force-reset a tunnel that is already
# recovering on its own, manufacturing exactly the egress churn this script
# is meant to prevent.
case "$ST" in
  connecting|reconnecting) exit 0 ;;
esac

# Alive but in tun mode: take the current node URL and rewrite it as proxy mode
if [ "$ST" = "connected" ]; then
  # Extract the URL by parsing the JSON, not by text-processing it. Two traps make text
  # extraction wrong here:
  #   1. k2 status is pretty-printed JSON, and the via URL can contain commas (the account
  #      JWT is base64 and may), so `tr ',' '\n'` splits the URL in half and the match fails
  #      silently -> empty URL -> the rewrite never happens.
  #   2. Go's json.Marshal escapes & as the literal six characters \u0026, which text
  #      extraction keeps verbatim; the rewritten yaml then merges its query parameters into
  #      one broken parameter and `k2 up` fails with a pin mismatch.
  # python3 is already a hard dependency of k2b-node, so this adds nothing.
  URL=$(printf '%s' "$S" | /usr/bin/python3 -c '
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
  # URL empty or not: either way we have a live connection and must NOT fall
  # through to the offline branch below — doing so would overwrite the user's
  # fresh App pick with the stale saved yaml.
  exit 0
fi

# Offline: fall back to the saved credentials
[ -s "$Y" ] && $K up "$Y" >/dev/null 2>&1
exit 0
