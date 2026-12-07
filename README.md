# kaitu-proxy

A two-layer proxy built from the **mihomo kernel + Kaitu**: Kaitu acts purely as a SOCKS5 egress, mihomo owns the TUN device, DNS and split routing.

This repo is both a deployable configuration and a Hermes Agent skill (`SKILL.md`). It targets macOS and includes substitution notes for Linux and Windows.

## Why this shape

Kaitu's built-in TUN mode is a single global path. It cannot express "domestic direct + named hosts via the node + per-process routing". Demoting Kaitu to a SOCKS5 egress (`mode: proxy`) and letting mihomo own the TUN gets you both:

- geosite / rule-set level split routing (domestic direct, everything else through the node)
- per-process rules (ChatGPT forced through the node, Tailscale forced direct)
- fake-ip DNS plus `dns-hijack`, so plaintext DNS has nowhere to escape
- Kaitu's own nodes and censorship-resistant transport

```
app traffic
   ↓
mihomo (root daemon) — TUN 198.18.0.1/30, fake-ip DNS 198.18.0.2, mixed-port 7897
   ↓ rules: domestic DIRECT / everything else → PROXY group → KAITU
Kaitu (root daemon) — SOCKS5 egress only on 127.0.0.1:1080, mode: proxy (builds no TUN)
   ↓
k2v5 node → real egress IP
```

Critical: Kaitu must stay in `mode: proxy`. The moment it builds its own TUN it competes with mihomo for routes.

## Three real faults this configuration fixes

| Fault | Symptom | Cause |
|---|---|---|
| Google static assets time out | Gmail / Chrome feel slow; each resource stalls 5 s | The `China-Site` rule-set (~136k entries) contains `gstatic.com` and `googleapis.com`, so they match DIRECT |
| Log growth | `boot.log` reaches 150 MB in three days | `log-level: info` writes a few lines per connection, with no rotation |
| IPv6 bypasses the proxy | The host's real ISP IPv6 address is exposed to the far end | mihomo runs `ipv6: false` and the TUN has no v6 address, so v6 traffic never enters the kernel |

The fixes live in `references/` and in `templates/start-b.sh`.

## Quick start

Prerequisites: Kaitu installed and connected from the App; mihomo kernel installed.

```bash
# 1. Config directory + routing assets (all from this clone)
mkdir -p ~/.config/mihomo-tun
cp config.yaml.example ~/.config/mihomo-tun/config.yaml
sed -i '' "s/REPLACE_WITH_A_RANDOM_STRING/$(openssl rand -hex 24)/" ~/.config/mihomo-tun/config.yaml
cp -R ruleset GeoSite.dat ~/.config/mihomo-tun/
# config.yaml.example carries the full 71-rule set, not a subset

# 2. Validate
mihomo -t -d ~/.config/mihomo-tun -f ~/.config/mihomo-tun/config.yaml

# 3. Convert Kaitu to proxy mode
./templates/k2b-node sync
./templates/k2b-node status      # expect: state: connected | mode: proxy

# 4. Expand the __HOME__ placeholders (launchd and the root daemon cannot use $HOME)
mkdir -p /tmp/kaitu-proxy
for f in templates/*; do sed "s|__HOME__|$HOME|g" "$f" > "/tmp/kaitu-proxy/$(basename "$f")"; done
grep -c "__HOME__" /tmp/kaitu-proxy/* 2>/dev/null | grep -v ":0" && echo "WARNING: placeholder left" || echo "placeholders expanded"

# 5. Install the daemons — one self-checking script (needs root, interactive)
sudo bash /tmp/kaitu-proxy/install-macos.sh
```

`install-macos.sh` does the whole root flow in one shot and refuses to leave you offline: it
preflights the Kaitu connection and the config files, stops the previous client (running the quit
as the console user, because quitting a GUI app as root silently does nothing), stops a leftover
Clash core, installs the daemon with `bootout` first so a re-run works, polls up to 35 s for the
TUN, installs the user-level keepalive from root via `gui/$(id -u $SUDO_USER)`, and prints the
before/after evidence in one block. If the TUN never comes up it removes the daemon, restores the
previous proxy and exits non-zero. Re-running it is safe.

Everything it prints matters: the machine's network is being cut over while it runs, so you may
lose visibility into it. Do not pipe the output to a file you cannot reach.

`__HOME__` is a placeholder on purpose: the launcher is started by launchd in the root domain,
where `$HOME` is `/var/root`, so neither `$HOME` nor `~` expands correctly. `sed` at install time
is the only form that works for both the scripts and the plists. `k2b-node` has no placeholder —
it resolves paths via `expanduser()` at runtime.

Roll back to the pre-B proxy (`PREVIOUS_PROXY` in `rollback.sh` selects `kaitu` / `clash` / `none`):

```bash
sudo ~/.config/mihomo-tun/stop-b.sh
```

## Layout

| Path | Purpose |
|---|---|
| `config.yaml.example` | complete config with all 71 rules; copy and replace the `secret` placeholder |
| `ruleset/*.mrs` | China-Site / China-IP / Local-IP rule providers, consumed via `./ruleset/` relative to `-d` |
| `GeoSite.dat` | geosite data for `GEOSITE,google` and `nameserver-policy geosite:cn`; must sit in the `-d` directory |
| `SKILL.md` | the full skill: deployment steps, 14 pitfalls, cross-platform notes |
| `references/mihomo-config.md` | `config.yaml` annotated section by section, rule order, hot reload, debug logging |
| `references/leak-verification.md` | seven audit checks for egress, DNS and IPv6, with pass criteria |
| `references/page-load-diagnosis.md` | per-resource protocol and timing recipe for "the page is slow but curl is fine" |
| `scripts/acceptance-check.sh` | eleven-group self-check for a freshly deployed device; exits with the failure count |
| `templates/start-b.sh` | root launcher: start mihomo, four-stage DNS repair, disable IPv6, log rotation, watchdog |
| `templates/stop-b.sh` | graceful rollback: restore DNS/v6, unload the daemon, restore the previous proxy |
| `templates/rollback.sh` | shared rollback target (`PREVIOUS_PROXY` = kaitu / clash / none), sourced by start-b, stop-b and the installer |
| `templates/install-macos.sh` | one-shot self-checking root installer: preflight, cutover, TUN poll, keepalive, evidence, auto-rollback |
| `templates/kaitu-proxy-keep.sh` | every 120 s, keep Kaitu in proxy mode |
| `templates/k2b-node` | `status` / `sync` / `list` CLI |
| `linux/` | complete Linux/systemd port (units, installer, launcher, acceptance check) — see `linux/README.md` |
| `templates/local.mihomo.k2b.plist` | root LaunchDaemon |
| `templates/local.mihomo.kaitu-proxy-keep.plist` | user LaunchAgent |
| `templates/k2-user-launch.sh` | non-root `k2` LaunchAgent wrapper (`k2 run` + auto `k2 up`) |
| `templates/local.mihomo.k2-user.plist` | non-root `k2` user LaunchAgent |
| `templates/switch-k2-nonroot.sh` | one-shot macOS migration from root `kaitu.plist` to non-root `k2` (5-gate verified, auto-rollback) |
| `templates/rollback-k2-root.sh` | one-shot rollback from non-root `k2` back to root `kaitu.plist` |

### Non-root `k2` isolation on macOS (recommended, fixes #9)

Running `k2` as root under `/Library/LaunchDaemons/kaitu.plist` lets app upgrades or GUI clicks reset `mode: tun` and strip mihomo's `0.0.0.0/1` routes. On any existing macOS B-mode machine, migrate `k2` to a standalone non-root user LaunchAgent (`~/.local/bin/k2`) in one command (preserves the current node and rolls back automatically if any of the 5 gates fails):

```bash
git pull
sudo bash templates/switch-k2-nonroot.sh
bash templates/switch-k2-nonroot.sh --check
```

> **Trade-off after migrating:** the default non-root `k2` runs as a user LaunchAgent, so it starts
> at **login**, not at boot. Under FileVault, pre-boot unlock already logs into the desktop session;
> on an unencrypted headless machine that must proxy before login, either run the plist as a
> `/Library/LaunchDaemons/` job with `<key>UserName</key>` (boot-time startup while still non-root)
> or keep `k2` root and rely on the #9 watchdog.
>
> **Note (#9/#10):** `~/.local/bin/k2` is symlinked to `Kaitu.app/Contents/MacOS/k2` so app upgrades
> do not leave the non-root daemon on a stale copy (`k2-user-launch.sh` logs `k2 version` at startup
> and backs off every 60 s in-process if the binary is temporarily absent). `switch-k2-nonroot.sh`
> calls `k2 down` before `bootout`, probes `:1777`/`:1080` with `SO_REUSEADDR` (avoiding the 30 s
> `2*MSL` `TIME_WAIT` false-busy trap), and escalates to `SIGKILL` on any root `k2 run` still alive
> after 5 s. Auto-rollback to root `system/kaitu` remains active on any gate failure.

Only a few values need changing per device: the `D` / `K` / `MH` paths inside the scripts and the
plist `Label`s. The link rebuild no longer needs a NIC name — it detects the default-route
interface and its medium at runtime (Wi-Fi → airport power cycle, anything else → `ifconfig
down/up`), and never touches an interface that is not carrying the default route.

Two more that only show up on a second machine:

- **`PREVIOUS_PROXY` in `rollback.sh`** — the rollback target, shared by `start-b.sh`,
  `stop-b.sh` and the installer. B mode replaces whatever proxy the machine was already running,
  and that is not always Kaitu's own TUN. Set it to `kaitu` (default), `clash` (with `CLASH_APP`
  pointing at the .app), or `none`. Getting this wrong means a rollback either leaves the machine
  offline or starts two clients fighting over the same ports.
- **Port and startup conflicts with a pre-existing client** — if the machine already runs a
  Clash-family client that listens on 7897 and starts at login, it will fight the daemon after a
  reboot. Either disable its auto-start or move `mixed-port`. Keep the old client installed until
  acceptance passes, then disable it deliberately — it is the rollback path.

## Acceptance checklist

Run this on the new machine after the daemons are loaded. It prints one line per check and exits
with the number of failures, so it can gate a rollout:

```bash
./scripts/acceptance-check.sh                    # core checks
./scripts/acceptance-check.sh --country US       # also assert the egress country
sudo ./scripts/acceptance-check.sh --tcpdump en5 # also capture plaintext DNS on the wire
```

| Group | What passing means |
|---|---|
| 1. files | `config.yaml`, `GeoSite.dat` and the three `.mrs` files are present and non-empty |
| 2. binaries and Kaitu | mihomo on PATH or in `~/.local/bin`; Kaitu `connected` and in `proxy` mode; SOCKS5 1080 accepting |
| 3. tunnel and controller | TUN holds `198.18.0.1`; the controller answers with the configured secret; `mode=rule`; `ipv6=false` |
| 4. rules | the UDP/443 reject is rule **#1**; `GEOSITE,google` exists |
| 5. egress | a public IP is reachable and, with `--country`, matches |
| 6. far end | Google's own resolver reports an `edns0-client-subnet` in the egress range — the hardest geography evidence available |
| 7. DNS hijack | all four resolvers (8.8.8.8, 1.1.1.1, 114.114.114.114, 223.5.5.5) answer with fake-ip; a real IP means a leak |
| 8. attribution | each critical host is matched by the rule you expect, read per connection — not by summing counters |
| 9. IPv6 | no global v6 address, and a v6 connect to the internet fails |
| 10. regression | domestic sites load **direct**, the LAN gateway answers, Tailscale stays up |
| 11. wire (`--tcpdump`) | no plaintext DNS for proxied hosts leaves the interface |

One check cannot be automated: open a page in a browser with the cache disabled and confirm every
resource reports **h2**. Any `h3` means the QUIC rule is not first. Recipe:
`references/page-load-diagnosis.md`.

A `000` on a domestic site in group 10 is a real failure, not noise — hand-check the direct path
before shipping the device. Full pass criteria live in `references/leak-verification.md`.

## Using it as a Hermes skill

```bash
ln -s "$PWD" ~/.hermes/skills/kaitu-proxy
```

Then "set up mihomo + Kaitu on this machine" or "audit egress IP and DNS leaks" will load it automatically.

## Caveats

- This is a **personal configuration** and ships no node credentials. `kaitu-proxy.yaml` (which carries the full `k2v5://` URL and cert pins) is deliberately excluded from version control.
- Switch nodes via **App → Connect → `k2b-node sync`**. Pins are per-node and long-lived (measured: a live yaml's pin was byte-identical to the cached inventory's pin days later), so a hand-assembled URL from the cached `serverUrl` plus your account userinfo is a valid recovery path — verify with `k2 up` before relying on it. What fails is a **dead or rotated node**, which returns `tls: failed to verify certificate` / pin mismatch on every mode and path; test a second known-good node before concluding the config is broken. See pitfall 7.
- A node switch is global: there is a single upstream SOCKS egress, so moving Gmail also moves ChatGPT / Claude. Neither OpenAI nor Anthropic serves Hong Kong.
- **Quitting the previous client clears the macOS system proxy, and that is correct.** After the cutover `scutil --proxy` reports `HTTPEnable: 0` where it used to point at `127.0.0.1:7897`. B mode captures everything at layer 3 through the TUN, so nothing depends on that setting, and tools with `7897` hardcoded keep working because mihomo listens on the same mixed-port. Do not "fix" it by re-enabling the system proxy — an HTTP proxy setting on top of the TUN is redundant and can cause loops. Two consequences worth knowing: a post-deploy audit that only checks the system proxy will wrongly conclude the proxy is off, and if the previous client used a *different* port, tools that relied on the system proxy rather than their own setting will now reach mihomo's 7897 instead.

## License

MIT
