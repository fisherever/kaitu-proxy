#!/bin/bash
# Roll back to A mode (plain Kaitu): restore DHCP DNS + IPv6, Kaitu back to TUN, unload the daemon
# Usage: sudo ./stop-b.sh
#
# Per-device: substitute __HOME__ (see README) and change the bootout label.
H=__HOME__
D=$H/.config/mihomo-tun
K=/Applications/Kaitu.app/Contents/MacOS/k2
MH=$H/.local/bin/mihomo

echo "1) Restoring DHCP DNS and IPv6 Automatic"
for svc in $(networksetup -listallnetworkservices | tail -n +2); do
  case "$svc" in \**) continue ;; esac
  networksetup -setdnsservers "$svc" Empty >/dev/null 2>&1
  networksetup -setv6automatic "$svc" >/dev/null 2>&1
  echo "   $svc -> DNS Empty / IPv6 Automatic"
done
dscacheutil -flushcache

echo "2) Unloading root daemon local.mihomo.k2b"
launchctl bootout system/local.mihomo.k2b 2>/dev/null && echo "   unloaded" || echo "   was not loaded"
rm -f /Library/LaunchDaemons/local.mihomo.k2b.plist
pkill -f "$MH" 2>/dev/null && echo "   mihomo stopped"

echo "3) Restoring the pre-B proxy (see PREVIOUS_PROXY below)"
# Before B mode, the machine was running *something*: Kaitu's own TUN, or a Clash-family client,
# or nothing at all. Rolling back to the wrong one leaves the machine either offline or with two
# clients fighting over the same ports. Set PREVIOUS_PROXY to one of:
#   kaitu   - bring Kaitu back up in TUN mode (the default; reads the URL from kaitu-proxy.yaml)
#   none    - leave the tunnel down; direct traffic only
#   clash   - start a Clash-family GUI again (set CLASH_APP to its .app path)
PREVIOUS_PROXY=${PREVIOUS_PROXY:-kaitu}
CLASH_APP=${CLASH_APP:-/Applications/Clash Verge.app}

if [ "$PREVIOUS_PROXY" = "kaitu" ]; then
  URL=$(sed -n 's/^server: "\(.*\)"$/\1/p' "$D/kaitu-proxy.yaml" | head -1)
  if [ -n "$URL" ]; then
    $K up "$URL" >/dev/null 2>&1
    $K status 2>/dev/null | /usr/bin/python3 -c 'import sys,json;d=json.load(sys.stdin);print("   state:",d.get("state"),"| mode:",d.get("config",{}).get("mode"))'
  else
    echo "   no server URL in kaitu-proxy.yaml - start Kaitu from the App"
  fi
elif [ "$PREVIOUS_PROXY" = "clash" ]; then
  [ -d "$CLASH_APP" ] && { open -a "$CLASH_APP" && echo "   started $CLASH_APP"; } \
                      || echo "   $CLASH_APP not found - start it yourself"
elif [ "$PREVIOUS_PROXY" = "none" ]; then
  echo "   left down on purpose (PREVIOUS_PROXY=none)"
else
  echo "   unknown PREVIOUS_PROXY='$PREVIOUS_PROXY' - nothing started"
fi
echo "Done. Verify the egress with: curl -s https://ipinfo.io/ip"
