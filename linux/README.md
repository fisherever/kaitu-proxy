# Linux port (systemd) — deployed and verified on Arch Linux (omarchy)

Everything here is the Linux counterpart of the macOS `templates/` flow. Tested end-to-end
2026-12-05 on Arch Linux with mihomo v1.19.30 and Kaitu k2 0.5.0 (d0d88cf6), same k2 build
as the macOS reference machine. Acceptance: 28/28 PASS.

| File | Purpose |
|---|---|
| `install-linux.sh` | one-shot self-checking root installer: preflight, stop Clash Verge (GUI + service + orphaned core), convert Kaitu to proxy mode, install units, poll TUN, auto-rollback on failure |
| `start-b.sh` | root launcher: start mihomo, DNS repair (resolved flush + link rebuild), disable IPv6 via sysctl, log rotation, watchdog — the `networksetup`-free version |
| `stop-b.sh` | graceful rollback: restore IPv6, stop the service, restore the previous proxy |
| `rollback.sh` | shared rollback target (`PREVIOUS_PROXY` = kaitu / clash / none). Default is `kaitu`, because Clash Verge cannot be relaunched non-interactively from root on Linux (its GUI owns the core), while Kaitu TUN can |
| `kaitu-proxy-keep.sh` + `.service` + `.timer` | every 120 s, keep Kaitu in proxy mode (systemd timer instead of a LaunchAgent) |
| `mihomo-b.service` | root systemd unit running `start-b.sh`, `Restart=always` |
| `k2b-node` | `status` / `sync` CLI, Linux paths (`/usr/local/bin/k2`, sudo-aware). `list` is a stub — Linux has no WebKit cache |
| `acceptance-check.sh` | Linux edition of `scripts/acceptance-check.sh`: `ip` instead of `ifconfig`, raw-python DNS hijack probe (no `dig`/`nslookup` dependency), `getent` resolution checks, plus a `lan173/us-wifi untouched` group specific to the omarchy gateway machine — drop that group on other hosts |

## Differences from macOS that matter

- **DNS needs no resolver reconfiguration at all.** mihomo's `dns-hijack: any:53` intercepts
  plaintext DNS inside the TUN regardless of which upstream systemd-resolved uses, so there is
  no `networksetup -setdnsservers` equivalent to write. The repair ladder is: flush caches ->
  functional check (getent must return a fake-ip) -> bounce the default-route link.
- **`PROCESS-NAME,k2,DIRECT` is mandatory in config.yaml** (already added to the example).
  Without it k2's own dial to its node is captured by mihomo's TUN and routed back into k2's
  own SOCKS5 — a loop. Node switching through the UI then always fails. This rule is
  cross-platform; macOS needs it too.
- **`k2 status` is Go json.Marshal output**: `&` in the k2v5 URL is escaped as `\u0026`.
  Unescape before reusing the URL or every parameter after the first is corrupt and `k2 up`
  fails with a misleading pin-mismatch error. Applies on macOS too wherever the status output
  is parsed with sed/grep instead of a real JSON parser.
- **The Linux web UI shows city names** (Los Angeles-01), not the `US xxxx` numeric ids the
  macOS UI shows. Node selection "by number" is impossible on Linux — identify nodes by IP.
  Hand-composing a URL for a node whose pin/ech you have is valid (pins are per-node and
  long-lived), and is the practical way to switch when the UI cannot connect because mihomo
  owns the routes.
- IPv6: `sysctl net.ipv6.conf.all.disable_ipv6=1` (+ `default`), re-checked by the watchdog.
- `stat -c %s` instead of `stat -f %z`; `ip` instead of `ifconfig`; `resolvectl flush-caches`
  instead of `dscacheutil`/`mDNSResponder`.

## Install

```bash
# user-level prep (as the login user)
mkdir -p ~/.config/mihomo-tun
cp config.yaml.example ~/.config/mihomo-tun/config.yaml   # then replace the secret placeholder
cp -R ruleset GeoSite.dat ~/.config/mihomo-tun/
mihomo -t -d ~/.config/mihomo-tun -f ~/.config/mihomo-tun/config.yaml   # must pass

# connect a node in http://127.0.0.1:1777 first, then:
sudo bash linux/install-linux.sh
bash linux/acceptance-check.sh --country US
```

Rollback: `sudo bash ~/.config/mihomo-tun/stop-b.sh`.
