#!/bin/bash
# Shared rollback target for both the emergency path (start-b.sh) and the graceful one
# (stop-b.sh). Sourced, not executed.
#
# B mode replaces whatever proxy the machine was already running, and that is not always
# Kaitu's own TUN. On a machine that ran a Clash-family client, "rolling back" to Kaitu TUN
# puts the operator on a network shape the machine has never run — and it looks like a
# successful rescue, which is worse than an obvious failure.
#
# Set PREVIOUS_PROXY per device:
#   kaitu  - bring Kaitu back up in TUN mode, reading the URL from kaitu-proxy.yaml (default)
#   clash  - relaunch the Clash-family GUI at $CLASH_APP
#   none   - leave the tunnel down; direct traffic only
#
# Callers must have D (config dir), K (Kaitu CLI) and MH (mihomo binary) set.

PREVIOUS_PROXY=${PREVIOUS_PROXY:-kaitu}
CLASH_APP=${CLASH_APP:-/Applications/Clash Verge.app}

restore_previous_proxy() {
  case "$PREVIOUS_PROXY" in
    kaitu)
      local url
      url=$(sed -n 's/^server: "\(.*\)"$/\1/p' "$D/kaitu-proxy.yaml" 2>/dev/null | head -1)
      if [ -n "$url" ]; then
        "$K" up "$url" >/dev/null 2>&1 && echo "   Kaitu back up in TUN mode"
      else
        echo "   no server URL in kaitu-proxy.yaml - start Kaitu from the App"
      fi
      ;;
    clash)
      if [ -d "$CLASH_APP" ]; then
        # Must run as the console user: launching a GUI app as root silently does nothing.
        local u="${SUDO_USER:-$(stat -f %Su /dev/console)}"
        sudo -u "$u" open -a "$CLASH_APP" >/dev/null 2>&1 \
          && echo "   relaunched $CLASH_APP as $u" \
          || echo "   could not relaunch $CLASH_APP - start it yourself"
        # Some Clash Verge builds leave the core alive after the GUI quits; it would keep
        # holding the ports and the old TUN.
        sleep 3
        pkill -f "clash-verge-service|verge-mihomo|clash-meta" 2>/dev/null
      else
        echo "   $CLASH_APP not found - start your previous client yourself"
      fi
      ;;
    none)
      echo "   left down on purpose (PREVIOUS_PROXY=none)"
      ;;
    *)
      echo "   unknown PREVIOUS_PROXY='$PREVIOUS_PROXY' - nothing started"
      ;;
  esac
}
