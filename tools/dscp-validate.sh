#!/bin/sh
# =============================================================================
# DSCP / SQM / CAKE Validation Report
# =============================================================================
# Auto-detects:
#   - nftables table sqm_dscp + all rule counters
#   - WAN interface from UCI sqm config
#   - IFB ingress interface (ifb4<wan>)
#   - CAKE per-tin stats (upload + download)
#   - UCI config of the priority policies
#   - settings that keep the rules from working (wrong interface, offloading...)
#
# Usage:
#   /root/dscp-validate.sh                  # addresses and host name masked
#   /root/dscp-validate.sh | tee report.txt # same, to share for support
#   /root/dscp-validate.sh --full           # real addresses, for yourself
#   /root/dscp-validate.sh --rules          # adds the full nftables table
#
# Exit code: 0 when the health check finds no problem, else 1.
# Designed for openwrt-custom v2.0+ (Seg_Layer_Cake.qos).
# =============================================================================

# Force C locale for predictable numeric/text parsing (awk/sed/printf)
export LC_ALL=C

# Version recorded by install.sh
SLC_VERSION="$(cat /usr/lib/sqm/Seg_Layer_Cake.version 2>/dev/null)"

# Parse command-line arguments
ANONYMIZE=1
SHOW_RULES=0
for arg in "$@"; do
    case "$arg" in
        # Default since 2.0.4, still accepted
        --anonymize|-a) ANONYMIZE=1 ;;
        --full|-f)      ANONYMIZE=0 ;;
        --rules|-r)     SHOW_RULES=1 ;;
        --help|-h)
            echo "Usage: $0 [--full|-f] [--rules|-r] [--help|-h]"
            echo ""
            echo "  IP addresses, MAC addresses and the host name are masked."
            echo "  --full, -f    Show them (do not share this report publicly)"
            echo "  --rules, -r   Add the full nftables table sqm_dscp"
            echo "  --help, -h    Show this help message"
            echo ""
            echo "  Exit code: 0 when no problem is found, else 1."
            exit 0
            ;;
    esac
done

DATE_STR="$(date '+%Y-%m-%d %H:%M:%S')"
HOSTNAME_STR="$(uname -n)"
KERNEL_STR="$(uname -r)"
OPENWRT_VER="$(grep DISTRIB_DESCRIPTION /etc/openwrt_release 2>/dev/null | sed -e "s/^[^=]*=//" -e "s/^['\"]//" -e "s/['\"]$//")"

# SQM section to report on: the enabled one that runs our script, else the
# first one. `uci show` names it cfgXXXX, eth1... or @queue[0].
SEC="$(uci -q show sqm | sed -n "s/^sqm\.\(.*\)\.script='Seg_Layer_Cake.qos'$/\1/p" | while read -r _s; do
    [ "$(uci -q get "sqm.$_s.enabled")" = "1" ] && { echo "$_s"; break; }; done)"
[ -n "$SEC" ] || SEC="@queue[0]"
# opt <name> <default>: option value as the SQM script reads it
opt() { _o_v="$(uci -q get "sqm.$SEC.$1")"; echo "${_o_v:-$2}"; }

# The whole report is one function, so that its output can be masked at once
report() {
print_header() {
    echo "===================================================================="
    echo "          openwrt-custom — DSCP / SQM / CAKE VALIDATION"
    echo "===================================================================="
    echo "  Date         : $DATE_STR"
    echo "  Host         : $HOSTNAME_STR"
    echo "  Version      : v${SLC_VERSION:-unknown}"
    echo "  OpenWrt      : ${OPENWRT_VER:-unknown}"
    echo "  Kernel       : $KERNEL_STR"
    if [ "$ANONYMIZE" = "1" ]; then
        echo "  Mode         : addresses and host name masked"
    fi
    echo "===================================================================="
    echo ""
}

print_section() {
    echo ""
    echo "--- $1 ---"
}

# ----------------------------------------------------------------------------
# Section 1 — Detect WAN + IFB interfaces from UCI/kernel
# ----------------------------------------------------------------------------
detect_interfaces() {
    # Device IP traffic leaves by, as netifd sees it, else the default route
    L3_WAN="$(. /lib/functions/network.sh 2>/dev/null
        network_flush_cache 2>/dev/null
        network_find_wan _net 2>/dev/null && network_get_device _dev "$_net" 2>/dev/null && echo "$_dev")"
    [ -n "$L3_WAN" ] || L3_WAN="$(ip route 2>/dev/null | awk '
        /^default/ { for (i = 1; i < NF; i++) if ($i == "dev") { print $(i + 1); exit } }')"
    WAN_IF="$(opt interface "$L3_WAN")"
    IFB_IF="ifb4${WAN_IF}"
    if ! ip link show "$IFB_IF" >/dev/null 2>&1; then
        IFB_IF="$(ip link show 2>/dev/null | awk -F': ' '/ifb/ {print $2; exit}')"
    fi
}

print_header
detect_interfaces

# ----------------------------------------------------------------------------
print_section "1. Interfaces detected"
echo "  SQM interface  : ${WAN_IF:-(not set)}"
echo "  Internet device: ${L3_WAN:-(no default route)}"
echo "  IFB interface  : ${IFB_IF:-(not detected)}"

# ----------------------------------------------------------------------------
print_section "2. UCI SQM configuration (active)"
if uci -q show sqm >/dev/null 2>&1; then
    uci -q show sqm | grep -F "sqm.$SEC" | sed 's/^/  /'
    _nq="$(uci -q show sqm | grep -c '=queue$')"
    [ "${_nq:-0}" -gt 1 ] && echo "  ($_nq SQM queues configured, this report is about $SEC)"
else
    echo "  (UCI sqm config not available)"
fi

# ----------------------------------------------------------------------------
print_section "3. nftables table 'sqm_dscp' status"
if nft list table inet sqm_dscp >/dev/null 2>&1; then
    TABLE_OK=1
    echo "  ✓ Table sqm_dscp is LOADED"
    RULES_TOTAL="$(nft list table inet sqm_dscp | grep -c 'comment')"
    echo "  Total rules with comments: $RULES_TOTAL"
else
    echo "  ✗ Table sqm_dscp is NOT loaded"
    echo "  (the health check at the end tells why)"
    TABLE_OK=0
fi

# ----------------------------------------------------------------------------
# Helper: list rules matching a comment pattern, formatted with packets/bytes
# Usage: print_rules <pattern>
# ----------------------------------------------------------------------------
print_rules() {
    pattern="$1"
    matches="$(nft list table inet sqm_dscp 2>/dev/null | grep -E "comment.*$pattern")"
    if [ -z "$matches" ]; then
        echo "  (no rules found for pattern: $pattern)"
        return
    fi
    echo "$matches" | while IFS= read -r line; do
        cmt="$(echo "$line" | sed -n 's/.*comment "\([^"]*\)".*/\1/p')"
        pkts="$(echo "$line" | sed -n 's/.*counter packets \([0-9]*\) .*/\1/p')"
        bytes="$(echo "$line" | sed -n 's/.*counter packets [0-9]* bytes \([0-9]*\) .*/\1/p')"
        # Format bytes human-readable
        if [ -z "$bytes" ] || [ "$bytes" = "0" ]; then
            hr="0 B"
        elif [ "$bytes" -lt 1024 ]; then
            hr="${bytes} B"
        elif [ "$bytes" -lt 1048576 ]; then
            hr="$((bytes / 1024)) KB"
        elif [ "$bytes" -lt 1073741824 ]; then
            hr="$((bytes / 1048576)) MB"
        else
            hr="$((bytes / 1073741824)) GB"
        fi
        printf "  %-20s  pkts=%-12s  bytes=%-15s\n" "$cmt" "${pkts:-?}" "$hr"
    done
}

# ----------------------------------------------------------------------------
print_section "4. Priority UDP rules (priority devices → Priority UDP DSCP)"
if [ "$(opt priority_udp_enable 0)" = "1" ]; then print_rules "PrioUDP"; else echo "  (off)"; fi

# ----------------------------------------------------------------------------
print_section "5. Priority TCP rules (priority devices → Priority TCP DSCP)"
if [ "$(opt priority_tcp_enable 0)" = "1" ]; then print_rules "PrioTCP"; else echo "  (off)"; fi

# ----------------------------------------------------------------------------
print_section "6. Size tiers on priority traffic (medium / large packets)"
if [ "$(opt priority_size_tiers 0)" = "1" ]; then
    print_rules "Tier"
else
    echo "  (off — priority_size_tiers = 0)"
fi

# ----------------------------------------------------------------------------
print_section "7. Network-wide services (traffic still CS0 → service DSCP)"
SVC_ON=""
[ "$(opt svc_icmp_dscp cs0)" != "cs0" ] && SVC_ON="$SVC_ON ICMP"
for _s in dns ssh conferencing live_video voip; do
    [ "$(opt "svc_$_s" 0)" = "1" ] && SVC_ON="$SVC_ON $_s"
done
if [ -n "$SVC_ON" ]; then
    echo "  Enabled:$SVC_ON"
    print_rules "Svc"
else
    echo "  (all off)"
fi

# ----------------------------------------------------------------------------
print_section "8. Bulk TCP rules (priority devices, Bulk TCP ports → Bulk DSCP)"
if [ "$(opt bulk_enable 0)" = "1" ]; then print_rules "BulkTCP"; else echo "  (off)"; fi

# ----------------------------------------------------------------------------
print_section "9. Bulk UDP rules (priority devices, Bulk UDP ports → Bulk DSCP)"
if [ "$(opt bulk_enable 0)" = "1" ]; then print_rules "BulkUDP"; else echo "  (off)"; fi

# ----------------------------------------------------------------------------
print_section "10. Big HTTPS auto-downgrade (>1000 bytes or above the web limit → Bulk DSCP)"
if [ "$(opt bulk_enable 0)$(opt big_https_downgrade 1)" = "11" ]; then print_rules "BigHTTPS"; else echo "  (off)"; fi

# ----------------------------------------------------------------------------
print_section "11. Browsing rules (still CS0, below the web limit → Browsing DSCP)"
if [ "$(opt browsing_enable 0)" = "1" ]; then print_rules "Brows"; else echo "  (off)"; fi

# ----------------------------------------------------------------------------
print_section "12. Conntrack mark storage (DSCP→ctmark)"
print_rules "Store"

# ----------------------------------------------------------------------------
print_section "13. CAKE qdisc summary"
echo ""
# With cake_mq the root qdisc is followed by one CAKE instance per hardware
# queue, most of them idle. Print the root, then the busiest instance — the
# same one section 14 details — instead of whichever child comes first.
print_qdisc_summary() {
    dev="$1"
    direction="$2"
    echo "  >>> $direction direction (dev ${dev:-unknown}) <<<"
    if [ -z "$dev" ] || ! tc qdisc show dev "$dev" 2>/dev/null | grep -q cake; then
        echo "    (no CAKE qdisc on ${dev:-unknown})"
        return
    fi
    tc -s qdisc show dev "$dev" 2>/dev/null | awk '
        /^qdisc / { n++; head[n] = $0; child[n] = ($2 == "cake" && index($0, "parent") > 0); next }
        n && /^[[:space:]]+Sent [0-9]+ bytes [0-9]+ pkt/ {
            if (!(n in sent)) { sent[n] = $0; pk[n] = $4 + 0 }
            next
        }
        n && /^[[:space:]]+(backlog [0-9]+b [0-9]+p requeues|memory used|capacity estimate)/ {
            if (!child[n]) extra[n] = extra[n] "    " $0 "\n"
            next
        }
        END {
            if (!n) exit
            print "    " head[1]
            if (1 in sent) print "    " sent[1]
            printf "%s", extra[1]
            best = 0; cnt = 0
            for (i = 2; i <= n; i++) {
                if (!child[i]) continue
                cnt++
                if (!best || pk[i] > pk[best]) best = i
            }
            if (!best) exit
            printf "    (cake_mq: busiest of %d queues, %d pkts)\n", cnt, pk[best]
            print "    " head[best]
            if (best in sent) print "    " sent[best]
        }
    '
}
print_qdisc_summary "$WAN_IF" "UPLOAD"
echo ""
print_qdisc_summary "$IFB_IF" "DOWNLOAD"

# ----------------------------------------------------------------------------
print_section "14. CAKE per-tin latency (Voice tin = CS4, CS5, CS6, CS7, EF, VA)"
echo ""
print_tin_summary() {
    dev="$1"
    direction="$2"
    if [ -z "$dev" ] || ! tc qdisc show dev "$dev" 2>/dev/null | grep -q cake; then
        return
    fi
    echo "  >>> $direction ($dev) <<<"
    # With cake_mq, each hardware queue runs its own CAKE instance with its own
    # tin table, and most of them can be idle. Show the busiest instance
    # (highest packet count). With plain CAKE there is only one instance.
    tc -s qdisc show dev "$dev" 2>/dev/null | awk '
        /^qdisc / { n++; iscake[n] = ($2 == "cake"); rows[n] = 0; next }
        n && /^[[:space:]]+Sent [0-9]+ bytes [0-9]+ pkt/ { if (!(n in pk)) pk[n] = $4 + 0; next }
        n && iscake[n] && /Bulk  Best Effort/ { hdr[n] = $0; next }
        n && (n in hdr) && rows[n] < 11 && /^[[:space:]]+(thresh|target|interval|pk_delay|av_delay|backlog|pkts|bytes|drops|marks|max_len)[[:space:]]/ {
            tab[n] = tab[n] "    " $0 "\n"; rows[n]++; next
        }
        END {
            best = 0; cnt = 0
            for (i = 1; i <= n; i++) {
                if (iscake[i] && (i in hdr)) {
                    cnt++
                    if (!best || pk[i] > pk[best]) best = i
                }
            }
            if (!best) exit
            if (cnt > 1) printf "    (cake_mq: busiest of %d queues, %d pkts)\n", cnt, pk[best]
            print "    " hdr[best]
            printf "%s", tab[best]
        }
    '
    echo ""
}
print_tin_summary "$WAN_IF" "UPLOAD"
print_tin_summary "$IFB_IF" "DOWNLOAD"

# ----------------------------------------------------------------------------
print_section "15. Overall packet count summary"
SENT_UP="$(tc -s qdisc show dev "$WAN_IF" 2>/dev/null | awk '/Sent/ {print $2; exit}')"
SENT_DOWN="$(tc -s qdisc show dev "$IFB_IF" 2>/dev/null | awk '/Sent/ {print $2; exit}')"
DROP_UP="$(tc -s qdisc show dev "$WAN_IF" 2>/dev/null | sed -n 's/.*dropped \([0-9]*\).*/\1/p' | head -1)"
DROP_DOWN="$(tc -s qdisc show dev "$IFB_IF" 2>/dev/null | sed -n 's/.*dropped \([0-9]*\).*/\1/p' | head -1)"

# Helper to format bytes humanly
hr_bytes() {
    n="${1:-0}"
    # Guard against non-numeric input (extraction failures, partial sed matches)
    case "$n" in ''|*[!0-9]*) n=0 ;; esac
    if [ "$n" -lt 1024 ]; then echo "$n B"
    elif [ "$n" -lt 1048576 ]; then echo "$((n / 1024)) KB"
    elif [ "$n" -lt 1073741824 ]; then echo "$((n / 1048576)) MB"
    else echo "$((n / 1073741824)) GB"
    fi
}

echo "  Upload   sent: $(hr_bytes "${SENT_UP:-0}")    dropped: ${DROP_UP:-0} pkts"
echo "  Download sent: $(hr_bytes "${SENT_DOWN:-0}")  dropped: ${DROP_DOWN:-0} pkts"

# ----------------------------------------------------------------------------
print_section "16. Conntrack statistics for priority devices"
PRIO_IP4="$(opt priority_ip '')"
PRIO_IP6="$(opt priority_ip6 '')"

echo "  Priority IPv4 : ${PRIO_IP4:-(not set)}"
echo "  Priority IPv6 : ${PRIO_IP6:-(not set)}"
if ! command -v conntrack >/dev/null 2>&1; then
    echo "  (conntrack tool not installed — install the package "conntrack" to see connection counts)"
else
    # priority_ip may hold several addresses (comma or space separated)
    for _ip in $(echo "$PRIO_IP4" | tr ',' ' '); do
        CT_IP4_S="$(conntrack -L -s "$_ip" 2>/dev/null | grep -cE 'tcp|udp|icmp')"
        CT_IP4_D="$(conntrack -L -d "$_ip" 2>/dev/null | grep -cE 'tcp|udp|icmp')"
        echo "  Active conntrack entries (IPv4 src=$_ip): ${CT_IP4_S:-0}"
        echo "  Active conntrack entries (IPv4 dst=$_ip): ${CT_IP4_D:-0}"
    done
    for _ip6 in $(echo "$PRIO_IP6" | tr ',' ' '); do
        CT_IP6_S="$(conntrack -L -f ipv6 -s "$_ip6" 2>/dev/null | grep -cE 'tcp|udp|icmp')"
        CT_IP6_D="$(conntrack -L -f ipv6 -d "$_ip6" 2>/dev/null | grep -cE 'tcp|udp|icmp')"
        echo "  Active conntrack entries (IPv6 src=$_ip6): ${CT_IP6_S:-0}"
        echo "  Active conntrack entries (IPv6 dst=$_ip6): ${CT_IP6_D:-0}"
    done
fi

# ----------------------------------------------------------------------------
print_section "17. ctinfo / kernel module status"
if grep -q '^act_ctinfo ' /proc/modules 2>/dev/null; then
    echo "  act_ctinfo module    : loaded"
else
    echo "  act_ctinfo module    : not loaded (built in, or ctinfo unused)"
fi
CTINFO_ENABLE="$(opt ctinfo_enable 1)"
echo "  UCI ctinfo_enable    : $CTINFO_ENABLE (1=ON, 0=OFF)"
CTINFO_TC="$(tc filter show dev "$WAN_IF" ingress 2>/dev/null | grep -c ctinfo)"
echo "  ctinfo action on WAN ingress : ${CTINFO_TC:-0} filter(s)"

# ----------------------------------------------------------------------------
print_section "18. Server Rules (nftables table 'serverrules')"
if nft list table inet serverrules >/dev/null 2>&1; then
    SR_RANGES="$(nft list set inet serverrules blocked 2>/dev/null | sed -n '/elements/,/}/p' | tr ',' '\n' | grep -c '/')"
    echo "  Blocking active, ranges loaded: ${SR_RANGES:-0}"
    nft list chain inet serverrules prerouting 2>/dev/null \
        | sed -n 's/.*counter packets \([0-9]*\) bytes.*comment "\([^"]*\)".*/  \2: \1 pkts dropped/p'
else
    echo "  (not loaded — blocking off or Server Rules not installed)"
fi
SR_RULES="$(uci -q show serverrules 2>/dev/null | grep -c '=rule$')"
echo "  Rules in /etc/config/serverrules: ${SR_RULES:-0}"

# ----------------------------------------------------------------------------
print_section "19. Lag Simulator"
if [ -x /usr/sbin/lagsim ]; then
    /usr/sbin/lagsim status 2>/dev/null | sed 's/^/  /'
else
    echo "  (not installed)"
fi

# ----------------------------------------------------------------------------
print_section "20. Router and network"
echo "  Model                 : $(cat /tmp/sysinfo/model 2>/dev/null || echo unknown)"
echo "  CPU cores             : $(grep -c '^processor' /proc/cpuinfo 2>/dev/null)"
echo "  Packet steering       : $(uci -q get network.@globals[0].packet_steering || echo "default") (0=off, 1=on, 2=all CPUs)"
RXQ="$(ls -d "/sys/class/net/$WAN_IF/queues"/rx-* 2>/dev/null | grep -c rx-)"
echo "  RX queues on the WAN  : ${RXQ:-0}"
SW_OFF="$(uci -q get firewall.@defaults[0].flow_offloading)"
HW_OFF="$(uci -q get firewall.@defaults[0].flow_offloading_hw)"
echo "  Flow offloading       : software=${SW_OFF:-0} hardware=${HW_OFF:-0}"
V6_ROUTE="$(ip -6 route 2>/dev/null | grep -c '^default')"
if [ "${V6_ROUTE:-0}" -gt 0 ]; then echo "  IPv6 Internet access  : yes"; else echo "  IPv6 Internet access  : no default route"; fi
for _p in sqm-scripts luci-app-sqm nftables-json nftables-nojson kmod-sched-cake kmod-sched-ctinfo conntrack; do
    if command -v apk >/dev/null 2>&1; then
        _v="$(apk list -I "$_p" 2>/dev/null | awk '{print $1; exit}')"
    else
        _v="$(opkg list-installed "$_p" 2>/dev/null | awk '{print $1 "-" $3; exit}')"
    fi
    [ -n "$_v" ] && echo "  Package               : $_v"
done
# Other nftables tables that write a DSCP value: they compete with sqm_dscp
OTHER_DSCP=""
for _t in $(nft list tables 2>/dev/null | awk '{print $2 "/" $3}'); do
    [ "$_t" = "inet/sqm_dscp" ] && continue
    nft list table "${_t%%/*}" "${_t#*/}" 2>/dev/null | grep -q 'dscp set' && OTHER_DSCP="$OTHER_DSCP $_t"
done
echo "  Other DSCP tables     :${OTHER_DSCP:- none}"

# ----------------------------------------------------------------------------
print_section "21. Last SQM messages in the system log"
SQM_LOG="$(logread 2>/dev/null | grep -E 'SQM|Seg_Layer_Cake|sqm-scripts' | tail -n 15)"
if [ -n "$SQM_LOG" ]; then echo "$SQM_LOG" | sed 's/^/  /'; else echo "  (none)"; fi

# ----------------------------------------------------------------------------
if [ "$SHOW_RULES" = "1" ]; then
    print_section "22. Full nftables table sqm_dscp (--rules)"
    nft list table inet sqm_dscp 2>/dev/null | sed 's/^/  /'
fi

# ============================================================================
# Verdict. Each line states what was read, and what to do when it is wrong.
# ============================================================================
N_BAD=0; N_WARN=0
good() { echo "  ✓ $*"; }
note() { echo "  ⚠ $*"; N_WARN=$((N_WARN + 1)); }
bad()  { echo "  ✗ $*"; N_BAD=$((N_BAD + 1)); }
# Sum of the counters of the rules whose comment matches $1. One packet can
# count in two rules (local port and remote port both in the list).
hits() { nft list table inet sqm_dscp 2>/dev/null | grep -E "comment \"($1)" \
    | sed -n 's/.*counter packets \([0-9]*\) .*/\1/p' | awk '{s+=$1} END {printf "%d", s}'; }

echo ""
echo "===================================================================="
echo "  Health check"
echo ""

if [ "$(opt enabled 0)" != "1" ]; then
    bad "SQM is disabled (Basic Settings → Enable this SQM instance)"
elif [ "$(opt script '')" != "Seg_Layer_Cake.qos" ]; then
    bad "SQM uses '$(opt script none)', not Seg_Layer_Cake.qos (Queue Discipline tab)"
elif [ ! -f /usr/lib/sqm/Seg_Layer_Cake.qos ]; then
    bad "Seg_Layer_Cake.qos is missing: run the installer again (normal after a firmware upgrade)"
elif [ "$TABLE_OK" = "1" ]; then
    good "SQM runs Seg_Layer_Cake.qos and the DSCP rules are loaded"
else
    bad "The DSCP rules are not loaded: restart SQM, then read section 21"
fi
ls /etc/rc.d/S*sqm >/dev/null 2>&1 || bad "SQM does not start at boot (System → Startup → sqm → enable)"

# CAKE on both directions, in a mode with four tiers
cake_mode() { tc qdisc show dev "$1" 2>/dev/null | grep 'qdisc cake' | grep -oE 'besteffort|precedence|diffserv[348]' | head -n 1; }
for _d in "upload:$WAN_IF:$(opt upload 0)" "download:$IFB_IF:$(opt download 0)"; do
    _dir="${_d%%:*}"; _dev="${_d#*:}"; _rate="${_dev##*:}"; _dev="${_dev%:*}"
    if [ "$_rate" = "0" ]; then note "No $_dir shaping: its speed is set to 0"; continue; fi
    _mode="$(cake_mode "$_dev")"
    case "$_mode" in
        diffserv4) good "CAKE shapes the $_dir with diffserv4" ;;
        "") bad "No CAKE queue for the $_dir on ${_dev:-?}" ;;
        besteffort) bad "CAKE ignores priorities on the $_dir (besteffort): put diffserv4 in the advanced qdisc options" ;;
        *) note "CAKE uses $_mode on the $_dir: the tiers named in LuCI are those of diffserv4" ;;
    esac
done
[ "$(opt download 0)/$(opt upload 0)" = "100000/20000" ] && \
    note "Bandwidth is still the example 100/20 Mbps: set the rates of your line"

# The rules match the device IP traffic leaves by
if [ -n "$L3_WAN" ] && [ -n "$WAN_IF" ] && [ "$L3_WAN" != "$WAN_IF" ]; then
    bad "SQM is on $WAN_IF but Internet traffic leaves by $L3_WAN: select $L3_WAN in Basic Settings"
fi
if [ "${CTINFO_ENABLE}" != "1" ]; then
    bad "ctinfo is off: download traffic is not classified (DSCP Policies tab)"
elif [ "${CTINFO_TC:-0}" -gt 0 ]; then
    good "Download classification is active (ctinfo)"
elif [ "$(opt download 0)" != "0" ]; then
    bad "ctinfo is on but its filter is missing on $WAN_IF: check kmod-sched-ctinfo, then restart SQM"
fi
case "$SW_OFF$HW_OFF" in
    *1*) bad "Flow offloading is on: offloaded traffic skips the rules and CAKE (Network → Firewall)" ;;
esac
[ -n "$OTHER_DSCP" ] && note "Another table also sets DSCP:$OTHER_DSCP. Two tools marking the same traffic conflict"

# Options that need something else to have an effect
DEV_RULES=0
for _o in priority_udp_enable priority_tcp_enable bulk_enable; do [ "$(opt $_o 0)" = "1" ] && DEV_RULES=1; done
if [ "$DEV_RULES" = "1" ] && [ -z "$PRIO_IP4$PRIO_IP6" ]; then
    bad "Priority or Bulk rules are on, but no priority device is set: they match nothing"
elif [ "$DEV_RULES" = "1" ] && [ -z "$PRIO_IP6" ] && [ "${V6_ROUTE:-0}" -gt 0 ]; then
    note "IPv6 is in use and no priority IPv6 address is set: the IPv6 traffic of your devices is not prioritized"
fi
[ "$(opt priority_udp_enable 0)" = "1" ] && [ -z "$(opt priority_udp_ports '')" ] && \
    bad "Priority UDP is on without any port: it matches nothing"
if [ "$(opt priority_tcp_enable 0)" = "1" ]; then
    [ -z "$(opt priority_tcp_ports '')" ] && bad "Priority TCP is on without any port: it matches nothing"
    [ "$(opt priority_tcp_dscp cs0)" = "cs0" ] && note "Priority TCP uses CS0: this gives no priority (select AF41 for a remote desktop)"
fi
if command -v nlbwmon >/dev/null 2>&1 && ls /etc/rc.d/S*nlbwmon >/dev/null 2>&1 && [ "$(opt web_max_mb 2)" != "0" ]; then
    note "nlbwmon runs: it resets the counters read by the web connection limit and the size tiers"
fi

# What has been matched since SQM started
if [ "$TABLE_OK" = "1" ]; then
    if [ "$(opt priority_udp_enable 0)" = "1" ]; then
        _h="$(hits PrioUDP)"
        [ "$_h" -gt 0 ] && good "Priority UDP matches traffic ($_h rule hits)" || \
            note "Priority UDP has matched nothing since SQM started: run the application, then try again"
    fi
    if [ "$(opt bulk_enable 0)" = "1" ]; then
        _h="$(hits 'Bulk|BigHTTPS')"
        [ "$_h" -gt 0 ] && good "Bulk / Big HTTPS matches traffic ($_h rule hits)" || \
            note "Bulk / Big HTTPS has matched nothing since SQM started"
    fi
    if [ -n "$SVC_ON" ]; then
        _h="$(hits Svc)"
        [ "$_h" -gt 0 ] && good "Network-wide services match traffic ($_h rule hits)" || \
            note "Network-wide services have matched nothing since SQM started"
    fi
    if [ "$(opt browsing_enable 0)" = "1" ]; then
        _h="$(hits Brows)"
        [ "$_h" -gt 0 ] && good "Browsing matches traffic ($_h rule hits)" || note "Browsing has matched nothing since SQM started"
    fi
    [ "$DEV_RULES$(opt browsing_enable 0)$SVC_ON" = "00" ] && \
        note "No classification option is on: all traffic is treated the same (DSCP Policies tab)"
fi
_inv="$(echo "$SQM_LOG" | grep -c 'invalid ')"
[ "${_inv:-0}" -gt 0 ] && note "$_inv option value(s) were refused and replaced by their default: see section 21"

echo ""
echo "  Result: $N_BAD problem(s), $N_WARN point(s) to check"
echo ""
if [ "$ANONYMIZE" = "1" ]; then
    echo "  [Host name, IP and MAC addresses masked. --full shows them]"
fi
echo "  End of report. Generated $DATE_STR"
echo "===================================================================="
[ "$N_BAD" -eq 0 ]
}

# ----------------------------------------------------------------------------
# Masking, applied to the whole report. Each address keeps the same label from
# the first line to the last, so two lines about one device can be matched.
# ----------------------------------------------------------------------------
mask() {
    awk -v host="$(uname -n)" '
    function label(kind, key) {
        if (!((kind, key) in seen)) seen[kind, key] = "<" kind "-" (++count[kind]) ">"
        return seen[kind, key]
    }
    function cut(line, re, kind,    out, tok, n, t) {
        out = ""
        while (match(line, re)) {
            tok = substr(line, RSTART, RLENGTH)
            t = tok; n = gsub(/:/, ":", t)
            # two colons without "::" is a time of day, not an IPv6 address
            if (kind == "IPv6" && n < 3 && index(tok, "::") == 0)
                out = out substr(line, 1, RSTART + RLENGTH - 1)
            else
                out = out substr(line, 1, RSTART - 1) label(kind, tolower(tok))
            line = substr(line, RSTART + RLENGTH)
        }
        return out line
    }
    BEGIN {
        h = "[0-9a-fA-F][0-9a-fA-F]"
        mac = h ":" h ":" h ":" h ":" h ":" h
        v4 = "[0-9]+[.][0-9]+[.][0-9]+[.][0-9]+(/[0-9]+)?"
        v6 = "[0-9a-fA-F]*:[0-9a-fA-F]*:[0-9a-fA-F:]*(/[0-9]+)?"
        # the stock name identifies nobody, and is in many lines
        if (tolower(host) == "openwrt" || length(host) < 3) host = ""
    }
    {
        line = cut($0, mac, "MAC"); line = cut(line, v6, "IPv6"); line = cut(line, v4, "IPv4")
        if (host != "") {
            out = ""
            while ((p = index(line, host)) > 0) {
                out = out substr(line, 1, p - 1) "<host>"; line = substr(line, p + length(host))
            }
            line = out line
        }
        print line
    }
    # The verdict of the report, for the exit code
    /^  Result: / { bad = $2 }
    END { exit (bad > 0) }'
}

if [ "$ANONYMIZE" = "1" ]; then
    report | mask
else
    report
fi
