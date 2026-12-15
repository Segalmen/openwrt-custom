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
#
# Usage:
#   /root/dscp-validate.sh                     # full report (with real IPs/hostname)
#   /root/dscp-validate.sh --anonymize         # mask IPs and hostname (safe to share)
#   /root/dscp-validate.sh --anonymize | tee report.txt
#
# Output is plain text, safe to redirect to a file and share for support.
# Designed for openwrt-custom v2.0+ (Seg_Layer_Cake.qos).
# =============================================================================

# Force C locale for predictable numeric/text parsing (awk/sed/printf)
export LC_ALL=C

# Version recorded by install.sh
SLC_VERSION="$(cat /usr/lib/sqm/Seg_Layer_Cake.version 2>/dev/null)"

# Parse command-line arguments
ANONYMIZE=0
for arg in "$@"; do
    case "$arg" in
        --anonymize|-a)
            ANONYMIZE=1
            ;;
        --help|-h)
            echo "Usage: $0 [--anonymize|-a] [--help|-h]"
            echo ""
            echo "  --anonymize, -a   Mask IPs, hostname and IPv6 prefix in output"
            echo "                    (recommended when sharing the report publicly)"
            echo "  --help, -h        Show this help message"
            exit 0
            ;;
    esac
done

DATE_STR="$(date '+%Y-%m-%d %H:%M:%S')"
HOSTNAME_STR="$(uname -n)"
KERNEL_STR="$(uname -r)"
OPENWRT_VER="$(grep DISTRIB_DESCRIPTION /etc/openwrt_release 2>/dev/null | sed -e "s/^[^=]*=//" -e "s/^['\"]//" -e "s/['\"]$//")"

if [ "$ANONYMIZE" = "1" ]; then
    HOSTNAME_STR="<anonymized-host>"
fi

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
        echo "  Mode         : ANONYMIZED (safe to share publicly)"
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
    WAN_IF="$(uci -q get sqm.@queue[0].interface)"
    if [ -z "$WAN_IF" ]; then
        WAN_IF="$(ip route | awk '/^default/ {print $5; exit}')"
    fi
    IFB_IF="ifb4${WAN_IF}"
    if ! ip link show "$IFB_IF" >/dev/null 2>&1; then
        IFB_IF="$(ip link show 2>/dev/null | awk -F': ' '/ifb/ {print $2; exit}')"
    fi
}

print_header
detect_interfaces

# ----------------------------------------------------------------------------
print_section "1. Interfaces detected"
echo "  WAN interface  : ${WAN_IF:-(not detected)}"
echo "  IFB interface  : ${IFB_IF:-(not detected)}"

# ----------------------------------------------------------------------------
print_section "2. UCI SQM configuration (active)"
if uci -q show sqm >/dev/null 2>&1; then
    if [ "$ANONYMIZE" = "1" ]; then
        # Replace priority_ip values with placeholders
        uci -q show sqm | grep -E "@queue\[0\]" | sed \
            -e "s|priority_ip='[^']*'|priority_ip='<USER-IPV4>'|g" \
            -e "s|priority_ip6='[^']*'|priority_ip6='<USER-IPV6-PREFIX>'|g" \
            | sed 's/^/  /'
    else
        uci -q show sqm | grep -E "@queue\[0\]" | sed 's/^/  /'
    fi
else
    echo "  (UCI sqm config not available)"
fi

# ----------------------------------------------------------------------------
print_section "3. nftables table 'sqm_dscp' status"
if nft list table inet sqm_dscp >/dev/null 2>&1; then
    echo "  ✓ Table sqm_dscp is LOADED"
    RULES_TOTAL="$(nft list table inet sqm_dscp | grep -c 'comment')"
    echo "  Total rules with comments: $RULES_TOTAL"
else
    echo "  ✗ Table sqm_dscp is NOT loaded"
    echo "  (SQM script may not be active — check Seg_Layer_Cake.qos installation)"
    exit 1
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
print_rules "PrioUDP"

# ----------------------------------------------------------------------------
print_section "5. Priority TCP rules (priority devices → Priority TCP DSCP)"
print_rules "PrioTCP"

# ----------------------------------------------------------------------------
print_section "6. Size tiers on priority traffic (medium / large packets)"
if [ "$(uci -q get sqm.@queue[0].priority_size_tiers)" = "1" ]; then
    print_rules "Tier"
else
    echo "  (off — priority_size_tiers = 0)"
fi

# ----------------------------------------------------------------------------
print_section "7. Network-wide services (traffic still CS0 → service DSCP)"
SVC_ON=""
[ "$(uci -q get sqm.@queue[0].svc_icmp_dscp)" != "" ] && \
    [ "$(uci -q get sqm.@queue[0].svc_icmp_dscp)" != "cs0" ] && SVC_ON="$SVC_ON ICMP"
for _s in dns ssh conferencing live_video voip; do
    [ "$(uci -q get sqm.@queue[0].svc_$_s)" = "1" ] && SVC_ON="$SVC_ON $_s"
done
if [ -n "$SVC_ON" ]; then
    echo "  Enabled:$SVC_ON"
    print_rules "Svc"
else
    echo "  (all off)"
fi

# ----------------------------------------------------------------------------
print_section "8. Bulk TCP rules (priority devices, Bulk TCP ports → Bulk DSCP)"
print_rules "BulkTCP"

# ----------------------------------------------------------------------------
print_section "9. Bulk UDP rules (priority devices, Bulk UDP ports → Bulk DSCP)"
print_rules "BulkUDP"

# ----------------------------------------------------------------------------
print_section "10. Big HTTPS auto-downgrade (>1000 bytes or above the web limit → Bulk DSCP)"
print_rules "BigHTTPS"

# ----------------------------------------------------------------------------
print_section "11. Browsing rules (still CS0, below the web limit → Browsing DSCP)"
print_rules "Brows"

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
PRIO_IP4="$(uci -q get sqm.@queue[0].priority_ip)"
PRIO_IP6="$(uci -q get sqm.@queue[0].priority_ip6)"

# Display labels (anonymized or real)
if [ "$ANONYMIZE" = "1" ]; then
    PRIO_IP4_DISP="<USER-IPV4>"
    PRIO_IP6_DISP="<USER-IPV6-PREFIX>"
else
    PRIO_IP4_DISP="$PRIO_IP4"
    PRIO_IP6_DISP="$PRIO_IP6"
fi

echo "  Priority IPv4 : ${PRIO_IP4_DISP:-(not set)}"
echo "  Priority IPv6 : ${PRIO_IP6_DISP:-(not set)}"
if ! command -v conntrack >/dev/null 2>&1; then
    echo "  (conntrack tool not installed — opkg install conntrack-tools to see connection counts)"
else
    # priority_ip may hold several addresses (comma or space separated)
    _n=0
    for _ip in $(echo "$PRIO_IP4" | tr ',' ' '); do
        _n=$((_n + 1))
        if [ "$ANONYMIZE" = "1" ]; then _disp="<USER-IPV4-$_n>"; else _disp="$_ip"; fi
        CT_IP4_S="$(conntrack -L -s "$_ip" 2>/dev/null | grep -cE 'tcp|udp|icmp')"
        CT_IP4_D="$(conntrack -L -d "$_ip" 2>/dev/null | grep -cE 'tcp|udp|icmp')"
        echo "  Active conntrack entries (IPv4 src=$_disp): ${CT_IP4_S:-0}"
        echo "  Active conntrack entries (IPv4 dst=$_disp): ${CT_IP4_D:-0}"
    done
    _n=0
    for _ip6 in $(echo "$PRIO_IP6" | tr ',' ' '); do
        _n=$((_n + 1))
        if [ "$ANONYMIZE" = "1" ]; then _disp="<USER-IPV6-PREFIX-$_n>"; else _disp="$_ip6"; fi
        PRIO_IP6_PREFIX="$(echo "$_ip6" | cut -d/ -f1 | sed 's/::$/:/')"
        CT_IP6="$(conntrack -L -f ipv6 2>/dev/null | grep -E 'tcp|udp|icmp' | grep -c "$PRIO_IP6_PREFIX")"
        echo "  Active conntrack entries (IPv6 $_disp): ${CT_IP6:-0}"
    done
fi

# ----------------------------------------------------------------------------
print_section "17. ctinfo / kernel module status"
if grep -q '^act_ctinfo ' /proc/modules 2>/dev/null; then
    echo "  act_ctinfo module    : loaded"
else
    echo "  act_ctinfo module    : not loaded (built in, or ctinfo unused)"
fi
CTINFO_ENABLE="$(uci -q get sqm.@queue[0].ctinfo_enable)"
echo "  UCI ctinfo_enable    : ${CTINFO_ENABLE:-0} (1=ON, 0=OFF)"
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
echo ""
echo "===================================================================="
echo "  Quick health check :"
echo ""
PRIO_PKTS="$(nft list table inet sqm_dscp 2>/dev/null | grep -E 'PrioUDPup4|PrioUDPdwn4' | sed -n 's/.*counter packets \([0-9]*\) .*/\1/p' | awk '{s+=$1} END {print s}')"
# Bulk and Big HTTPS share one verdict: with the shipped Bulk ports (80,8080)
# most deprioritized traffic is matched by Big HTTPS on 443, not by BulkTCP.
BULK_PKTS="$(nft list table inet sqm_dscp 2>/dev/null | grep -E 'BulkTCP|BigHTTPS' | sed -n 's/.*counter packets \([0-9]*\) .*/\1/p' | awk '{s+=$1} END {print s}')"

[ "${PRIO_PKTS:-0}" -gt 0 ] 2>/dev/null \
    && echo "  ✓ Priority UDP IPv4 has matched ${PRIO_PKTS} packets" \
    || echo "  ⚠ No Priority UDP IPv4 traffic seen yet (run the application you configured the ports for)"

[ "${BULK_PKTS:-0}" -gt 0 ] 2>/dev/null \
    && echo "  ✓ Bulk / Big HTTPS has matched ${BULK_PKTS} packets (deprioritization active)" \
    || echo "  ⚠ No Bulk or Big HTTPS traffic seen yet"

echo ""
if [ "$ANONYMIZE" = "1" ]; then
    echo "  [ANONYMIZED MODE — IPs and hostname masked for safe public sharing]"
fi
echo "  End of report. Generated $DATE_STR"
echo "===================================================================="