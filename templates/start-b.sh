#!/bin/bash
# B-architecture launcher (root) — Kaitu (SOCKS5 1080) → mihomo (TUN + rules + fake-ip DNS)
#
# Per-device changes: the three variables below (H, K, MH), PREVIOUS_PROXY in rollback.sh, and
# nothing else — the link rebuild detects the default-route interface and its medium at runtime.
#
# DNS is the most fragile part: service config says 198.18.0.2, but the active resolver can
# still be pinned to DHCP (macOS only pushes prefs down to the State layer when the link is
# rebuilt). Hence four escalating stages:
#   1) networksetup writes service config (skipping Tailscale so MagicDNS survives)
#   2) HUP configd + flush the resolver cache
#   3) still broken -> bounce the default-route interface to rebuild the link
#   4) background watchdog re-checks every 60s using REAL resolution, not the config
#
# Per-device: substitute __HOME__ (see README). rollback.sh must sit next to config.yaml.
#
# The home directory is a placeholder, not $HOME: launchd runs this script as root,
# where $HOME is /var/root.
H=__HOME__
D=$H/.config/mihomo-tun
K=$([ -x "$H/.local/bin/k2" ] && echo "$H/.local/bin/k2" || echo /Applications/Kaitu.app/Contents/MacOS/k2)
MH=$H/.local/bin/mihomo

# Shared rollback target. See rollback.sh — PREVIOUS_PROXY selects kaitu / clash / none.
# shellcheck source=/dev/null
[ -r "$D/rollback.sh" ] || { echo "warning: $D/rollback.sh missing; rollback will not restore the previous proxy"; }
# Truncate (": >"), never rename — after a rename the process keeps writing to the old inode
# and rotation achieves nothing. "exec >>" is O_APPEND, so a truncate resumes at offset 0
# with no sparse hole.
LOGMAX=$((20*1024*1024))
rotate_log() {
  [ -f "$D/boot.log" ] || return 0
  [ "$(stat -f %z "$D/boot.log")" -gt "$LOGMAX" ] || return 0
  tail -c 5242880 "$D/boot.log" > "$D/boot.log.1" 2>/dev/null
  : > "$D/boot.log"
}
rotate_log

exec >> "$D/boot.log" 2>&1
echo "=== $(date '+%F %T') start-b v6 ==="

services() {
  networksetup -listallnetworkservices | tail -n +2 | while IFS= read -r s; do
    case "$s" in \**) continue ;; esac
    [ "$s" = "Tailscale" ] && continue
    [ -n "$s" ] && echo "$s"
  done
}

# Functional criterion: real resolution must return a fake-ip (198.18.x)
dns_works() {
  ip=$(dscacheutil -q host -a name www.google.com 2>/dev/null | awk '/ip_address/ {print $2; exit}')
  case "$ip" in 198.18.*) return 0 ;; *) echo "    bad resolution: www.google.com -> ${ip:-none}"; return 1 ;; esac
}

write_prefs() {
  services | while IFS= read -r s; do
    networksetup -setdnsservers "$s" 198.18.0.2 >/dev/null 2>&1
  done
  networksetup -setdnsservers "Tailscale" Empty >/dev/null 2>&1
  disable_v6
}

# IPv6 must be off: mihomo runs ipv6:false and its TUN has no v6 address, so v6 traffic
# never enters mihomo at all — it leaves with the host's real IPv6 address.
# Effect: the real v6 address is exposed to the far end, and an app with its own DoH can
# fetch AAAA and bypass the proxy entirely.
# Tailscale is left alone (it has its own utun and only carries v6 inside the tailnet).
disable_v6() {
  services | while IFS= read -r s; do
    networksetup -setv6off "$s" >/dev/null 2>&1
  done
}

restore_v6() {
  services | while IFS= read -r s; do
    networksetup -setv6automatic "$s" >/dev/null 2>&1
  done
}

flush_dns() {
  killall -HUP configd 2>/dev/null
  sleep 1
  dscacheutil -flushcache 2>/dev/null
  killall -HUP mDNSResponder 2>/dev/null
  sleep 2
}

apply_dns() {
  local i
  for i in 1 2 3; do
    write_prefs; flush_dns
    dns_works && { echo "  DNS ok (round $i, prefs+flush)"; return 0; }
    if [ "$i" = "2" ]; then relink_link; fi
  done
  dns_works && { echo "  DNS ok (after link rebuild)"; return 0; }
  echo "  DNS still broken"
  return 1
}

restore_dns() {
  services | while IFS= read -r s; do networksetup -setdnsservers "$s" Empty >/dev/null 2>&1; done
  flush_dns
}

rollback() {
  echo "HARD FAIL -> restoring the previous proxy"
  restore_dns
  restore_v6
  # shellcheck source=/dev/null
  [ -r "$D/rollback.sh" ] && . "$D/rollback.sh" && restore_previous_proxy \
    || echo "   rollback.sh missing - start your previous client manually"
}

# Link rebuild, medium-agnostic (issue #2).
#
# The original bounced Wi-Fi power on a hard-coded interface. Two ways that breaks:
#   - a wired machine has no airport power to cycle, so the rebuild silently does nothing
#   - bouncing "the Wi-Fi service" on a machine whose Wi-Fi is policy-pinned (on but not
#     joined, kept that way deliberately) makes it auto-join the home SSID
# So: find the interface carrying the default route, and bounce it the way that medium allows.
# Never touch an interface that is not carrying the default route.
default_nic() {
  netstat -rn -f inet 2>/dev/null | awk '/^default/ && $NF !~ /^utun/ {print $NF; exit}'
}

nic_is_wifi() {
  networksetup -listallhardwareports 2>/dev/null \
    | awk -v d="$1" '/Hardware Port: (Wi-Fi|AirPort)/{f=1;next} f&&/Device:/{if($2==d)print "yes"; f=0}'
}

tun_iface() {
  ifconfig 2>/dev/null | awk '/^utun[0-9]+:/{n=$1} /inet 198\.18\.0\.1 /{sub(":","",n); print n; exit}'
}

# Coverage is judged by where packets actually go, not by the shape of the route table.
coverage_ok() {
  local t i
  t=$(tun_iface)
  [ -n "$t" ] || return 1
  for i in 1.1.1.1 8.8.8.8 200.0.0.1; do
    [ "$(route get "$i" 2>/dev/null | awk '/interface:/{print $2}')" = "$t" ] || return 1
  done
  return 0
}

relink_link() {
  local nic; nic=$(default_nic)
  if [ -z "$nic" ]; then echo "    no default-route interface found, skipping rebuild"; return 1; fi
  if [ -n "$(nic_is_wifi "$nic")" ]; then
    echo "    rebuilding Wi-Fi link ($nic)"
    networksetup -setairportpower "$nic" off >/dev/null 2>&1
    sleep 4
    networksetup -setairportpower "$nic" on >/dev/null 2>&1
  else
    echo "    rebuilding wired link ($nic down/up)"
    ifconfig "$nic" down 2>/dev/null
    sleep 3
    ifconfig "$nic" up 2>/dev/null
  fi
  local i
  for i in $(seq 1 12); do
    sleep 5
    ifconfig "$nic" 2>/dev/null | grep -q "inet " && break
  done
  echo "    link back: $(ifconfig "$nic" 2>/dev/null | awk '/inet /{print $2; exit}')"
  sleep 2
}

pkill -f "$MH" 2>/dev/null && sleep 2

$K up "$D/kaitu-proxy.yaml" >/dev/null 2>&1 || echo "warn: kaitu up failed"
sleep 4

$MH -d "$D" -f "$D/config.yaml" &
MP=$!

ok=0
for i in $(seq 1 20); do
  ifconfig 2>/dev/null | grep -q "inet 198.18.0.1" && { ok=1; break; }
  kill -0 $MP 2>/dev/null || break
  sleep 1
done
if [ "$ok" != "1" ]; then
  echo "TUN not established"; rollback; wait $MP 2>/dev/null; exit 1
fi
echo "TUN ok: 198.18.0.1"

apply_dns || echo "warning: DNS not ready, the watchdog keeps retrying"

# Watchdog: functional criterion + at most one link rebuild per 5 minutes, so a bad
# state does not turn into a reboot loop of network drops
(
  last_relink=$(date +%s)
  direct_fail=0
  while kill -0 $MP 2>/dev/null; do
    sleep 60
    rotate_log
    # Tunnel coverage. mihomo splits the default into 0.0.0.0/1 + 128.0.0.0/1. Anything that
    # removes one half — notably Kaitu switching tun->proxy while mihomo runs, whose teardown
    # takes the identical routes with it — sends that half of the IPv4 space out the physical
    # NIC: DNS answers come back as real IPs and traffic goes direct.
    # Test the routing decision, not the table: macOS prints the lower half as a ladder
    # (1, 2/7, 4/6, 8/5, 16/4, 32/3, 64/2) and never as the literal "0.0.0.0/1".
    if ! coverage_ok; then
      now=$(date +%s)
      last_route=$(cat "$D/.last-route-fix" 2>/dev/null || echo 0)
      if [ $((now - last_route)) -gt 300 ]; then
        echo "$now" > "$D/.last-route-fix"
        echo "$(date '+%F %T') watchdog: tunnel coverage incomplete, restarting mihomo"
        for ip in 1.1.1.1 8.8.8.8 200.0.0.1; do
          echo "    $ip -> $(route get "$ip" 2>/dev/null | awk '/interface:/{print $2}')"
        done
        kill $MP 2>/dev/null
        exit 0
      fi
      echo "$(date '+%F %T') watchdog: coverage incomplete but a restart was already tried within 5 min"
    fi
    # DIRECT egress health. A stale interface binding (USB NIC re-enumerated, Wi-Fi toggled off)
    # makes every DIRECT dial fail with ENETUNREACH while the proxied path stays healthy: domestic
    # sites go dark and everything else looks fine. Two consecutive failures plus a working proxy
    # path means restart, not a network outage.
    if curl -s -o /dev/null -m 5 http://223.5.5.5/ 2>/dev/null; then
      direct_fail=0
    else
      direct_fail=$((direct_fail+1))
      if [ "$direct_fail" -ge 2 ] && curl -s -o /dev/null -m 6 https://www.gstatic.com/generate_204 2>/dev/null; then
        now=$(date +%s)
        last_fix=$(cat "$D/.last-direct-fix" 2>/dev/null || echo 0)
        if [ $((now - last_fix)) -gt 900 ]; then
          echo "$now" > "$D/.last-direct-fix"
          echo "$(date '+%F %T') watchdog: DIRECT dead while proxy works, restarting mihomo (stale interface binding)"
          kill $MP 2>/dev/null
          exit 0
        fi
        echo "$(date '+%F %T') watchdog: DIRECT dead but a restart was already tried within 15 min"
      fi
    fi
    # A newly joined network service (fresh Wi-Fi / adapter) comes up IPv6 Automatic and
    # would silently reopen the v6 bypass
    if ifconfig 2>/dev/null | grep "inet6" | grep -qv "fe80\|::1\|fdfe\|fd7a"; then
      echo "$(date '+%F %T') watchdog: global IPv6 seen, disabling again"
      disable_v6
    fi
    dns_works && continue
    echo "$(date '+%F %T') watchdog: DNS drifted"
    write_prefs; flush_dns
    dns_works && { echo "    fixed (prefs+flush)"; continue; }
    now=$(date +%s)
    if [ $((now - last_relink)) -gt 300 ]; then
      relink_link; last_relink=$(date +%s)
      apply_dns >/dev/null 2>&1
      echo "    after rebuild: $(dns_works && echo ok || echo STILL_BAD)"
    else
      echo "    skipping rebuild (already tried within 5 min)"
    fi
  done
) &

echo "self-test https://1.1.1.1 -> $(curl -s -m 10 -o /dev/null -w '%{http_code}' https://1.1.1.1)"
echo "B mode ready (mihomo pid=$MP)"
wait $MP
