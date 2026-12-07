#!/bin/bash
# One-shot root installer for the mihomo + Kaitu B architecture.
#
#   sudo bash templates/install-macos.sh
#
# macOS requires interactive sudo, so this cannot be driven remotely. Everything the operator
# needs in order to judge success is printed from *inside* the script, because the machine's
# network is being cut over while it runs and they may lose visibility into it.
#
# Idempotent: safe to re-run. If the TUN never comes up it restores the previous proxy and exits
# non-zero, so a failed install does not leave the machine offline.
#
# Per-device: substitute __HOME__ (see README), and set PREVIOUS_PROXY in rollback.sh.
set -u

[ "$(id -u)" = 0 ] || { echo "run with sudo: sudo bash $0"; exit 1; }
U="${SUDO_USER:-$(stat -f %Su /dev/console)}"
[ "$U" = "root" ] && { echo "cannot infer the logged-in user; run via sudo, not as root directly"; exit 1; }
H="/Users/$U"
D="$H/.config/mihomo-tun"
K=$([ -x "$H/.local/bin/k2" ] && echo "$H/.local/bin/k2" || echo /Applications/Kaitu.app/Contents/MacOS/k2)
MH="$H/.local/bin/mihomo"
SRC="$(cd "$(dirname "$0")" && pwd)"
PLIST_SRC="$SRC/local.mihomo.k2b.plist"
KEEP_SRC="$SRC/local.mihomo.kaitu-proxy-keep.plist"
PLIST_DST=/Library/LaunchDaemons/local.mihomo.k2b.plist

fails=0
say()  { printf '%s\n' "$*"; }
pass() { printf '  [PASS] %s\n' "$1"; }
bad()  { fails=$((fails+1)); printf '  [FAIL] %s\n' "$1"; }
warn() { printf '  [WARN] %s\n' "$1"; }

say "== preflight =="
say "  user: $U   home: $H"
[ -x "$MH" ]   && pass "mihomo at $MH"   || bad "mihomo missing at $MH"
[ -f "$D/config.yaml" ] && pass "config.yaml present" || bad "config.yaml missing"
for f in GeoSite.dat ruleset/China-Site.mrs; do
  [ -s "$D/$f" ] && pass "$f present" || bad "$f missing"
done
[ -r "$D/rollback.sh" ] && pass "rollback.sh present" || bad "rollback.sh missing (see README)"
[ -f "$PLIST_SRC" ] && pass "daemon plist staged" || bad "plist missing: $PLIST_SRC"

KSTATE=""
if [ -x "$K" ]; then
  KSTATE=$("$K" status 2>/dev/null)
  case "$KSTATE" in
    *'"state":"connected"'*|*'"state": "connected"'*) pass "Kaitu connected";;
    *) bad "Kaitu not connected - open the App, pick a node, press Connect";;
  esac
else
  bad "Kaitu CLI not found at $K"
fi
nc -z 127.0.0.1 1080 >/dev/null 2>&1 && pass "SOCKS5 1080 listening" \
  || bad "SOCKS5 1080 not listening - run: k2b-node sync"
[ -f "$D/kaitu-proxy.yaml" ] || warn "kaitu-proxy.yaml absent; Kaitu may still be in TUN mode"

if [ "$fails" -gt 0 ]; then
  say ""
  say "Preflight failed ($fails). Nothing was changed. Fix the [FAIL] lines and re-run."
  exit 1
fi

# Snapshot before the cutover: after it, the old client is gone and these values are unrecoverable.
BEFORE_EGRESS=$(curl -s -m 8 https://api.ipify.org 2>/dev/null)
BEFORE_7897=$(lsof -nP -iTCP:7897 -sTCP:LISTEN 2>/dev/null | awk 'NR==2{print $1" pid="$2}')

say ""
say "== stopping the previous client =="
# shellcheck source=/dev/null
. "$D/rollback.sh"
if [ "${PREVIOUS_PROXY:-kaitu}" = "clash" ]; then
  # Quitting a GUI app as root silently does nothing - it must run as the console user.
  sudo -u "$U" osascript -e "quit app \"$(basename "${CLASH_APP%.app}")\"" >/dev/null 2>&1 \
    && say "   asked the previous client to quit" || warn "could not ask the previous client to quit"
  sleep 3
  # Several Clash Verge builds leave the core running after the GUI exits; it would keep the
  # ports and its own TUN, and the two kernels would fight.
  pkill -f "clash-verge-service|verge-mihomo|clash-meta" 2>/dev/null && say "   stopped a leftover core"
  sleep 2
else
  say "   PREVIOUS_PROXY=${PREVIOUS_PROXY:-kaitu}: no client to stop"
fi
pkill -f "$MH" 2>/dev/null && say "   stopped a running mihomo"

say ""
say "== installing the daemon =="
cp "$PLIST_SRC" "$PLIST_DST" || { bad "could not write $PLIST_DST"; exit 1; }
chown root:wheel "$PLIST_DST"; chmod 644 "$PLIST_DST"
# bootout first so a re-run does not fail with "service already loaded"
launchctl bootout system/local.mihomo.k2b >/dev/null 2>&1
launchctl bootstrap system "$PLIST_DST" && pass "daemon bootstrapped" || bad "bootstrap failed"

say "   waiting for the TUN (up to 35s)"
ok=0
for i in $(seq 1 35); do
  if ifconfig 2>/dev/null | grep -q "inet 198.18.0.1"; then ok=1; say "   TUN up after ${i}s"; break; fi
  sleep 1
done
if [ "$ok" != "1" ]; then
  say ""
  say "TUN never came up - restoring the previous proxy"
  launchctl bootout system/local.mihomo.k2b >/dev/null 2>&1
  rm -f "$PLIST_DST"
  restore_previous_proxy
  say "Install aborted. Machine should be back on its previous proxy."
  exit 1
fi

say ""
say "== installing the user-level keepalive =="
# Bootstrapping into the user's GUI domain from root works and saves a second manual step.
if [ -f "$KEEP_SRC" ]; then
  launchctl bootout "gui/$(id -u "$U")/local.mihomo.kaitu-proxy-keep" >/dev/null 2>&1
  launchctl bootstrap "gui/$(id -u "$U")" "$KEEP_SRC" \
    && pass "keepalive loaded for $U" || warn "keepalive not loaded; the daemon still works without it"
fi

say ""
say "== evidence =="
"$K" status 2>/dev/null | /usr/bin/python3 -c 'import sys,json;d=json.load(sys.stdin);print("  kaitu:",d.get("state"),"| mode:",d.get("config",{}).get("mode"))' 2>/dev/null
say "  before: egress ${BEFORE_EGRESS:-?} | 7897 owner ${BEFORE_7897:-none}"
say "  after:  egress $(curl -s -m 10 https://api.ipify.org 2>/dev/null)"
say "  7897 owner now: $(lsof -nP -iTCP:7897 -sTCP:LISTEN 2>/dev/null | awk 'NR==2{print $1" pid="$2}')"
say "  DNS www.google.com -> $(dscacheutil -q host -a name www.google.com 2>/dev/null | awk '/ip_address/{print $2;exit}')  (expect 198.18.x)"
say "  global IPv6: $(ifconfig 2>/dev/null | grep inet6 | grep -vc 'fe80\|::1\|fdfe\|fd7a')  (expect 0)"
say "  proxied probe: $(curl -s -o /dev/null -m 10 -w '%{http_code}' https://www.gstatic.com/generate_204)  (expect 204)"
say "  domestic probe: $(curl -s -o /dev/null -m 10 -w '%{http_code}' http://www.baidu.com/)  (expect 200)"
say "  system proxy: $(scutil --proxy 2>/dev/null | awk '/HTTPEnable/{print "HTTPEnable="$2}')  (0 is expected in B mode)"

say ""
if [ "$fails" -eq 0 ]; then
  say "INSTALL OK. Now run the full gate as the logged-in user:"
  say "  ./scripts/acceptance-check.sh --country US"
else
  say "INSTALL FINISHED WITH $fails PROBLEM(S) - read the [FAIL] lines above."
fi
exit "$fails"
