---
name: kaitu-mihomo-proxy
description: Deploy mihomo+Kaitu egress; audit leaks and slow pages.
version: 1.1.0
author: fisher, Hermes Agent
license: MIT
platforms: [macos]
metadata:
  hermes:
    tags: [proxy, mihomo, kaitu, tun, dns-leak]
    related_skills: [home-lab-network]
---

# mihomo + Kaitu two-layer proxy (B architecture)

Kaitu is demoted to a plain SOCKS5 egress; the mihomo kernel owns TUN, DNS and split routing. The goal is to get mihomo's rule engine (process-level matching, geosite rule-sets, fake-ip) while keeping Kaitu's nodes and censorship-resistant transport.

In short: **mihomo kernel + Kaitu**.

## When to Use

- Standing up the mihomo kernel + Kaitu egress on a new device
- Debugging "the proxy is up but some sites are slow or assets never load"
- Auditing egress geography and DNS leaks
- Don't use for: plain Clash/Verge subscription setups, or problems inside Kaitu's own TUN mode

## Architecture

```
app traffic
   ↓
mihomo (root daemon) — TUN utun5 = 198.18.0.1/30, fake-ip DNS 198.18.0.2, mixed-port 7897
   ↓ rules: domestic DIRECT / everything else → PROXY group → KAITU
Kaitu (root daemon) — SOCKS5 egress only on 127.0.0.1:1080, mode: proxy (builds no TUN)
   ↓
k2v5 node → real egress IP
```

Critical: Kaitu must stay in `mode: proxy`. The moment it builds its own TUN it competes with mihomo for routes.

## Reference values (replace per device)

| Item | Value on the reference machine |
|---|---|
| Config dir | `~/.config/mihomo-tun` |
| mihomo binary | `~/.local/bin/mihomo` |
| Kaitu CLI | `/Applications/Kaitu.app/Contents/MacOS/k2` |
| Active NIC | `en5` (wired); Wi-Fi is `en0` |
| TUN device | `utun5` |
| Ports | 1080 SOCKS5 / 7897 mixed / 9099 controller / 1777 Kaitu API |
| Proxy group | `PROXY` |

## Deployment

1. **Install Kaitu and connect a node.** Pick a node in the App, click Connect. `k2 status` must report `state: connected`.
   Done when: `k2 status | grep connected` returns a line.

2. **Install the mihomo kernel** at `~/.local/bin/mihomo`; `mihomo -v` prints a version.

3. **Create the config dir and copy the routing assets** — `cp -R ruleset GeoSite.dat ~/.config/mihomo-tun/`. The rule providers are referenced as `./ruleset/*.mrs` relative to the `-d` directory, and both `GEOSITE,google` and `nameserver-policy geosite:cn` read `GeoSite.dat` from that same directory; the kernel refuses to start without it.

4. **Write `config.yaml`**: copy `config.yaml.example` (full 71-rule set) and replace the `secret` placeholder, then read `references/mihomo-config.md` for why each section is the way it is. Four non-negotiables:
   socks5 upstream `127.0.0.1:1080` with `udp: true`; `tun.enable` plus `dns-hijack: ["any:53"]`; `nameserver` entries carrying the `#KAITU` suffix so DoH leaves through the proxy; `GEOSITE,google` above every `RULE-SET` line.

5. **Convert Kaitu to proxy mode**: `k2b-node sync` (reads the live `k2v5://` URL out of `k2 status`, rewrites `kaitu-proxy.yaml`, calls `k2 up`).
   Done when: `k2 status` reports `mode: proxy` and `nc -z 127.0.0.1 1080` succeeds.

6. **Validate the config**: `mihomo -t -d <dir> -f <dir>/config.yaml` must print `test is successful`.

7. **Install the root daemon** `local.mihomo.k2b` running `start-b.sh` (`templates/start-b.sh`), `KeepAlive: true`. Do not do this by hand — `templates/install-macos.sh` performs the whole root flow (preflight, cutover, TUN poll, keepalive, evidence, automatic rollback on failure) and is re-runnable.
   The templates carry a `__HOME__` placeholder — launchd runs the launcher in the root domain, where `$HOME` is `/var/root`, so expand it before installing:
   `for f in templates/*; do sed "s|__HOME__|$HOME|g" "$f" > "/tmp/$(basename "$f")"; done`
   Done when: `ifconfig | grep 'inet 198.18.0.1'` returns a line.

8. **Install the user-level keepalive** `local.mihomo.kaitu-proxy-keep` (`templates/kaitu-proxy-keep.sh`, `StartInterval 120`).

8b. **Run the acceptance check before calling it done**: `./scripts/acceptance-check.sh`. It prints PASS/FAIL per check and exits with the failure count; a non-zero exit means the device is not ready. The one manual item is the browser h2 check.

9. **Hot-reload rule changes instead of restarting**:
   ```bash
   curl -X PUT -H "Authorization: Bearer <secret>" \
     -d '{"path":"<dir>/config.yaml"}' \
     'http://127.0.0.1:9099/configs?force=true'
   ```
   `204` means applied, with live connections untouched.

## Verification (run after every change)

Full commands live in `references/leak-verification.md`. All seven must hold:

1. **Egress geography**: `curl -s https://ipinfo.io/$(curl -s https://api.ipify.org)/json` matches the expected city/country.
2. **What Google sees**: `curl -s 'https://dns.google/resolve?name=o-o.myaddr.l.google.com&type=TXT'` must return `edns0-client-subnet <your egress>/24`. This is the far end reporting, not an inference.
3. **Rule hits**: `GET /rules` shows `GeoSite google` `hitCount` climbing, and `China-Site` not climbing for Google hosts.
4. **Physical-NIC capture**: `sudo tcpdump -i <active-nic> -n 'port 53 or port 853'` during cold lookups must show domestic DNS only, never plaintext queries for the target hosts.
5. **IPv6 closed**: no global v6 address, no v6 default route, v6 connects fail.
6. **No collateral damage**: domestic sites and the LAN still work.
7. **Browser protocol sanity**: a cold page load in a real browser reports `h2` only. Any `h3` present means the UDP/443 reject rule is missing or not first — see pitfall 12 and `references/page-load-diagnosis.md`.

## Pitfalls

**1. The China-Site rule-set claims Google static assets.**
`China-Site.mrs` (~136k entries) contains `gstatic.com`, `googleapis.com` and friends. A match sends them DIRECT, then each request burns a 5 s timeout. A single Gmail page pulls a dozen of them — that, not the node, is why "the proxy works but Gmail is slow". Fix: put `GEOSITE,google` plus explicit `DOMAIN-SUFFIX` lines above every `RULE-SET`. Pre-check with `grep -c 'dial DIRECT (match RuleSet/China-Site)' boot.log`.

**2. `strings` cannot find domains inside a rule-set.**
`.mrs` is a compressed trie; `zstdcat | strings` yields no plaintext either. Determine which set owns a host from runtime logs or `/rules` hit counts. Don't waste time decoding.

**3. IPv6 bypasses the TUN entirely (the most hidden leak).**
mihomo runs `ipv6: false` and its TUN carries only an IPv4 address, so v6 traffic never enters the kernel: it leaves with the host's real IPv6 address. That address is exposed to the far end, and an app with its own DoH can fetch AAAA and connect directly. **Disable IPv6 on every network service** (`-setv6off`) and have the watchdog re-check every 60 s, because a newly joined network comes up `Automatic`.
Check: `ifconfig | grep inet6 | grep -v 'fe80\|::1\|fdfe\|fd7a'` must be empty.

**4. System DNS regresses whenever the link is rebuilt.**
`networksetup -setdnsservers` writes service config, but macOS sometimes keeps using the DHCP resolver. Verify functionally — ask whether real resolution returns fake-ip (`198.18.x`), not what the config says. Repair in four escalating steps: write prefs → HUP configd and flush caches → bounce the NIC to rebuild the link → background watchdog re-checks.

**5. Rotate logs by truncation, never by rename.**
mihomo inherits the `exec >>` fd; after a rename it keeps appending to the old inode and rotation does nothing. `exec >>` is `O_APPEND`, so `: > boot.log` resets the offset to zero with no sparse hole. `tail -c 5M` first to keep the tail.

**6. `log-level: info` writes hundreds of MB.**
A few lines per connection reaches 150 MB in three days. At `warning` the same traffic grows zero. Turn it back down after debugging.

**7. Node switches go through the App, then `k2b-node sync` — but pins are per-node and long-lived.**
Measured 2026-12: the pin embedded in a live `kaitu-proxy.yaml` is byte-identical to the cached inventory's pin for the same node, and pins are per-node (45 nodes, 45 distinct pin sets), not per-account. Hand-composing a URL from the cached serverUrl plus the account userinfo is a valid recovery path, and on Linux it is the practical way to switch nodes when the UI cannot connect (see pitfall 17). What actually fails is a *dead or rotated node*: US 1741 returned pin mismatch on every mode and path while US 0343 connected in seconds from the same machine at the same minute. Do not conclude "pins expire" from a pin mismatch — first test a second known-good node's URL.

**8. `dns resolve failed` is not automatically a config bug.**
Check whether the name is CNAME-only with no A record (`hif-dliq.deepseek.com` → `huaweicloudwaf.com` is the canonical example). Query `GET /dns/query?name=X&type=A` and read Status/Answer before touching `nameserver-policy`.

**9. HK nodes break OpenAI and Anthropic.**
Neither vendor serves Hong Kong. Japan works for both. This architecture has a single upstream, so switching nodes is global: the AI hosts move with Gmail.

**10. On this Mac `sudo` is interactive (Touch ID / password).**
A tool session cannot complete a root step on its own — don't wait for a prompt, and don't split the work across several `sudo` calls. Package the whole root flow (backup → action → `kickstart` → poll for `inet 198.18.0.1` → self-test egress and key domains) into **one** self-checking script and hand the user a single `sudo bash <path>` line. The script must print before/after evidence.

**11. Editing a script is not applying it.**
The daemon runs the copy it read at launch. Either `kickstart -k`, or state plainly that the change lands on the next restart. When the edit is a safety net (e.g. re-arming v6 off) and the live system is already safe from a manual one-off, deferring the restart instead of forcing downtime is the right call.

**12. QUIC over the SOCKS5 UDP path stalls pages for 20 s+. This is the "the proxy is slow" bug.**
Browsers open HTTP/3 (QUIC, UDP/443) by default. Here that traffic goes `mihomo -> SOCKS5 UDP ASSOCIATE -> Kaitu` and crawls: a cold `github.com` load ran 52 h3 resources with the slowest at **25 s**, while the one h2 resource took **269 ms**. Because small requests (HTML, API) are fine, curl testing hides it completely — only a real browser shows it.
Diagnose by loading a page and reading `nextHopProtocol` per resource — full recipe with the exact browser calls in `references/page-load-diagnosis.md`. Fix with a first-position rule:
`- AND,((NETWORK,udp),(DST-PORT,443)),REJECT`
After it: p90 2937 ms -> 945 ms, slowest 18.9 s -> 0.96 s, full load 1.7 s. Cost: video and other QUIC consumers fall back to TCP.

**13. Config reloads invalidate fake-ip mappings and stall the first page load.**
`PUT /configs` (and a daemon restart) drops the fake-ip records the OS still has cached, so in-flight and immediately following connections fail or retry. Observed as a uniform ~10 s on *every* resource of the first load after a reload, clearing on the next load. Do not misread it as a regression, and warn the user that the minute after a reload is not a fair test.

**14. Do not trust a single latency or throughput sample on this kind of link.**
The same path measured 0.61x to 2.03x throughput within minutes, and cold page loads swung 1.1 s to 2.9 s. Interleave A/B measurements (alternate configurations round by round, compare medians) or conclusions will follow noise. Two of my own hypotheses (process-lookup cost, TUN stack choice) died under proper interleaving despite looking convincing in one-shot samples.

**15. DIRECT egress can die while everything else looks healthy.** After the physical interface is re-enumerated (USB NIC replug, Wi-Fi off/on), mihomo keeps dialling DIRECT over the interface index it captured at launch. Every DIRECT connection then fails at the kernel with `connect: network is unreachable` — domestic sites return nothing, while proxied traffic (which dials `127.0.0.1:1080`, no binding) is completely unaffected. Diagnose by the asymmetry, not by the symptom: `/rules` still shows `match RuleSet/China-Site`, `tcpdump` on the NIC shows **zero SYN packets**, and `k2b-node status` reports `connected`. The fix is a daemon restart, which re-detects the interface. Do not "fix" the rule set — the routing decision was correct all along. The watchdog now probes DIRECT every 60 s and restarts mihomo when two consecutive probes fail while the proxy path still works, rate-limited to once per 15 min.

**16. A rollback target is a per-device fact, not a constant.** B mode replaces whatever proxy the machine was already running, and on a machine that ran a Clash-family client, "rolling back" to Kaitu's TUN puts the operator on a network shape the machine has never run — and it *looks* like a successful rescue, which is worse than an obvious failure. Keep one implementation (`templates/rollback.sh`, selected by `PREVIOUS_PROXY` = `kaitu` / `clash` / `none`) and have the emergency path, the graceful path and the installer all source it; three hand-maintained copies drift, and the copy that matters most (the emergency one, which fires when things are already broken) is the one nobody tests. Two traps inside it: quitting a GUI app as root silently does nothing, so the quit must run as the console user; and some Clash Verge builds leave the core alive after the GUI exits, still holding the ports and its own TUN.

**17. k2's own dial loops back into itself unless it is excluded from the tunnel.**
Without `PROCESS-NAME,k2,DIRECT` in the rules, k2's dial to its node is captured by mihomo's TUN and routed into k2's own SOCKS5 egress — a loop. Every UI node switch then fails with what looks like interference or pin errors. Discovered on Linux; the mechanism is cross-platform and the rule is in `config.yaml.example` for both.

**18. Never extract the node URL from `k2 status` with text tools — and rules hot-reload, only process-layer changes need a restart.**

*Text extraction fails two different ways, both silently:*
- `k2 status` is pretty-printed JSON and the `via` URL contains commas (the account JWT is base64), so `tr ',' '\n'` splits the URL mid-string and the following match returns **empty**. A keepalive written that way never rewrites tun→proxy at all, on any machine whose URL carries a comma — measured: 0 chars via the `tr`/`sed` pipeline versus 553 via a plain parse of the same output.
- Go's `json.Marshal` escapes `&` as the literal six characters `\u0026`. Text extraction keeps that verbatim, so the rewritten yaml merges `ech`/`pin`/`ip` into one broken parameter and `k2 up` fails with a misleading pin mismatch (CRYPTO_ERROR 0x12a). Unescaping afterwards (`${URL//\\u0026/&}`) fixes *this* symptom but not the comma split above, which is why both keepalives now parse the JSON instead (`python3 -c` reading `config.routes[].via`).

The failure is invisible either way: the script exits 0 having done nothing. `k2b-node` was always immune because it `json.loads`.

*Hot reload is enough for rules.* `PUT /configs?force=true` (204) applies a rule-list edit immediately with zero packet loss — measured live: the new rule took effect at its index, domestic and proxied probes stayed green, SOCKS5 egress unchanged. Restarting mihomo for a rule change is unnecessary and carries its own risk (pitfall 15). Restart only for process-layer changes: the binary, interface detection, or `start-b.sh` itself.

**19. Switching Kaitu between tun and proxy while mihomo runs silently halves the tunnel.** mihomo installs its default as a split: `0.0.0.0/1` and `128.0.0.0/1` both pointing at the TUN. Kaitu's TUN installs the *same two routes*, so when Kaitu tears down (tun→proxy, or an app upgrade that resets it to tun and back) it removes mihomo's copies along with its own. Whichever half disappears goes direct.

The signature is a false calm: proxied hosts keep working, `k2b-node status` says connected, and a probe to `223.5.5.5` passes — because `223.5.5.5` is in the surviving upper half. What leaks is the lower half, `0.0.0.0`–`127.255.255.255`, which includes `8.8.8.8`, `1.1.1.1` and much of Cloudflare. Ask `dig @8.8.8.8 www.google.com`: a real IP instead of `198.18.x` means the tunnel is open on that side.

Diagnose with the route table, not with connectivity:
```
netstat -rn -f inet | grep -E '^0\.0\.0\.0/1|^128\.0\.0\.0/1'
```
Both must be present and point at the TUN. The fix is a mihomo restart, which re-installs them. The watchdog now checks both halves every 60 s and restarts mihomo when one is missing (rate-limited to once per 5 min), and the acceptance check fails on it — the connectivity probes alone cannot see this.

**A Kaitu app upgrade resets it to tun mode.** Every upgrade drops the proxy-mode config, kills the 1080 listener, and brings up Kaitu's own TUN, so the machine is on a different network shape until the keepalive fires (up to `StartInterval`, 120 s by default). Expect one short outage after any Kaitu update and verify `mode: proxy` afterwards; do not mistake it for a broken deployment.

**20. A non-root `k2` only runs inside a logged-in GUI session — and a stuck `k2` must be SIGKILLed, not waited out.**

Two consequences of moving `k2` out of the root domain, both learned the hard way on the Air:

*Login dependency.* `local.mihomo.k2-user` lives in `~/Library/LaunchAgents`, so it starts at **login**, not at boot. With auto-login off, an unencrypted machine sits at the login window with mihomo's TUN up and no upstream (under FileVault, pre-boot unlock logs into the GUI session directly). If an unencrypted headless machine must proxy before login **without** giving `k2` root, move the plist to `/Library/LaunchDaemons/` and set `<key>UserName</key>` to the unprivileged user — boot-time startup plus non-root isolation. Otherwise keep `k2` root and rely on the #9 watchdog.

*Symlink, not copy (D9).* `~/.local/bin/k2` is symlinked to `/Applications/Kaitu.app/Contents/MacOS/k2` so app upgrades do not strand the LaunchAgent on an older build while `k2app` moves ahead. To prevent a dangling symlink from turning `KeepAlive` into a 3.8 MB/day log storm, `k2-user-launch.sh` falls back to the app path, sleeps 60 s in-process if neither binary exists, and logs `k2 version` on every start.

*`strict-route: true` boundary (D6).* Keep `strict-route: true` in `config.yaml` as mihomo's standard guard against local multi-NIC bypasses, not as protection against another root daemon rewriting routes (that is what non-root isolation solves).

*Shutdown does not end the process.* On SIGTERM the daemon logs `engine: stop` in ~1 ms and then keeps running for **11–35 s** draining the control connection that `k2app` holds to `:1777`. During that window the port is still bound, so a replacement daemon dies on `bind: address already in use` — and `lsof -sTCP:LISTEN` plus `pgrep` both report the old process as gone, which makes it look like a port problem rather than a shutdown problem. The daemon's own log is the only place this is visible: `~/Library/Logs/kaitu/k2.log` (user) or `/var/log/kaitu/k2.log` (root). It never writes to stdout, so an empty wrapper log proves nothing.

*The probe needs `SO_REUSEADDR`.* Once the socket finally closes, macOS holds `127.0.0.1:1777` in `TIME_WAIT` for 2×MSL (30 s, `net.inet.tcp.msl=15000`). A bare `socket.bind()` probe reports `EADDRINUSE` for that whole window even though Go's `net.Listen` — which sets `SO_REUSEADDR` — would bind instantly. Probing without it manufactures a 30 s false failure. With it, the probe still returns BUSY while a real listener exists, which is the property that matters.

Put together: call `k2 down`, `bootout`, wait ~5 s for a `SO_REUSEADDR` bind probe on `:1777` and `:1080`, then **SIGKILL** any surviving root `k2 run` and proceed. Waiting politely does not work.

## Other platforms

The shape is unchanged; only the plumbing differs.

| macOS | Linux |
|---|---|
| launchd `local.mihomo.k2b` | systemd unit with `Restart=always` |
| `networksetup -setdnsservers` / `-setv6off` | `resolvectl dns` / `sysctl net.ipv6.conf.all.disable_ipv6=1` |
| `dscacheutil` + `mDNSResponder` | `resolvectl flush-caches` |
| `ifconfig utun` | `ip addr show` |
| `stat -f %z` | `stat -c %s` |

On Linux the TUN also needs `tun.auto-redirect` or nftables tproxy rules before it captures traffic. Rule ordering, the `#KAITU` DoH suffix and closing IPv6 are identical.

Windows: mihomo with `tun.auto-route` + `strict-route`; Kaitu again in `mode: proxy` exposing only 1080; allow mihomo through the firewall.

## Files

`templates/` holds working artifacts — only three paths need changing:

| File | Purpose |
|---|---|
| `templates/start-b.sh` | root launcher: start mihomo, four-stage DNS repair, disable IPv6, log rotation, watchdog |
| `templates/stop-b.sh` | roll back to A mode: restore DNS/v6, unload the daemon, Kaitu back to TUN |
| `templates/kaitu-proxy-keep.sh` | every 120 s, keep Kaitu in proxy mode |
| `templates/k2b-node` | `status` / `sync` / `list` CLI |
| `templates/local.mihomo.k2b.plist` | root LaunchDaemon |
| `templates/local.mihomo.kaitu-proxy-keep.plist` | user LaunchAgent |

`references/`:

| File | Contents |
|---|---|
| `references/mihomo-config.md` | `config.yaml` annotated section by section, rule order, hot reload, debug logging |
| `references/leak-verification.md` | the seven audit checks with exact commands and pass criteria |
| `references/page-load-diagnosis.md` | per-resource protocol/timing recipe for "the page is slow but curl is fine", and how to read the result |

## Verification checklist

- `k2b-node status` reports `connected | proxy` and the egress responds
- `mihomo -t` passes
- All seven audit checks green
- Domestic and LAN traffic unaffected: `curl www.baidu.com` 200, `curl http://<gateway>` 200
- Zero global IPv6 addresses
