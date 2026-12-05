#!/bin/bash
# Shared rollback target for both the emergency path (start-b.sh) and the graceful one
# (stop-b.sh). Sourced, not executed. Linux/omarchy edition.
#
# PREVIOUS_PROXY on omarchy: kaitu
#   Kaitu's own TUN mode is a network shape this machine CAN run (it is the shipped default),
#   and unlike Clash Verge it can be restored non-interactively from root (no GUI needed).
#   Clash Verge on Linux cannot be reliably relaunched from root: the GUI needs the user
#   session, the system service alone does not restore the TUN. So `clash` here only
#   restarts the service and prints manual instructions; prefer kaitu or none.
#
#   kaitu  - bring Kaitu back up in TUN mode, reading the URL from kaitu-proxy.yaml (default)
#   clash  - restart clash-verge-service + print manual steps
#   none   - leave the tunnel down; direct traffic only
#
# Callers must have D (config dir), K (Kaitu CLI) and MH (mihomo binary) set.

PREVIOUS_PROXY=${PREVIOUS_PROXY:-kaitu}

restore_previous_proxy() {
  case "$PREVIOUS_PROXY" in
    kaitu)
      local url
      url=$(sed -n 's/^server: "\(.*\)"$/\1/p' "$D/kaitu-proxy.yaml" 2>/dev/null | head -1)
      if [ -n "$url" ]; then
        "$K" up "$url" >/dev/null 2>&1 && echo "   Kaitu back up in TUN mode" \
          || echo "   k2 up failed - open http://127.0.0.1:1777 and connect manually"
      else
        echo "   no server URL in kaitu-proxy.yaml - connect from http://127.0.0.1:1777"
      fi
      ;;
    clash)
      # Best effort only: the service alone does not bring back the GUI-managed TUN.
      systemctl restart clash-verge-service.service 2>/dev/null \
        && echo "   clash-verge-service restarted" \
        || echo "   could not restart clash-verge-service"
      echo "   MANUAL STEP: log into the desktop, start Clash Verge, re-enable TUN mode"
      sleep 2
      pkill -f "mihomo -d $D" 2>/dev/null
      ;;
    none)
      echo "   left down on purpose (PREVIOUS_PROXY=none)"
      ;;
    *)
      echo "   unknown PREVIOUS_PROXY='$PREVIOUS_PROXY' - nothing started"
      ;;
  esac
}
