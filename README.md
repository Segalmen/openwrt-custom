# DSCP Policies for SQM – OpenWrt

Custom SQM setup for OpenWrt using **CAKE**, **DSCP**, and **nftables**,
designed to improve latency-sensitive traffic prioritization.

Works for VoIP, video conferencing, remote desktop, consoles, streaming — any
real-time application that benefits from low and stable latency.

This project provides:

- A custom SQM script (`Seg_Layer_Cake.qos`)
- nftables-based DSCP marking (IPv4 / IPv6)
- Traffic classification with priority rules and bulk downgrade
- Download classification through kernel `ctinfo` DSCP restore
- Automated installer with dependency handling
- Optional size tiers on priority traffic and network-wide service classes
  (DNS, SSH, video conferencing, live broadcasting, SIP and Wi-Fi calling)
- LuCI tabs under **Network → SQM QoS**: SQM, Connections, Server Rules,
  Server History, Captures, Lag Simulator
- One-click conntrack flush button for the priority devices
- Server Rules: block remote server ranges, or name them as labels
- Packet captures (tcpdump) from LuCI, downloaded through the web interface
- Lag Simulator: added latency, jitter and loss per device (netem)
- Diagnostic tool to validate the full DSCP / SQM / CAKE pipeline
- **Tier-aware DSCP dropdowns** with full coverage of all CAKE tiers
- Optional **Bootstrap Dark Blue** LuCI theme (installed, not activated)

---

## DSCP Policies (LuCI)

The custom SQM interface adds a **DSCP Policies** tab in LuCI.

### Multi-Queue Support
`cake_mq` spreads the queue across multiple CPU cores or NIC queues. It is
**off by default**: without system tuning (one queue per core, RPS off on the
WAN, irqbalance) it can perform worse than plain `cake`. sqm-scripts made the
same choice in 1.7.2. Turn it on only if you can measure the difference.

### DSCP Restore via conntrack (ctinfo)
Store DSCP into conntrack mark and restore it on ingress using the `ctinfo`
kernel action. All classification rules run in postrouting, and the kernel
restores the mark on download traffic before CAKE sees it.

> **Keep ctinfo enabled in every topology, including double NAT.**
> On Linux, ingress traffic is redirected to the IFB (and shaped by CAKE)
> *before* nftables prerouting runs, so download traffic can only be
> classified through ctinfo. Verified on a router sitting behind another
> OpenWrt router: download priority rules matched with ctinfo ON.
>
> With ctinfo OFF, rules move to prerouting and only **upload** traffic is
> classified; download traffic reaches CAKE with the DSCP it arrived with.

### Rule order — read this first

The classification rules form a cascade, evaluated in the order below. The
Services and Browsing rules match CS0 only: they never change an existing
mark. The Bulk rule does: on a priority device, traffic to a Bulk port goes to
the Bulk tier even when it also matches a Priority rule. Big HTTPS leaves
alone what already carries the Priority UDP DSCP.

| # | Rule | What it matches | Typical result |
|---|------|-----------------|----------------|
| 1 | Priority UDP | priority devices, Priority UDP ports | Voice tier |
| 2 | Priority TCP | priority devices, Priority TCP ports | your choice |
| 2b | Size tiers (optional) | rules 1 and 2, by packet size | medium / Bulk tier |
| 2c | Services (optional) | every device, service ports, still CS0 | per service |
| 3 | Bulk | priority devices, Bulk port lists | Bulk tier |
| 3b | Big HTTPS | priority devices, HTTPS packets > 1000 bytes, or connection above the web limit | Bulk tier |
| 4 | Browsing | web traffic still CS0, from any device, below the web limit | Video tier |

Two consequences worth knowing. Whatever the Bulk rule marks never reaches
Browsing: with Bulk on, only the light HTTPS pages of a priority device get it. And
Big HTTPS only acts on ports the Bulk rule left alone — which is why 443 is
absent from the default Bulk TCP ports: plain HTTP goes to Bulk wholesale,
while on HTTPS each packet is judged by size and each connection by volume,
keeping browsing responsive and sending large downloads to the Bulk tier.

### Priority UDP Classification
Mark UDP traffic from/to priority devices on the specified ports with a
configurable DSCP value. Suitable for VoIP, video calls and other real-time
apps.

The configured ports are matched on both sides of each flow: the local
port (consoles and clients with a fixed local port) and the remote server
port (clients that use a random local port, common on PC).

### Priority TCP Classification
Mark TCP traffic from/to priority devices (optional), with the same
local/remote port matching as Priority UDP.
Useful for remote desktop or video calls over TCP. The default DSCP, `CS0`,
gives no priority: select `AF41` for these uses.

### Size tiers on priority traffic (optional, off by default)
Refines rules 1 and 2 by packet size. UDP: packets up to the small threshold
(default 160 bytes) keep the class set above, medium packets (up to 1300
bytes) get the medium class (default `CS4`), larger ones go to the Bulk class.
TCP: packets above the small threshold go to the Bulk class. A large packet
on a priority port is a transfer (update, download inside the application),
not real-time traffic.

That is the upload side, judged packet by packet. On download CAKE only knows
the connection, so each connection is judged on the average size of the packets
it *receives*: above the small threshold, UDP gets the medium class; above the
medium threshold with at least 1 MB received, UDP and TCP go to the Bulk
class. A large packet sent by the device no longer demotes what it receives.
Leave this option off for uses that receive a steady stream of full-size
packets in real time, such as cloud streaming, or a remote desktop over TCP:
they cannot be told apart from a transfer. The download side needs ctinfo ON.

### Network-wide services (optional, off by default)
Classes for every device on the network, each one marking only traffic that
is still CS0, so a mark set by an application or by the priority rules is
kept. Traffic is recognized by its port: an application that falls back to
port 443 is treated as web traffic, and the content of a VPN cannot be told
apart.

- **ICMP (ping)** — not marked by default, `CS3` or `CS5` selectable. Only
  changes the ping itself, not the latency of your applications
- **DNS and NTP** → `CS3`: UDP 53, 853, 5353, 123; TCP 53, 853. DNS over
  HTTPS uses port 443 and is treated as web traffic
- **SSH** → `AF41`: TCP 22. File transfers over SSH get the same class, unless
  the SSH client marks them itself
- **Video conferencing** → `AF41`:
  - Teams: UDP 3478-3481, 50000-50059
  - Zoom: UDP 3478-3479, 8801-8810; TCP 8801-8802
  - Webex: UDP 5004, 9000; TCP 5004
  - Google Meet: UDP 3478, 19302-19309
  - TURN over TLS: TCP 5349
- **Live broadcasting (RTMP)** → `AF41`: TCP 1935-1936 (RTMP), 2935-2936
  (RTMPS), for a live stream you send. Services that receive RTMPS on port
  443, such as YouTube, are treated as web traffic, like watching video
- **SIP signalling and Wi-Fi calling** → `EF`: UDP and TCP 5060-5061 for the
  setup of SIP calls, UDP 500 and 4500 for Wi-Fi calling, voice included. The
  voice of a SIP phone (RTP) uses other ports: it is prioritized if the phone
  marks it, otherwise add the phone and its RTP range to the Priority UDP rule.
  Any other IPsec VPN uses 500 and 4500 too and gets the same class, downloads
  included

### Bulk Traffic Classification
Mark the web traffic of priority devices with a lower DSCP value so it does
not compete with real-time traffic. Since v1.8.0 it has its own port lists,
`bulk_tcp_ports` and `bulk_udp_ports`, independent of the browsing ones.
Defaults: `80,8080` for TCP, empty for UDP. Leaving either empty falls back
to the matching browsing list, which is how installs before v1.8.0 behaved.
With the defaults, all QUIC traffic (UDP 443) of the priority devices
therefore goes to Bulk, web pages included. To leave QUIC alone, enter a port
you do not use, such as `9`, in `bulk_udp_ports`.

### Big HTTPS Auto-Downgrade
Downgrades large HTTPS packets (> 1000 bytes) from priority devices to the
Bulk DSCP value, and every packet of an HTTPS connection above the web
connection limit (see below). It lives inside the
Bulk rule, so it requires Bulk Classification to be enabled, and it only acts
on ports the Bulk lists leave alone. Keep 443 out of `bulk_tcp_ports` for it
to do anything.

### Browsing Classification
Optionally classify web browsing traffic (HTTP/HTTPS/QUIC) with a specific
DSCP value. Only marks CS0 traffic — does not overwrite existing marks, so
with Bulk enabled it skips whatever the Bulk rules of a priority device matched. A
connection above the web connection limit is no longer marked.

### Web connection limit
`web_max_mb` (default `2`, *Web connection limit (MB)* in LuCI) is the data a
web connection may transfer, both directions added (× 1 000 000 bytes), while
still treated as browsing. Above it:

- with Browsing on, the connection falls back to Best Effort
- on a priority device with Big HTTPS on, it goes to the Bulk tier

CAKE classifies a download from the last packet the device *sent*, and a
download mostly sends small ACKs: packet size alone cannot tell it apart, the
volume of the connection can. `0` disables the limit.

The limit reads the conntrack byte counters. A tool that resets them, such as
`nlbwmon`, makes every connection look new and the limit has no effect.

### Common ports per use case

The Priority device and port lists ship empty. Add the devices and ports of
your own latency-sensitive uses; the table below gives common examples.

| Use case | Ports |
|----------|-------|
| Consoles and PC clients | UDP `3074`, `3478-3480`, `3659`, often somewhere in `10000-45000` |
| Remote desktop | RDP: TCP and UDP `3389`; VNC: TCP `5900` |
| WireGuard | UDP `51820` |
| OpenVPN | UDP `1194` (can fall back to TCP, or to 443) |
| IPsec / IKEv2 | UDP `500` (key exchange), `4500` (NAT traversal) |
| Teams | UDP `3478-3481`, `50000-50059` |
| Zoom | UDP `3478-3479`, `8801-8810` |
| Webex | UDP `5004`, `9000` |
| Google Meet | UDP `3478`, `19302-19309` |
| FaceTime | UDP `3478-3497`, `16384-16387`, `16393-16402` |
| SIP phone | UDP `5060-5061`, plus the RTP range given by the phone or the provider |

Two things worth knowing. A VPN tunnel is a **single flow** for CAKE, so
everything inside it — a video call and a file download alike — gets the class
you set for it. And Teams screen sharing uses `3481`: include it when you
list the Teams ports.

---

## DSCP Quick Reference

Each dropdown in the **DSCP Policies** tab now displays the target CAKE
tier directly in the option label, so you can choose values without
memorizing the diffserv4 mapping.

### CAKE diffserv4 tier mapping

| CAKE Tier | DSCP values | Typical use |
|-----------|-------------|-------------|
| **Voice** (highest) | CS4, CS5, CS6, CS7, EF, VA | Real-time interactive, VoIP, network control |
| **Video** | CS2, CS3, AF2x, AF3x, AF4x | Multimedia, conferencing, streaming, OAM |
| **Best Effort** | CS0, AF1x | Default traffic |
| **Bulk** (lowest) | CS1, LEPHB | Background, scavenger, bulk downloads |

Source: the `diffserv4` table in the Linux kernel (`net/sched/sch_cake.c`).

### Choosing the right value for browsing

The `browsing_dscp` dropdown spans three tiers (Video, Best Effort, Bulk),
with three recommended profiles:

- **Real-time-first setup** → use `AF11` (browsing stays in Best Effort,
  below the Video and Voice tiers)
- **Browsing-priority setup** → use `AF21` (default, boosts web into the
  Video tier, above Best Effort and Bulk)
- **Strong deprioritization** → use `CS1` or `LEPHB` (browsing yields
  to everything in Bulk tier)

### Recommended values per dropdown

| Dropdown | Recommended | Rationale |
|----------|-------------|-----------|
| Priority UDP | `EF` (default) | Voice tier on diffserv3, diffserv4 and diffserv8; Wi-Fi AC_VO |
| Priority TCP | `CS0` (default) | Login and control TCP shouldn't compete with real-time UDP |
| Browsing | `AF21` (default) or `AF11` (real-time-first) | See profiles above |
| Bulk | `CS1` | Classic background; `LEPHB` for the modern RFC8622 equivalent |

---

All required dependencies are handled automatically by the installer.

---

## Requirements

### Supported system
- OpenWrt **25.x** (apk) — fully supported, tested target.
- OpenWrt **24.x** (opkg) — best-effort. The installer detects opkg and uses it,
  but package names may have shifted on older trees; critical kernel modules
  are validated at install time (the install aborts if any are missing).
- Earlier versions are not supported.

### Required packages

The following packages are required for full functionality
(all are automatically installed by `install.sh`):

- `luci-app-sqm` – SQM LuCI interface
- `sqm-scripts` – SQM framework
- `kmod-sched-cake` – CAKE queue discipline
- `kmod-ifb` – IFB support (for ingress shaping)
- `kmod-sched-ctinfo` – TC ctinfo action (DSCP restore from conntrack)
- `nftables` – DSCP marking and classification
- `kmod-nft-core` – nftables kernel support
- `kmod-nf-conntrack` – connection tracking
- `tc` / `tc-full` – traffic control utilities
- `ip-full` – advanced IP tooling
- `lua` – required for rpcd backend
- `luci-lib-jsonc` – JSON handling for LuCI / rpcd
- `conntrack` – required for the Flush Conntrack button
- `luci-lua-runtime` – Lua runtime used by the rpcd backend
- `kmod-sched-flower`, `kmod-netem` – Lag Simulator (per-device netem)
- `tcpdump` – packet captures
- `ca-bundle` – HTTPS for the CIDR suggestion (RIPEstat); a TLS backend for
  `uclient-fetch` (`libustream-mbedtls`) is added only when none is present

### Permissions
- Root access on the router is required
- `rpcd` and `uhttpd` services must be running

---

## Features

- CAKE queue discipline for upload and download
- Installed version recorded at install time and shown in the DSCP Policies
  tab, in the `dscp-validate.sh` report header and in the system log at startup
- Optional **CAKE multi-queue (cake_mq)** support for multi-core hardware
- Dual-mode ingress pipeline:
  - **ctinfo ON** → postrouting rules + kernel ctinfo restore (recommended, required for download)
  - **ctinfo OFF** → prerouting rules, upload classification only
- nftables-based DSCP marking (IPv4 / IPv6)
- Separate **UDP and TCP priority classification**
- **Big HTTPS auto-downgrade** (> 1000 bytes → Bulk DSCP)
- **Web connection limit** — large downloads leave the Browsing class
- Optional **web browsing traffic classification** (CS0-only, non-destructive)
- Optional **bulk traffic classification**
- Browsing conditioned on CS0 — never overwrites existing DSCP marks
- IPv4 and IPv6 classification (Server Rules, Ban and Label are IPv4 only)
- **Tier-aware DSCP dropdowns** — every option shows its target CAKE tier
- **DSCP coverage** — the standard classes are available across dropdowns,
  including LEPHB (RFC8622) for modern scavenger traffic; CS6 and CS7, meant
  for network control, are not offered
- Automatic SQM lifecycle integration (start/stop/restart)
- Clean nftables setup and teardown hooks
- Automatic dependency installation using **opkg** or **apk**
- Robust installer with disk space check, WAN auto-detection, dry-run mode
- **One-click conntrack flush** for the priority devices (LuCI)
- Optional **size tiers** on priority traffic and **network-wide services**
- **Server Rules**, **Server History**, **Captures** and **Lag Simulator**
  tabs (see below)
- **Diagnostic tool** with a masked report and a health check

---

## DSCP processing pipeline

### ctinfo ON (recommended)

```
nftables postrouting
  → DSCP mark (upload + download)
  → Store DSCP into conntrack mark

tc ingress (ctinfo)
  → Restore DSCP from conntrack mark on download

CAKE diffserv classification
```

### ctinfo OFF

```
nftables prerouting
  → DSCP mark (upload only)

nftables postrouting
  → Store conntrack mark only

tc ingress (simple redirect — runs before prerouting)
  → CAKE sees download traffic with the DSCP it arrived with
```
> Not recommended. Download traffic is redirected to the IFB before
> nftables prerouting runs, so no rule can classify it. Use ctinfo ON
> in every topology, including double NAT.

---

## LuCI tabs (Network → SQM QoS)

The installer turns **Network → SQM QoS** into a tabbed page. The first tab,
**SQM**, is the SQM page itself with its four sub-tabs (Basic Settings, Queue
Discipline, Link Layer Adaptation, DSCP Policies). It replaces the page of
`luci-app-sqm` (`sqm.js`, backed up), and the menu change lives in its own file
(`luci-app-sqm_dscp.json`). Uninstalling gives back the original page and menu.

### Connections

A **real-time DSCP Connections view**.

### Features
- Live conntrack-based connection monitoring
- IPv4 and IPv6 visibility
- Source / Destination IP + Port (with full IPv6 tooltip)
- DSCP class decoding (CS0–CS7, AFxx, EF, VA, LE) coloured by CAKE tin, as
  mapped by `diffserv4` — the mode shipped in `sqm.config`:
  - 🔴 Red — Voice tin (CS4, CS5, CS6, CS7, EF, VA)
  - 🔵 Teal — Video tin (CS2, CS3, AF2x, AF3x, AF4x)
  - 🟡 Gold — Best Effort tin (CS0, AF1x, anything unlisted)
  - ⚪ Grey — Bulk tin (CS1, LE)

  On `diffserv3` or `diffserv8` these colours no longer match the tins.
- Real-time PPS / BPS statistics with moving average
- **Adaptive polling** — adjusts interval (1–10s) to the router's response time
- **Pause / Resume** button to freeze the view for analysis
- **Connection counter** with filter display (`X / Y total`)
- Multi-term filter with AND logic (e.g. `192.168.1.100 udp ef`)
- Column sorting
- Zoom levels (50%–100%), relative to the theme's text size
- **Flush Conntrack button** — clears active conntrack entries for the
  priority devices (IPv4 + IPv6) configured in DSCP Policies. Reads the IPs
  dynamically from UCI, asks for confirmation, then displays the number of
  flushed flows. Useful after changing DSCP rules to force re-classification
  of in-flight connections. Networks wider than `/24` (IPv4) or `/64` (IPv6)
  are skipped.
- Public destinations link to ipinfo.io, and show the name of the Server
  Rules entry that covers them
- Per-flow buttons (a priority flow is one marked EF, CS5, CS4 or
  AF41 to AF43):
  - **⛔ Ban / ▶ Enable** — add the server's range to Server Rules, or
    enable the rule that covers it. A new rule is always created disabled.
  - **📌 Log** (priority flows) — record the server in Server History
  - **🏷️ Label** (priority flows) — name the server's range. A new label
    is created as a disabled rule (label only, no blocking); adding the
    range to an existing active rule blocks it, and the dialog then warns
    and shows **Label and block**
  - **📷 Ports / 📷 Full / 📷 Capture** — start a tcpdump capture: the
    priority ports, all traffic with this server, or with this IP
- The suggested range is the range of the rule that already covers the IP,
  else the real BGP prefix announced for it (RIPEstat), else a /16 next to one
  of your rules, else a /24. Always editable. The lookup sends the server's IP
  address to `stat.ripe.net` when you open the Ban or Label dialog.
- Rule names accept letters, digits and `_`; spaces typed become `_`.

### Server Rules

Remote IPv4 ranges grouped in named rules (`/etc/config/serverrules`). An
enabled rule drops traffic to and from its ranges (nftables table
`inet serverrules`); a disabled rule is a label only, shown in Connections
and Server History. **Enable blocking** turns all rules on or off at once.

- **Reload** — the table is rebuilt in a single `nft` transaction: on any
  error the previous table stays in place. Overlapping or adjacent ranges
  are merged, and the drop counters restart from zero at each reload.
- **Enable blocking** — section `global`, option `enabled`, an OpenWrt
  boolean (`0`/`off`/`false`/`no`/`disabled` = off). Blocking is on by
  default (no section, no option); a single `global` section set to off is
  enough to disable it, which removes the table. The `enabled` option of a
  rule is read the same way.
- **Range checks** — only IPv4 CIDR is accepted (`a.b.c.d/p`, `/32` for one
  address; `a-b` ranges are no longer accepted). Ranges that contain any
  private/reserved address (`192.0.0.0/8` covers `192.168.0.0/16`), prefixes
  shorter than `/8` and malformed entries are refused in the pages; in a hand-edited config the script skips and logs them:
  `logread -e serverrules`.

### Server History

Servers recorded with **📌 Log**, with the rule name saved at that time (or the
rule that covers them today when there was none), the port, the DSCP class and how many times they were logged
(`/etc/sqm-dscp/server-history.jsonl`).

### Captures

Captures started from Connections, stored in RAM (`/tmp/dscp-captures`),
never served publicly: download goes through the authenticated LuCI session.
At most 300 seconds and 200,000 packets per capture, one capture per
interface, four at once. A capture also stops when its file reaches a quarter
of the memory available at the start, 100 MB at most.
Capture on `br-lan` to see the client IP, on the WAN device to see the DSCP
marks as they leave the router.

### Lag Simulator

Adds latency, jitter and packet loss to selected devices, matched by MAC
address, with netem (`/etc/config/lagsim`, off by default). It only makes a
connection worse, never better, and does not touch the SQM qdiscs. *Both*
splits the delay and jitter between the two directions, so a ping shows the
value you set; loss applies in each direction, so a round trip loses about
twice the value you set. When the standalone `lagsim`
package is installed, its files are used and left in place.

These pages only act on explicit clicks; Ban, Enable, Flush Conntrack and
Clear all ask for confirmation.

---

## Diagnostic tool

`/root/dscp-validate.sh` reads the whole chain (SQM, nftables, conntrack,
ctinfo, CAKE) and ends with a health check that names each problem and where
to fix it. It changes nothing on the router.

### Usage

```sh
# On screen, and saved in RAM to share it
/root/dscp-validate.sh | tee /tmp/dscp-report.txt

# With the real addresses and host name, for yourself only
/root/dscp-validate.sh --full

# Adds the complete nftables table
/root/dscp-validate.sh --rules
```

**IP addresses, MAC addresses and the host name are masked by default**. Each
one keeps the same label through the report (`<IPv4-1>`, `<MAC-1>`), so the
lines about one device can still be matched. Read a report before you publish
it all the same: the router model, interface names and settings are shown.

The exit code is `0` when the health check finds no problem, else `1`.

Reports saved in `/tmp` are in RAM: nothing is written to flash, and they are
gone after a reboot. To copy one to your computer, run this on the computer —
`scp` is built into Windows 10/11, macOS and Linux:

```sh
scp -O root@192.168.1.1:/tmp/dscp-report.txt .
```

Replace `192.168.1.1` with your router's address. `-O` makes recent
OpenSSH clients use the classic SCP protocol, the one OpenWrt's Dropbear
server speaks (it has no SFTP server by default). If your `scp` reports
`-O` as an unknown option, it is an older client: run the command without
it.

### What the report includes

1. SQM interface, IFB interface, and the device Internet traffic leaves by
2. SQM configuration
3. nftables `sqm_dscp` table status and rule count (depends on enabled options)
4. Priority UDP rule counters (per IPv4/IPv6 × upload/download)
5. Priority TCP rule counters
6. Size tier counters (when enabled)
7. Network-wide service counters (when enabled)
8. Bulk TCP rule counters
9. Bulk UDP rule counters
10. Big HTTPS auto-downgrade counters
11. Browsing classification counters
12. Conntrack ctmark storage stats
13. CAKE qdisc summary (upload + download)
14. CAKE per-tin latency (Bulk / Best Effort / Video / Voice)
15. Total bytes shaped and packets dropped
16. Active conntrack entries for each priority device
17. ctinfo status: kernel module, UCI option, filter on the WAN ingress
18. Server Rules: ranges loaded, packets dropped, rules configured
19. Lag Simulator status
20. Router and network: model, CPU cores, packet steering, RX queues, flow
    offloading, IPv6, package versions, other tables that set DSCP
21. Last SQM messages of the system log
22. The full nftables table (`--rules` only)

### What the health check looks for

- SQM disabled, another script selected, script missing, rules not loaded,
  service not started at boot
- CAKE missing in one direction, or not in `diffserv4` mode
- Bandwidth still set to the example values
- SQM on another device than the one Internet traffic leaves by (PPPoE)
- ctinfo off, or its filter missing
- Flow offloading on
- Rules on without any priority device or port, Priority TCP left on `CS0`,
  IPv6 in use without a priority IPv6 address
- Another tool that also sets DSCP, `nlbwmon` with the web connection limit
- Option values refused by the script
- Which of the enabled rules have matched traffic since SQM started

It cannot tell whether an application uses the ports you configured: run the
application, then look at the counters and at the Connections tab.

---

## Installation

### Package manager compatibility

The installer automatically detects the package manager:

- **OpenWrt ≤ 24.x** → uses `opkg`
- **OpenWrt ≥ 25.x** → uses `apk`

### One-command install

```sh
cd /tmp && \
uclient-fetch -O - https://codeload.github.com/Segalmen/openwrt-custom/tar.gz/refs/tags/v2.0.4 | tar xz && \
cd openwrt-custom-* && \
sh install.sh
```

### Installer options

```sh
sh install.sh --dry-run   # Show what would be done without making changes
sh install.sh --force     # Overwrite existing SQM config without confirmation
                          # (backed up; same values kept as with "y" below)
```

### The installer will

- Check disk space and verify source files
- Install required packages — critical kmods (CAKE, IFB, ctinfo, nftables, ...)
  abort the install on failure; non-critical packages warn and continue.
- Copy all files to the correct locations
- Back up existing `sqm.js` and `sqm.config` as `.orig` (skipped if the
  existing file is already the custom version), and back up the active
  `/etc/config/sqm` as `sqm.bak-<date>-<time>` on every overwrite.
- Auto-detect the WAN interface (`pppoe-wan` on a PPPoE line)
- Configure and start SQM. When `sqm-scripts` was not installed yet, there is
  no configuration of yours to protect and no question is asked. Otherwise the
  installer asks first; if you keep a configuration that uses another script,
  select `Seg_Layer_Cake.qos` yourself in LuCI.
- Warn when flow offloading is on
- Install Server Rules, the Lag Simulator and the Bootstrap Dark Blue theme
  (registered, not activated) — existing `/etc/config/serverrules` and
  `/etc/config/lagsim` are kept
- Restart required services
- Install the diagnostic tool to `/root/dscp-validate.sh` and the uninstaller
  to `/root/openwrt-custom-uninstall.sh`

### Upgrading from an earlier version

Running `sh install.sh` on a system that already has an earlier version
installed behaves as follows.

**Code files are replaced unconditionally** — this is the point of the
upgrade. The following files are overwritten without prompting:

- `Seg_Layer_Cake.qos` (SQM script)
- `sqm.js` (custom LuCI SQM view)
- `luci.dscp` (rpcd backend) and the LuCI tab pages
- LuCI menu / ACL JSON files (the 1.x "Network → DSCP" entry is removed)
- Server Rules and Lag Simulator scripts, Bootstrap Dark Blue theme files
- `dscp-validate.sh` (diagnostic tool) and the uninstaller

**Your configuration in `/etc/config/sqm` is preserved by default** — the
installer prompts you before touching it:

- **N** (keep, recommended for an update) — your settings are all unchanged.
  New options work with their default value. Nothing to select in LuCI when
  the configuration already uses `Seg_Layer_Cake.qos`.
- **Y** (overwrite) — back to the shipped defaults, with SQM enabled. When the
  replaced configuration was already ours, these values are kept: interface,
  bandwidth, link layer and overhead, priority devices and ports. Everything
  else, such as the DSCP choices, the enabled rules and the services, returns
  to its default.
- `--force` — same as **Y**, without the question.

The device, port and bulk options renamed in 2.0.0 are migrated
automatically to their new names (`priority_ip`, `priority_ip6`,
`priority_udp_ports`, `priority_tcp_ports`, `bulk_enable`, `bulk_dscp`), on
every SQM queue.

Existing UCI configurations remain fully compatible across versions —
the tier-aware dropdowns display your existing DSCP values correctly
regardless of which choice you make.

**Backup behavior** — two distinct backups protect your SQM config.

`/etc/config/sqm.orig` is written **once**, when no `.orig` exists yet. It
holds your setup from before the first install and is what the uninstaller
restores. `sqm.js.orig` is the original LuCI page of `luci-app-sqm`; it is
never overwritten with one of our pages, whatever its version, and follows
the package when an update puts a new page in place.

`/etc/config/sqm.bak-<date>-<time>` is written on **every** overwrite of the
active config, unless that exact config is already saved — as `.orig`, or as
the most recent `sqm.bak-`. Updating an install therefore keeps your
customised bandwidth, ports and priority addresses in a dated file next to
the config. These files are never removed automatically, not even by
`uninstall.sh` — delete them yourself once you no longer need them.

### After a firmware upgrade

An OpenWrt upgrade that keeps the settings keeps `/etc/config/`, but not the
files of this project nor its packages: SQM is then configured with a script
that no longer exists and does not start. Run the installer again and answer
**N**: your settings are used as they are.

---

## Post-installation steps (IMPORTANT)

After installation, configure SQM in LuCI:

1. Go to **Network → SQM QoS**
2. Configure:
   - Interface (WAN) — verify auto-detected value
   - Download / Upload bandwidth
   - Link layer adaptation / overhead
3. Go to the **DSCP Policies** tab:
   - Enter your priority device IPv4/IPv6 addresses
   - Enable and configure UDP/TCP priority, bulk, browsing
   - See the [DSCP Quick Reference](#dscp-quick-reference) section above
     for guidance on choosing values
4. Click **Save & Apply**

After installing or updating, reload LuCI: the installer makes browsers fetch
the new pages. If one still looks old, force-reload it with Ctrl+F5, or open the
developer tools (F12), tick "Disable cache" in the Network tab and reload.

⚠️ The installer cannot know the speed of your line. After a first install, SQM
runs at the **example rates, 100 Mbps down and 20 Mbps up**: your line is
limited to them until you set your own in *Basic Settings*. Overhead is not
set either.

DSCP policy logic becomes operational only when:
- SQM is enabled in *Basic Settings*
- **Seg_Layer_Cake.qos** is selected as the active SQM script

### SQM QoS tabs

After installation, **Network → SQM QoS** shows the Connections, Server
Rules, Server History, Captures and Lag Simulator tabs next to SQM. No
configuration required; the Lag Simulator stays off until you enable it.

### Validate the install

```sh
/root/dscp-validate.sh
```

Read the health check at the bottom of the report: `✓` is fine, `⚠` is worth a
look, `✗` is a problem with where to fix it.

---

## Files installed

| Component | Destination |
|-----------|-------------|
| `Seg_Layer_Cake.qos`, `Seg_Layer_Cake.version` | `/usr/lib/sqm/` |
| `sqm.config` | `/etc/config/sqm` |
| `sqm.js` (custom SQM LuCI view) | `/www/luci-static/resources/view/network/` |
| Tab pages (`connections.js`, `serverrules.js`, `history.js`, `captures.js`, `lagsim.js`) | `/www/luci-static/resources/view/dscp/` |
| `luci.dscp` (rpcd backend) | `/usr/libexec/rpcd/` |
| LuCI menu (`luci-app-sqm_dscp.json`) | `/usr/share/luci/menu.d/` |
| LuCI ACL rules (`luci-app-dscp.json`) | `/usr/share/rpcd/acl.d/` |
| Server Rules (`serverrules.sh`, init, config) | `/usr/libexec/serverrules/`, `/etc/init.d/serverrules`, `/etc/config/serverrules` |
| Lag Simulator (`lagsim`, init, hotplug, config, netem tables) | `/usr/sbin/`, `/etc/init.d/`, `/etc/hotplug.d/net/`, `/etc/config/`, `/usr/lib/tc/` |
| Bootstrap Dark Blue theme | `/www/luci-static/bootstrap-darkblue/`, `/www/luci-static/resources/menu-bootstrap-darkblue.js`, `/www/luci-static/resources/view/bootstrap-darkblue/`, `/usr/share/ucode/luci/template/themes/bootstrap-darkblue/` |
| `dscp-validate.sh` (diagnostic tool), `openwrt-custom-uninstall.sh` | `/root/` |

Created while in use: the server history in `/etc/sqm-dscp/`, captures in
`/tmp/dscp-captures/`, backups next to `/etc/config/sqm`.

---

## Uninstallation

Simply run:

```sh
sh /root/openwrt-custom-uninstall.sh
```

Installed with a version before 2.0.4? Run `sh uninstall.sh` from the
extracted archive, or install the current version first.

The uninstaller will:
1. Stop SQM and remove nftables rules cleanly
2. Restore the original `sqm.js` from backup
3. Remove `Seg_Layer_Cake.qos`
4. Restore the original `sqm.config` from backup, and start SQM again if it was
   in use before this project
5. Stop Server Rules and remove its table, script and config
6. Stop the Lag Simulator and remove its files (kept when the standalone
   `lagsim` package is installed)
7. Remove the LuCI tabs, the rpcd backend, the server history, the captures
   and the Bootstrap Dark Blue theme (LuCI goes back to Bootstrap if it was
   active), plus the empty directories the installer created
8. Remove the diagnostic tool and the uninstaller from `/root/`
9. Restart LuCI services

The installed packages and the dated backups `/etc/config/sqm.bak-*` stay.

### Uninstaller options

```sh
sh /root/openwrt-custom-uninstall.sh --dry-run      # Show what would be done without changes
sh /root/openwrt-custom-uninstall.sh --force        # No interactive confirmation
sh /root/openwrt-custom-uninstall.sh --keep-config  # Keep /etc/config/sqm, serverrules, lagsim
                                                    # and the server history as-is
```

---

## Notes

- Default qdisc opts no longer hardcode `rtt 1ms`. CAKE auto-tunes RTT
  (≈100 ms), which is correct for most home setups. If you have a very
  short LAN (e.g. a setup with sub-millisecond local paths only),
  you can re-add `rtt 1ms` to `iqdisc_opts` / `eqdisc_opts` via LuCI's
  advanced qdisc options.
- The configuration installed by this project sets CAKE to `diffserv4`, the
  mode every tier name in LuCI refers to. If you kept your own SQM
  configuration, add `diffserv4` to both advanced qdisc options (Queue
  Discipline tab): without it CAKE uses `diffserv3`, where `CS4` and the AF
  classes fall into Best Effort.
- **Flow offloading must be off** (Network → Firewall → Routing/NAT
  Offloading), software and hardware: offloaded packets skip the DSCP rules.
- **PPPoE**: select the `pppoe-wan` device in Basic Settings, not the Ethernet
  port or VLAN below it. The mark used to classify downloads is only stored on
  the device IP traffic leaves by.
- This project does not override existing firewall rules.
- nftables rules are created and removed dynamically on SQM start/stop.
- The nftables table `sqm_dscp` is fully managed by the SQM lifecycle.
- Original files are backed up as `.orig` during installation, and the
  active SQM config as `sqm.bak-<date>-<time>` on every overwrite.
- Compatible with Lua 5.1 (OpenWrt rpcd environment).
- The Flush Conntrack button reads the priority device IPs from UCI at
  page load — change the IPs in DSCP Policies and reload the page to use
  the new values.
- The diagnostic tool runs read-only operations only (nft list, tc -s,
  uci -q get) — it never modifies the system.
- Designed for users familiar with OpenWrt and SQM.

---

## License and credits

openwrt-custom is free software, released under the
[GNU General Public License v3.0 or later](LICENSE).

It builds on the work of others:

- The Connections view (`connections/view/connections.js`) and its rpcd
  backend (`connections/rpcd/luci.dscp`) are derived from
  [luci-app-qosmate](https://github.com/hudra0/luci-app-qosmate) by hudra0,
  GPL-3.0-or-later.
- The Bootstrap Dark Blue theme (`theme/darkblue/`) is a variant of the
  Bootstrap theme of [LuCI](https://github.com/openwrt/luci), Apache-2.0; the
  original copyright notices are kept in its files.
- `Seg_Layer_Cake.qos` runs inside
  [sqm-scripts](https://github.com/tohojo/sqm-scripts) (GPL-2.0) and uses its
  framework functions.
- The Lag Simulator (`lagsim/`) is GPL-2.0-or-later.
