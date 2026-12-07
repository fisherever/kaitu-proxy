#!/bin/bash
# B-architecture launcher (root, Linux/systemd) — Kaitu (SOCKS5 1080) → mihomo (TUN + rules + fake-ip DNS)
# Adapted from templates/start-b.sh (macOS) for omarchy (Arch Linux, systemd-resolved).
#
# DNS strategy on Linux: mihomo's TUN hijacks ALL plaintext DNS (dns-hijack any:53) and answers
# with fake-ip, so systemd-resolved does not need to be pointed at 198.18.0.2 at all — any
# upstream it uses gets intercepted inside the tunnel. What we must do instead:
#   1) verify REAL resolution returns a fake-ip (198.18.x) — functional criterion, same as macOS
#   2) flush resolved caches after cutover so no pre-tunnel answer survives
#   3) if resolution is broken, rebuild the default-route link (the same trick as macOS)
#   4) watchdog re-checks every 60s
#
# IPv6: disabled system-wide via sysctl (all + default), re-checked by the watchdog.
#
# Runs as a systemd Type=simple unit (mihomo-b.service); the watchdog loop is a child of this
# script and dies with it (control-group kill).

H=/home/fisherpeter
D=$H/.config/mihomo-tun
K=/usr/local/bin/k2
MH=$H/.local/bin/mihomo

[ -r "$D/rollback.sh" ] || echo "warning: $D/rollback.sh missing; rollback will not restore the previous proxy"

# Truncate (": >"), never rename — after a rename the process keeps writing to the old inode
# and rotation achieves nothing. "exec >>" is O_APPEND, so a truncate resumes at offset 0.
LOGMAX=$((20*1024*1024))
rotate_log() {
  [ -f "$D/boot.log" ] || return 0
  [ "$(stat -c %s "$D/boot.log")" -gt "$LOGMAX" ] || return 0
  tail -c 5242880 "$D/boot.log" > "$D/boot.log.1" 2>/dev/null
  : > "$D/boot.log"
}
rotate_log

exec >> "$D/boot.log" 2>&1
echo "=== $(date '+%F %T') start-b linux v1 ==="

# Functional criterion: real resolution must return a fake-ip (198.18.x).
# getent goes through NSS/systemd-resolved exactly like applications do.
dns_works() {
  local ip
  ip=$(getent ahostsv4 www.google.com 2>/dev/null | awk 'NR==1 {print $1}')
  case "$ip" in 198.18.*) return 0 ;; *) echo "    bad resolution: www.google.com -> ${ip:-none}"; return 1 ;; esac
}

flush_dns() {
  resolvectl flush-caches 2>/dev/null
  sleep 1
}

# IPv6 must be off: mihomo runs ipv6:false and its TUN has no v6 address, so v6 traffic
# never enters mihomo at all — it leaves with the host's real IPv6 address.
# tailscale0 keeps its ULA (fd7a:) — that is inside the tailnet, not an internet path.
disable_v6() {
  sysctl -q -w net.ipv6.conf.all.disable_ipv6=1 >/dev/null 2>&1
  sysctl -q -w net.ipv6.conf.default.disable_ipv6=1 >/dev/null 2>&1
  echo "  ipv6 disabled (all+default)"
}

restore_v6() {
  sysctl -q -w net.ipv6.conf.all.disable_ipv6=0 >/dev/null 2>&1
  sysctl -q -w net.ipv6.conf.default.disable_ipv6=0 >/dev/null 2>&1
}

# Linux DNS needs no per-link writes (the hijack catches everything); the "repair" is
# cache flush +, if needed, a link rebuild to shake loose whatever resolved pinned.
apply_dns() {
  local i
  for i in 1 2 3; do
    flush_dns
    dns_works && { echo "  DNS ok (round $i)"; return 0; }
    sleep 2
    if [ "$i" = "2" ]; then relink_link; fi
  done
  dns_works && { echo "  DNS ok (after link rebuild)"; return 0; }
  echo "  DNS still broken"
  return 1
}

restore_dns() {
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

# Link rebuild, medium-agnostic: find the interface carrying the default route and bounce it.
# Never touch an interface that is not carrying the default route.
tun_iface() {
  ip -4 -o addr show 2>/dev/null | awk '/198\.18\.0\.1\//{print $2; exit}'
}

coverage_ok() {
  local t ip i
  t=$(tun_iface)
  [ -n "$t" ] || return 1
  for ip in 1.1.1.1 8.8.8.8 200.0.0.1; do
    i=$(ip route get "$ip" 2>/dev/null | awk '{for(k=1;k<=NF;k++) if($k=="dev"){print $(k+1); exit}}')
    [ "$i" = "$t" ] || return 1
  done
  return 0
}

default_nic() {
  ip -o -4 route show default 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="dev"){print $(i+1); exit}}'
}

relink_link() {
  local nic; nic=$(default_nic)
  if [ -z "$nic" ]; then echo "    no default-route interface found, skipping rebuild"; return 1; fi
  echo "    rebuilding link ($nic down/up)"
  ip link set "$nic" down 2>/dev/null
  sleep 3
  ip link set "$nic" up 2>/dev/null
  local i
  for i in $(seq 1 12); do
    sleep 5
    ip -o -4 addr show "$nic" 2>/dev/null | grep -q "inet " && break
  done
  echo "    link back: $(ip -o -4 addr show "$nic" 2>/dev/null | awk '/inet /{print $4; exit}')"
  sleep 2
}

pkill -f "$MH" 2>/dev/null && sleep 2

$K up "$D/kaitu-proxy.yaml" >/dev/null 2>&1 || echo "warn: kaitu up failed"
sleep 4

"$MH" -d "$D" -f "$D/config.yaml" &
MP=$!

ok=0
for i in $(seq 1 20); do
  ip -o -4 addr show 2>/dev/null | grep -q "inet 198.18.0.1" && { ok=1; break; }
  kill -0 $MP 2>/dev/null || break
  sleep 1
done
if [ "$ok" != "1" ]; then
  echo "TUN not established"; rollback; wait $MP 2>/dev/null; exit 1
fi
echo "TUN ok: 198.18.0.1"

disable_v6
apply_dns || echo "warning: DNS not ready, the watchdog keeps retrying"

# Watchdog: functional criterion + at most one link rebuild per 5 minutes, so a bad
# state does not turn into a reboot loop of network drops
(
  last_relink=$(date +%s)
  direct_fail=0
  while kill -0 $MP 2>/dev/null; do
    sleep 60
    rotate_log
    # Tunnel coverage. Judge by routing decision (ip route get) across both IPv4 halves.
    if ! coverage_ok; then
      now=$(date +%s)
      last_route=$(cat "$D/.last-route-fix" 2>/dev/null || echo 0)
      if [ $((now - last_route)) -gt 300 ]; then
        echo "$now" > "$D/.last-route-fix"
        echo "$(date '+%F %T') watchdog: tunnel coverage incomplete, restarting mihomo"
        for ip in 1.1.1.1 8.8.8.8 200.0.0.1; do
          echo "    $ip -> $(ip route get "$ip" 2>/dev/null | awk '{for(k=1;k<=NF;k++) if($k=="dev"){print $(k+1); exit}}')"
        done
        kill $MP 2>/dev/null
        exit 0
      fi
      echo "$(date '+%F %T') watchdog: coverage incomplete but a restart was already tried within 5 min"
    fi
    # DIRECT egress health. A stale interface binding makes every DIRECT dial fail with
    # ENETUNREACH while the proxied path stays healthy: domestic sites go dark and everything
    # else looks fine. Two consecutive failures plus a working proxy path means restart.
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
    # A newly joined interface comes up with IPv6 enabled and would silently reopen the v6 bypass
    if sysctl -n net.ipv6.conf.all.disable_ipv6 2>/dev/null | grep -q '^0'; then
      echo "$(date '+%F %T') watchdog: IPv6 re-enabled, disabling again"
      disable_v6
    fi
    dns_works && continue
    echo "$(date '+%F %T') watchdog: DNS drifted"
    flush_dns
    dns_works && { echo "    fixed (flush)"; continue; }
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
