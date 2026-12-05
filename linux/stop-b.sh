#!/bin/bash
# Roll back to A mode (plain Kaitu): restore DNS/IPv6, stop the daemon, previous proxy back.
# Linux/systemd edition. Usage: sudo bash stop-b.sh

H=/home/fisherpeter
D=$H/.config/mihomo-tun
K=/usr/local/bin/k2
MH=$H/.local/bin/mihomo

echo "1) Restoring IPv6 and flushing DNS"
sysctl -q -w net.ipv6.conf.all.disable_ipv6=0 >/dev/null 2>&1
sysctl -q -w net.ipv6.conf.default.disable_ipv6=0 >/dev/null 2>&1
resolvectl flush-caches 2>/dev/null
echo "   ipv6 automatic / caches flushed"

echo "2) Stopping mihomo-b.service"
systemctl stop mihomo-b.service 2>/dev/null && echo "   stopped" || echo "   was not running"
systemctl disable mihomo-b.service 2>/dev/null
pkill -f "$MH" 2>/dev/null && echo "   mihomo stopped"

echo "3) Restoring the pre-B proxy"
if [ -r "$D/rollback.sh" ]; then
  # shellcheck source=/dev/null
  . "$D/rollback.sh"
  restore_previous_proxy
else
  echo "   rollback.sh missing next to config.yaml - start your previous client manually"
fi
echo "Done. Verify the egress with: curl -s https://ipinfo.io/ip"
