#!/bin/bash
# One-shot self-checking root installer for the B architecture on Linux/omarchy.
# Adapted from templates/install-macos.sh. Re-runnable.
#
#   sudo bash install-linux.sh
#
# Order of operations (designed so the machine is never without a working egress for long):
#   1. preflight: Kaitu connected, config files present, mihomo -t passes
#   2. snapshot the before-state (evidence)
#   3. stop Clash Verge completely (GUI + service + orphaned core) — the 7897/TUN conflict
#   4. convert Kaitu to proxy mode (its own TUN disappears; only SOCKS5 127.0.0.1:1080 remains)
#   5. install + start mihomo-b.service, poll up to 35s for the TUN
#   6. install the keepalive timer
#   7. print before/after evidence
#   On any hard failure: remove the daemon, restore the previous proxy (rollback.sh), exit 1.
set -u

H=/home/fisherpeter
D=$H/.config/mihomo-tun
K=/usr/local/bin/k2
MH=$H/.local/bin/mihomo
REPO="$(cd "$(dirname "$0")" && pwd)"

say()  { echo "== $*"; }
fail() { echo "!! $*"; }

[ "$(id -u)" = "0" ] || { echo "run as root: sudo bash $0"; exit 2; }

say "preflight"
# 1. Kaitu connected?
ST=$($K status 2>/dev/null)
case "$ST" in
  *'"state": "connected"'*|*'"state":"connected"'*) echo "   Kaitu connected" ;;
  *) fail "Kaitu is not connected — pick a node in http://127.0.0.1:1777 first"; exit 1 ;;
esac
# 2. config files (data must already exist; scripts are installed below, checked then)
for f in config.yaml GeoSite.dat ruleset/China-Site.mrs ruleset/China-IP.mrs ruleset/Local-IP.mrs; do
  if [ ! -s "$D/$f" ]; then fail "$D/$f missing"; exit 1; fi
done
for f in start-b.sh stop-b.sh rollback.sh kaitu-proxy-keep.sh mihomo-b.service kaitu-proxy-keep.service kaitu-proxy-keep.timer; do
  if [ ! -s "$REPO/$f" ]; then fail "$REPO/$f missing"; exit 1; fi
done
echo "   config files present"
# 3. mihomo validates
if "$MH" -t -d "$D" -f "$D/config.yaml" 2>&1 | grep -q "test is successful"; then
  echo "   mihomo -t passed"
else
  fail "mihomo config test failed"; exit 1
fi
# 4. port 7897 must belong to Clash Verge right now (we are about to take it over), or be free
if ss -tlnp 2>/dev/null | grep -q '127.0.0.1:7897'; then
  echo "   7897 currently occupied (Clash Verge) — will be freed below"
fi

say "before-state snapshot"
echo "   default route: $(ip -o -4 route show default | head -1)"
echo "   egress ip:     $(curl -s -m 8 https://api.ipify.org 2>/dev/null || echo '?')"
echo "   tun devices:   $(ip -o link show type tun 2>/dev/null | awk -F': ' '{print $2}' | tr '\n' ' ')"

say "stopping Clash Verge (GUI + service + orphaned core)"
# GUI first, as the console user — killing the GUI as root works fine with pkill,
# but a graceful quit is unnecessary: verge restores nothing on sigterm that matters here.
pkill -f '/usr/bin/clash-verge' 2>/dev/null && echo "   GUI killed" || echo "   GUI not running"
sleep 1
systemctl stop clash-verge-service.service 2>/dev/null && echo "   service stopped" || echo "   service not running"
sleep 2
# Some builds leave the core alive holding 7897 and the Meta TUN
pkill -f 'verge-mihomo' 2>/dev/null && echo "   orphaned core killed" || true
sleep 1
ip link show Meta >/dev/null 2>&1 && echo "   WARNING: Meta TUN still present" || echo "   Meta TUN gone"
ss -tln 2>/dev/null | grep -q ':7897 ' && echo "   WARNING: 7897 still bound" || echo "   7897 free"

say "converting Kaitu to proxy mode"
URL=$(printf '%s' "$($K status 2>/dev/null)" | tr ',' '\n' | grep -o 'k2v5://[^"]*' | head -1)
# k2 status is Go JSON: & is escaped as \u0026 — unescape or the pin/ip params corrupt
URL=${URL//\\u0026/&}
if [ -z "$URL" ]; then
  fail "cannot read the connected node URL from k2 status"
  echo "   falling back: Clash Verge is stopped; restart it manually if needed"
  exit 1
fi
umask 077
cat > "$D/kaitu-proxy.yaml" <<EOF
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
chmod 600 "$D/kaitu-proxy.yaml"
chown "${SUDO_USER:-fisherpeter}" "$D/kaitu-proxy.yaml" 2>/dev/null || true
$K up "$D/kaitu-proxy.yaml" >/dev/null 2>&1
sleep 4
ST2=$($K status 2>/dev/null)
case "$ST2" in
  *'"mode": "proxy"'*|*'"mode":"proxy"'*) echo "   Kaitu in proxy mode" ;;
  *) fail "Kaitu did not enter proxy mode"; cat "$D/rollback.sh" >/dev/null 2>&1; . "$D/rollback.sh" 2>/dev/null; restore_previous_proxy 2>/dev/null; exit 1 ;;
esac
nc -z 127.0.0.1 1080 >/dev/null 2>&1 && echo "   SOCKS5 127.0.0.1:1080 open" || { fail "1080 not open"; exit 1; }

say "installing mihomo-b.service + keepalive timer"
install -m 0755 "$REPO/start-b.sh" "$D/start-b.sh"
install -m 0755 "$REPO/stop-b.sh" "$D/stop-b.sh"
install -m 0755 "$REPO/rollback.sh" "$D/rollback.sh"
install -m 0755 "$REPO/kaitu-proxy-keep.sh" "$D/kaitu-proxy-keep.sh"
install -m 0644 "$REPO/mihomo-b.service" /etc/systemd/system/mihomo-b.service
install -m 0644 "$REPO/kaitu-proxy-keep.service" /etc/systemd/system/kaitu-proxy-keep.service
install -m 0644 "$REPO/kaitu-proxy-keep.timer" /etc/systemd/system/kaitu-proxy-keep.timer
systemctl daemon-reload
systemctl enable mihomo-b.service >/dev/null 2>&1
systemctl enable kaitu-proxy-keep.timer >/dev/null 2>&1

say "starting mihomo-b.service"
systemctl restart mihomo-b.service
ok=0
for i in $(seq 1 35); do
  ip -o -4 addr show 2>/dev/null | grep -q "inet 198.18.0.1" && { ok=1; break; }
  sleep 1
done
if [ "$ok" != 1 ]; then
  fail "TUN never came up — rolling back"
  systemctl stop mihomo-b.service 2>/dev/null
  systemctl disable mihomo-b.service 2>/dev/null
  echo "--- last boot.log lines ---"
  tail -20 "$D/boot.log" 2>/dev/null
  # shellcheck source=/dev/null
  . "$D/rollback.sh" 2>/dev/null && restore_previous_proxy
  exit 1
fi
echo "   TUN up (198.18.0.1)"
systemctl start kaitu-proxy-keep.timer 2>/dev/null && echo "   keepalive timer running"

sleep 3
say "after-state evidence"
echo "   default route: $(ip -o -4 route show default | head -1)"
echo "   egress ip:     $(curl -s -m 10 https://api.ipify.org 2>/dev/null || echo '?')"
echo "   fake-ip check: $(getent ahostsv4 www.google.com 2>/dev/null | awk 'NR==1{print $1}')"
echo "   tun devices:   $(ip -o link show type tun 2>/dev/null | awk -F': ' '{print $2}' | tr '\n' ' ')"
echo "   baidu direct:  $(curl -s -o /dev/null -m 8 -w '%{http_code}' https://www.baidu.com/ 2>/dev/null)"
echo "   lan gateway:   $(curl -s -o /dev/null -m 4 -w '%{http_code}' http://192.168.31.1/ 2>/dev/null)"
echo
echo "done — now run as the user:  ~/apps/kaitu-proxy/linux/acceptance-check.sh --country US"
