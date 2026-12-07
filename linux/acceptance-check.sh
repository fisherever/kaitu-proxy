#!/bin/bash
# Acceptance check for a freshly deployed mihomo + Kaitu node. Linux edition.
#
#   ./acceptance-check.sh                 # core checks
#   ./acceptance-check.sh --country US    # also assert egress country
#   sudo ./acceptance-check.sh --tcpdump enp7s0   # also capture the wire (needs sudo)
#
# Prints [PASS]/[FAIL]/[WARN] per check and exits with the number of failures.
# Run it as the logged-in user, after the daemons are loaded.
set -u

D="${MIHOMO_DIR:-$HOME/.config/mihomo-tun}"
K=/usr/local/bin/k2
EXPECT_COUNTRY=""
NIC=""
while [ $# -gt 0 ]; do
  case "$1" in
    --country) EXPECT_COUNTRY="${2:-}"; shift 2 ;;
    --tcpdump) NIC="${2:-}"; shift 2 ;;
    -h|--help) sed -n '2,12p' "$0"; exit 0 ;;
    *) echo "unknown arg: $1" >&2; exit 2 ;;
  esac
done

PASS=0; FAIL=0; WARN=0
ok()   { PASS=$((PASS+1)); printf '  [PASS] %s\n' "$1"; }
bad()  { FAIL=$((FAIL+1)); printf '  [FAIL] %s\n' "$1"; }
warn() { WARN=$((WARN+1)); printf '  [WARN] %s\n' "$1"; }

SECRET=$(sed -n 's/^secret: *"\(.*\)".*/\1/p' "$D/config.yaml" 2>/dev/null | head -1)
CTL=$(sed -n 's/^external-controller: *//p' "$D/config.yaml" 2>/dev/null | head -1 | tr -d ' "')
CTL="${CTL:-127.0.0.1:9099}"
api() { curl -s -m 8 -H "Authorization: Bearer $SECRET" "http://$CTL$1"; }

echo "== 1. files =="
for f in config.yaml GeoSite.dat ruleset/China-Site.mrs ruleset/China-IP.mrs ruleset/Local-IP.mrs; do
  [ -s "$D/$f" ] && ok "$f present" || bad "$f missing or empty"
done

echo "== 2. binaries and Kaitu =="
if command -v mihomo >/dev/null 2>&1; then ok "mihomo: $(mihomo -v 2>&1 | head -1)"
elif [ -x "$HOME/.local/bin/mihomo" ]; then ok "mihomo: $("$HOME/.local/bin/mihomo" -v 2>&1 | head -1)"
else bad "mihomo binary not found on PATH or ~/.local/bin"; fi

ST=$(sudo -n "$K" status 2>/dev/null || "$K" status 2>/dev/null)
case "$ST" in *'"state":"connected"'*|*'"state": "connected"'*) ok "Kaitu connected";; *) bad "Kaitu not connected (connect a node in the web UI first)";; esac
case "$ST" in *'"mode":"proxy"'*|*'"mode": "proxy"'*) ok "Kaitu in proxy mode";; *) bad "Kaitu not in proxy mode (run: k2b-node sync)";; esac
K2_PID=$(systemctl show -p MainPID --value kaitu.service 2>/dev/null || true)
if [ -n "$K2_PID" ] && [ "$K2_PID" -gt 0 ] 2>/dev/null; then
  K2_UID=$(ps -o uid= -p "$K2_PID" 2>/dev/null | tr -d ' ')
  CAP_EFF=$(awk '/^CapEff:/{print $2}' "/proc/$K2_PID/status" 2>/dev/null || echo "?")
  if [ "$K2_UID" != "0" ] && [ "$CAP_EFF" = "0000000000000000" ]; then
    ok "k2 daemon isolated non-root (uid=$K2_UID, CapEff=$CAP_EFF)"
  else
    warn "k2 daemon running as uid=${K2_UID:-?} CapEff=${CAP_EFF} (recommend: linux/kaitu-nonroot.conf)"
  fi
fi
curl -s -m 6 -x socks5h://127.0.0.1:1080 https://api.ipify.org >/dev/null 2>&1 && ok "SOCKS5 egress 127.0.0.1:1080 open" || bad "SOCKS5 egress 1080 closed"

echo "== 3. tunnel and controller =="
ip -o -4 addr show 2>/dev/null | grep -q "inet 198.18.0.1" && ok "TUN up (198.18.0.1)" || bad "TUN not up"
V=$(api /version 2>/dev/null)
[ -n "$V" ] && ok "controller reachable: $V" || bad "controller $CTL unreachable (secret mismatch?)"
api /configs | grep -q '"mode":"rule"\|"mode": "rule"' && ok "mode=rule" || warn "mode is not rule"
api /configs | grep -q '"ipv6":false\|"ipv6": false' && ok "ipv6 disabled in mihomo" || warn "mihomo ipv6 not false"

echo "== 4. rules =="
api /rules > /tmp/acc_rules.json 2>/dev/null
python3 - <<'PY' || bad "rule table check failed"
import json,sys
try: rs=json.load(open('/tmp/acc_rules.json'))['rules']
except Exception: sys.exit(1)
first=rs[0] if rs else {}
payload=str(first.get('payload',''))
if 'DstPort,443' in payload or 'dst-port,443' in payload.lower():
    print(f'  [PASS] QUIC reject is rule #1 ({len(rs)} rules)')
else:
    print(f'  [FAIL] QUIC reject is not rule #1 -> {first.get("type")} {payload[:40]}')
    sys.exit(0)
geos=[r for r in rs if r['type']=='GeoSite' and r['payload']=='google']
print('  [PASS] GEOSITE,google present' if geos else '  [FAIL] GEOSITE,google missing')
PY

echo "== 5. egress =="
IP=$(curl -s -m 12 https://api.ipify.org 2>/dev/null)
if [ -n "$IP" ]; then
  GEO=$(curl -s -m 10 "https://ipinfo.io/$IP/json" 2>/dev/null | python3 -c 'import sys,json;d=json.load(sys.stdin);print(d.get("country","?"),d.get("city","?"),d.get("org","?")[:40])' 2>/dev/null)
  ok "egress $IP  ($GEO)"
  if [ -n "$EXPECT_COUNTRY" ]; then
    case "$GEO" in "$EXPECT_COUNTRY"*) ok "egress country is $EXPECT_COUNTRY";; *) bad "egress country is not $EXPECT_COUNTRY ($GEO)";; esac
  fi
else bad "no egress IP (tunnel down?)"; fi

echo "== 6. what the far end sees =="
ECS=$(curl -s -m 12 'https://dns.google/resolve?name=o-o.myaddr.l.google.com&type=TXT' 2>/dev/null | grep -o 'edns0-client-subnet [0-9./]*' | head -1)
[ -n "$ECS" ] && ok "Google reports: $ECS" || warn "no ECS answer from dns.google"

echo "== 7. DNS hijack =="
HIJACK=0
for s in 8.8.8.8 1.1.1.1 114.114.114.114 223.5.5.5; do
  a=$(DNS_SERVER="$s" timeout 4 python3 - <<'PYEOF' 2>/dev/null
import os, socket, struct, random
tid = random.randint(0, 65535)
q = struct.pack('>HHHHHH', tid, 0x0100, 1, 0, 0, 0)
for part in 'www.google.com'.split('.'):
    q += bytes([len(part)]) + part.encode()
q += bytes([0]) + struct.pack('>HH', 1, 1)
sk = socket.socket(socket.AF_INET, socket.SOCK_DGRAM); sk.settimeout(3)
sk.sendto(q, (os.environ['DNS_SERVER'], 53))
d, _ = sk.recvfrom(512)
ancount = struct.unpack('>H', d[6:8])[0]
if ancount:
    print('.'.join(str(b) for b in d[-4:]))
PYEOF
)
  case "$a" in 198.18.*) HIJACK=$((HIJACK+1)) ;; esac
done
[ "$HIJACK" = 4 ] && ok "all 4 resolvers answer fake-ip" || bad "only $HIJACK/4 resolvers hijacked (a real IP means a leak)"

echo "== 8. routing of the critical hosts =="
export ACC_SECRET="$SECRET" ACC_CTL="$CTL"
python3 - <<'PY'
import json, os, subprocess, sys, time, urllib.request
hosts = ["github.com", "mail.google.com", "gemini.google.com", "ssl.gstatic.com"]
secret, ctl = os.environ["ACC_SECRET"], os.environ["ACC_CTL"]

def conns():
    req = urllib.request.Request(f"http://{ctl}/connections",
                                 headers={"Authorization": f"Bearer {secret}"})
    try:
        return json.load(urllib.request.urlopen(req, timeout=5)).get("connections") or []
    except Exception:
        return []

procs = [subprocess.Popen(["curl", "-s", "-o", "/dev/null", "-m", "10",
                           f"https://{h}/?acc={int(time.time())}{i}"]) for i, h in enumerate(hosts)]
seen = {}
deadline = time.time() + 14
while time.time() < deadline:
    for c in conns():
        meta = c.get("metadata") or {}
        host = (meta.get("host") or meta.get("sniffHost") or "").lower()
        rule = c.get("rule") or ""
        payload = c.get("rulePayload") or ""
        for want in hosts:
            if want in host and host:
                seen.setdefault(want, set()).add(f"{rule}:{payload}"[:46])
    if all(p.poll() is not None for p in procs) and len(seen) >= 3:
        break
    time.sleep(0.25)
for p in procs:
    p.wait(timeout=12)

bad = 0
for want in hosts:
    rules = seen.get(want)
    if not rules:
        print(f"  [WARN] {want}: no connection observed")
        continue
    text = " | ".join(sorted(rules))
    if "China-Site" in text or "China-IP" in text:
        print(f"  [FAIL] {want} matched a China rule set -> {text}")
        bad += 1
    else:
        print(f"  [PASS] {want} -> {text}")
sys.exit(1 if bad else 0)
PY
[ $? -eq 0 ] || FAIL=$((FAIL+1))

echo "== 9. IPv6 and tunnel coverage =="
V6=$(ip -o -6 addr show scope global 2>/dev/null | grep -vc 'fd7a\|fdb8\|fdfe' || true)
[ "${V6:-0}" -eq 0 ] && ok "no global IPv6 address" || bad "$V6 global IPv6 address(es) present - traffic can bypass the TUN"
TUN=$(ip -4 -o addr show 2>/dev/null | awk '/198\.18\.0\.1\//{print $2; exit}')
if [ -z "$TUN" ]; then
  bad "cannot identify the TUN interface (198.18.0.1)"
else
  MISS=""
  for ip in 1.1.1.1 8.8.8.8 64.0.0.1 128.0.0.1 200.0.0.1 223.5.5.5; do
    i=$(ip route get "$ip" 2>/dev/null | awk '{for(k=1;k<=NF;k++) if($k=="dev"){print $(k+1); exit}}')
    [ "$i" = "$TUN" ] || MISS="$MISS $ip(${i:-none})"
  done
  [ -z "$MISS" ] && ok "tunnel covers all IPv4 (6 probes -> $TUN)" \
                 || bad "tunnel coverage broken, bypassing $TUN:$MISS"
fi
python3 - <<'PY'
import socket
leak=False
for a in ('2606:4700:4700::1111','2001:4860:4860::8888'):
    s=socket.socket(socket.AF_INET6, socket.SOCK_STREAM); s.settimeout(4)
    try:
        s.connect((a,443)); leak=True
    except Exception:
        pass
    finally:
        s.close()
print('  [FAIL] IPv6 can still reach the internet' if leak else '  [PASS] IPv6 egress blocked')
PY

echo "== 10. regression =="
for u in https://www.baidu.com/ https://www.feishu.cn/ https://github.com/ http://www.qq.com/; do
  code=$(curl -s -o /dev/null -m 12 -w '%{http_code}' "$u" 2>/dev/null); rc=$?
  if [ "$rc" -ne 0 ]; then
    bad "$u -> transport failed (curl exit $rc)"
  elif [ "${code:-0}" -ge 500 ]; then
    warn "$u -> $code (reachable; origin or WAF returned 5xx)"
  else
    ok "$u -> $code"
  fi
done
GW=$(ip -o -4 route show default 2>/dev/null | awk '{print $3; exit}')
[ -n "$GW" ] && { curl -s -o /dev/null -m 5 "http://$GW/" && ok "LAN gateway $GW reachable" || warn "LAN gateway $GW not answering HTTP (may be normal)"; }
tailscale status >/dev/null 2>&1 && ok "Tailscale online" || warn "Tailscale not up"

echo "== 10b. lan173/us-wifi untouched =="
pgrep -f '/opt/lan173/mihomo' >/dev/null && ok "lan173 mihomo alive" || warn "lan173 mihomo not running"
pgrep -f '/opt/us-wifi/mihomo' >/dev/null && ok "us-wifi mihomo alive" || warn "us-wifi mihomo not running"
ss -tln 2>/dev/null | grep -q ':11739 ' && ok "lan173 tproxy 11739 listening" || warn "11739 not listening"
ss -tln 2>/dev/null | grep -q ':11749 ' && ok "us-wifi tproxy 11749 listening" || warn "11749 not listening"

if [ -n "$NIC" ]; then
  echo "== 11. wire capture on $NIC (12s) =="
  TMP=$(mktemp /tmp/acc_dns.XXXX.pcap)
  sudo -n tcpdump -i "$NIC" -n -p -c 200 -U -w "$TMP" 'port 53 or port 853' 2>/dev/null &
  TP=$!
  sleep 2
  resolvectl flush-caches 2>/dev/null
  for h in www.google.com mail.google.com github.com www.baidu.com; do curl -s -o /dev/null -m 6 "https://$h/?r=$RANDOM" 2>/dev/null; done
  sleep 6; kill $TP 2>/dev/null; sleep 1
  LEAK=$(sudo -n tcpdump -r "$TMP" -n 2>/dev/null | grep -icE 'google|github|8\.8\.8\.8|1\.1\.1\.1')
  if [ "${LEAK:-1}" -eq 0 ]; then ok "no plaintext DNS for proxied hosts on the wire"; else bad "$LEAK plaintext DNS packet(s) for proxied hosts"; fi
  rm -f "$TMP"
fi

echo
echo "== summary =="
printf '  PASS %d   FAIL %d   WARN %d\n' "$PASS" "$FAIL" "$WARN"
echo "  manual: open a page in a browser with the cache disabled and confirm"
echo "          every resource reports h2 (any h3 means the QUIC rule is not first)."
exit "$FAIL"
