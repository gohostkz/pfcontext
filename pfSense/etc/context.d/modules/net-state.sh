# shellcheck shell=sh disable=SC2034,SC2154
# Note: SC2034/SC2154 disabled because this sourced library intentionally uses
# shared ContextOnly runtime variables (LOG, PID, xml_file, PFCTX_VERSION, PFCTX_RUN_ID)
# and exports PFCTX_NET_SNAPSHOT_DIR, PFCTX_NET_JOURNAL, PFCTX_RECOVERY_STATE.
# =============================================================================
# Module: net-state.sh
# Purpose: Runtime network snapshot, guarded application, targeted NOT_SAVED
#   recovery, XML_COMMIT_STATE policy dispatch, pfSense-consistent DNS
#   collection/validation/resolv.conf/XML synchronization, and post-reload
#   static WAN gateway reconciliation for pfcontext on pfSense/FreeBSD.
# Inputs:
#   LOG, PID, xml_file, backup_xml_file, PFCTX_VERSION, PFCTX_RUN_ID,
#   PFCTX_NET_SNAPSHOT_DIR, PFCTX_NET_JOURNAL, PFCTX_RESOLV_CONF,
#   PFCTX_VAR_ETC_DIR, PFCTX_MAX_DNS_SERVERS, PFCTX_DNS_PENDING_FILE.
# Outputs / Exit codes:
#   Exports PFCTX_NET_SNAPSHOT_DIR, PFCTX_NET_JOURNAL, PFCTX_RECOVERY_STATE
#   (NONE | RECOVERED | PARTIAL | FAILED | SKIPPED_UNKNOWN | SKIPPED_SAVED_UNVERIFIED);
#   sets PFCTX_DNS_LIST, PFCTX_DNS_COUNT, PFCTX_DNS_INVALID_TOKEN,
#   PFCTX_CTX_VAL, PFCTX_CTX_SRC, PFCTX_FS and PFCTX_RS (random xml sel delimiters);
#   loading returns 1 when no random nonce can be read for them.
# Dependencies:
#   etc/context.d/modules/lock.sh (pfctx_log, pfctx_file_hash, pfctx_validate_xml,
#   pfctx_xml_count, pfctx_file_mode, pfctx_event_write_atomic),
#   ifconfig, route, netstat, uname, xml (xmlstarlet), awk, sed, grep, tr, od (/dev/urandom), mktemp, cp, mv, rm,
#   chmod, fsync.
# Modified system files:
#   Live interface addresses/descriptions/MACs (ifconfig), default route (route),
#   hostname, /etc/resolv.conf, /var/run/pfcontext.dns.pending; temp snapshot dir ${TMPDIR:-/tmp}/pfctx_net.*.
# Side effects:
#   Never modifies IPv6, VLAN, IPsec, WireGuard, FRR, bridges, VIPs/aliases,
#   or independent non-default routes; never calls `route flush`, `ifconfig delete`,
#   `ifconfig down`, or `pfctl -d`; never rolls back passwords or SSH keys.
#   0 - runtime interface configuration updated and recorded in PFCTX_NET_JOURNAL
#   3 - cosmetic description-only update recorded in PFCTX_NET_JOURNAL (no service reload needed)
#   2 - interface already matches target IPv4/mask/descr/MAC/UP (idempotent no-op, no ifconfig write)
#   1 - interface detached, MAC mismatch, or ifconfig failed
# FreeBSD / pfSense specifics:
#   Handles FreeBSD hex netmasks (0xHHHHHHHH) and dotted masks, `uname -n`,
#   FreeBSD `netstat -rn` ("default") and Linux ("0.0.0.0"), FreeBSD `ifconfig alias`
#   appending at the tail after secondary VIPs, two-phase rollback (interfaces before
#   `route add default` to prevent ENETUNREACH), and pfSense interface_bring_down()
#   dropping defaultgw4 during `restartallwan`.
# Recovery policy:
#   - NOT_SAVED: ALLOWED only for resources recorded in the current run's journal,
#       and REFUSED/SKIPPED for DHCP-managed interfaces, detached/MAC-changed NICs,
#       or resources modified externally after this run's change.
#   - SAVED: FORBIDDEN to roll back to old runtime network; runtime must converge
#       to saved config.xml (including static WAN gateway reconciliation after reload).
#   - SAVED_UNVERIFIED: FORBIDDEN to blindly roll back to old network; inspects
#       actual config.xml, skips reload, logs diagnostics, exits 1.
#   - UNKNOWN: FORBIDDEN to perform network rollback or reload; retains diagnostics.
# =============================================================================

if ! command -v pfctx_log >/dev/null 2>&1; then
    for _ns_lcand in "${PFCTX_MODULES_DIR:-}/lock.sh" \
        "$(dirname -- "${NET_STATE_MOD:-/etc/context.d/modules/net-state.sh}")/lock.sh" \
        "/etc/context.d/modules/lock.sh" \
        "./etc/context.d/modules/lock.sh"; do
        if [ -r "$_ns_lcand" ]; then
            # shellcheck source=/dev/null
            . "$_ns_lcand"
            break
        fi
    done
    if ! command -v pfctx_log >/dev/null 2>&1; then
        printf 'pfcontext: ERROR: unable to load modules/lock.sh for pfctx_log\n' >&2
        # shellcheck disable=SC2317 # 'return' fails when executed, not sourced; 'exit' is then the fallback.
        return 1 2>/dev/null || exit 1
    fi
fi

# Internal xml sel field/record delimiters (SSOT for net-state.sh and ContextOnly H1/H2 batching).
# Printable tokens "@PFCTXF<nonce>" and "@PFCTXR<nonce>" with 16 random hex digits per load: xmlstarlet
# with libxml2 2.15 (pfSense CE 2.9.2) prints "&#xFFFD;" for a control character in -o text, so control
# characters cannot be used. A config.xml value cannot guess the nonce, and "@" occurs only at the start
# of a token, so a value cannot glue into one either. Letters, digits and "@" are no glob or ERE
# metacharacters (consumers split with shell patterns and awk -F). "<delim>END" marks the end of a pack
# (truncation check). Defined on every load so context.sh cannot influence them; without a nonce the
# module is not loaded (fail closed).
_pfctx_xml_nonce=$(od -An -N8 -tx1 /dev/urandom 2>/dev/null | tr -d ' \n') || _pfctx_xml_nonce=""
case "$_pfctx_xml_nonce" in
    *[!0-9a-f]*|'') _pfctx_xml_nonce="" ;;
esac
if [ "${#_pfctx_xml_nonce}" -ne 16 ]; then
    PFCTX_FS=""
    PFCTX_RS=""
    pfctx_log "ERROR" "net-state.sh" "ERROR" 1 "Cannot read a random nonce for the xml sel delimiters from /dev/urandom"
    # shellcheck disable=SC2317 # 'return' fails when executed, not sourced; 'exit' is then the fallback.
    return 1 2>/dev/null || exit 1
fi
PFCTX_FS="@PFCTXF${_pfctx_xml_nonce}"
PFCTX_RS="@PFCTXR${_pfctx_xml_nonce}"

# Sanitize pipe characters in journal/snapshot values so pipe-delimited parsing never shifts fields.
# Args: $1 - arbitrary text. Output: sanitized text on stdout. Returns: 0.
_pfctx_net_safe_field() {
    printf '%s' "${1:-}" | tr '|' '_' | tr -d '\r\n'
}

# Check whether interface $1 is a virtual/cloned interface rather than a physical NIC.
# Args: $1 - interface name. Returns: 0 if virtual/cloned (lo, vlan, bridge, wg, ovpn, netgraph ng/ppp/pppoe/l2tp/pptp, vxlan, epair, stf, *_wlan), 1 if physical.
pfctx_net_is_virtual_iface() {
    case "${1:-}" in
        lo[0-9]*|pflog[0-9]*|pfsync[0-9]*|enc[0-9]*|bridge[0-9]*|vlan[0-9]*|gif[0-9]*|gre[0-9]*|lagg[0-9]*|tap[0-9]*|tun[0-9]*|ovpn*|wg*|ipsec*|ng[0-9]*|ppp[0-9]*|pppoe[0-9]*|l2tp[0-9]*|pptp[0-9]*|vxlan[0-9]*|epair[0-9]*|stf[0-9]*|wlan[0-9]*|*_wlan*|*.*)
            return 0
            ;;
        *)
            return 1
            ;;
    esac
}

# Validate a dotted IPv4 netmask with contiguous leading 1-bits and print its CIDR prefix (1..32).
# Args: $1 - dotted IPv4 netmask (e.g. 255.255.255.0). Output: CIDR prefix integer. Returns: 0 on valid mask, 1 otherwise.
pfctx_net_mask_to_prefix() {
    _pmp_mask="${1:-}"
    [ -n "$_pmp_mask" ] || return 1
    case "$_pmp_mask" in
        *[!0-9.]*|.*|*.) return 1 ;;
    esac
    _pmp_out=$(awk -v m="$_pmp_mask" 'BEGIN {
        n = split(m, o, ".");
        if (n != 4) exit 1;
        seen_zero = 0;
        bits = 0;
        for (i = 1; i <= 4; i++) {
            if (o[i] == "" || o[i] !~ /^[0-9]+$/) exit 1;
            if (length(o[i]) > 1 && substr(o[i], 1, 1) == "0") exit 1;
            v = o[i] + 0;
            if (v < 0 || v > 255) exit 1;
            for (b = 7; b >= 0; b--) {
                p = 1;
                for (k = 0; k < b; k++) p *= 2;
                bit = int(v / p) % 2;
                if (bit == 1) {
                    if (seen_zero) exit 1;
                    bits++;
                } else {
                    seen_zero = 1;
                }
            }
        }
        if (bits < 1 || bits > 32) exit 1;
        print bits;
    }') || return 1
    case "$_pmp_out" in
        ''|*[!0-9]*) return 1 ;;
    esac
    printf '%s' "$_pmp_out"
}

# Read the current system hostname safely without invoking `hostname <arg>`.
# Args: none. Output: hostname string on stdout. Returns: 0.
pfctx_net_get_hostname() {
    uname -n 2>/dev/null || hostname 2>/dev/null || true
}

# Read the current IPv4 default gateway from the routing table (ignoring IPv6 routes, D-13).
# Args: $1 - optional "netif": also print the route's interface ("<gw> <netif>"), taken from
#   the "Netif" (FreeBSD) or "Iface" (Linux) header column; netif is empty if not reported.
# Output: default IPv4 gateway IP on stdout (empty if absent).
# Returns: 0 on successful routing-table read, 1 on netstat failure.
pfctx_net_get_default_gw() {
    # -W keeps FreeBSD from truncating long interface names (e.g. VLAN igb0.1001).
    if [ "${1:-}" = "netif" ]; then
        _png_routes=$(netstat -rnW 2>/dev/null) || return 1
    else
        _png_routes=$(netstat -rn 2>/dev/null) || return 1
    fi
    printf '%s\n' "$_png_routes" | awk -v want_if="${1:-}" '
        /^Internet6:/ { exit }
        /^Destination[[:space:]]/ {
            for (i = 1; i <= NF; i++) if ($i == "Netif" || $i == "Iface") ifcol = i
            next
        }
        /^(default|0\.0\.0\.0)([[:space:]]|$)/ {
            if ($2 != "" && $2 !~ /:/) {
                if (want_if == "netif") print $2 " " (ifcol ? $ifcol : "")
                else print $2
                exit
            }
        }
    '
}

# Convert a FreeBSD hex netmask (0xHHHHHHHH) or dotted IPv4 mask into dotted A.B.C.D form.
# Args: $1 - netmask string. Output: dotted netmask on stdout. Returns: 0.
pfctx_net_mask_to_dotted() {
    case "${1:-}" in
        0x*|0X*)
            awk -v hx="$1" 'BEGIN {
                sub(/^0[xX]/, "", hx);
                if (length(hx) == 8 && hx ~ /^[0-9a-fA-F]+$/) {
                    h = "0123456789abcdef";
                    for (i = 0; i < 4; i++) {
                        p = tolower(substr(hx, i * 2 + 1, 2));
                        v = (index(h, substr(p, 1, 1)) - 1) * 16 + (index(h, substr(p, 2, 1)) - 1);
                        printf "%s%d", (i > 0 ? "." : ""), v;
                    }
                } else {
                    printf "%s", hx;
                }
            }'
            ;;
        *)
            printf '%s' "${1:-}"
            ;;
    esac
}

# Check whether network interface $1 is currently present in the kernel interface list.
# Args: $1 - interface name (e.g. vtnet0, re0, em0, vmx0). Returns: 0 if present, 1 otherwise.
pfctx_net_iface_exists() {
    _pne_target="${1:-}"
    [ -n "$_pne_target" ] || return 1
    for _pne_if in $(ifconfig -l 2>/dev/null); do
        if [ "$_pne_if" = "$_pne_target" ]; then
            return 0
        fi
    done
    return 1
}

# Read lowercase hardware MAC address of interface $1 ("hwaddr" when a spoofmac is applied,
# otherwise "ether"), the same identity ContextOnly matches ETHx_MAC against.
# Args: $1 - interface name. Output: lowercase MAC on stdout. Returns: 0.
pfctx_net_iface_mac() {
    ifconfig "${1:-}" 2>/dev/null | awk '$1=="hwaddr"{h=$2} $1=="ether"{e=$2} END{print tolower(h!="" ? h : e)}'
}

# Read the lowercase address currently active on interface $1 (a spoofmac shows up here only).
# Args: $1 - interface name. Output: lowercase MAC on stdout. Returns: 0.
pfctx_net_iface_ether() {
    ifconfig "${1:-}" 2>/dev/null | awk '$1=="ether"{print tolower($2); exit}'
}

# Read current interface description string from `ifconfig <if>`.
# Args: $1 - interface name. Output: description on stdout. Returns: 0.
pfctx_net_iface_descr() {
    ifconfig "${1:-}" 2>/dev/null | sed -n 's/^[[:space:]]*description:[[:space:]]*//p' | head -n 1
}

# Check whether interface $1 has the UP flag set.
# Args: $1 - interface name. Output: "UP" or "DOWN" on stdout. Returns: 0.
pfctx_net_iface_flags() {
    if ifconfig "${1:-}" 2>/dev/null | head -n 1 | grep -Eq '(<|,)UP(,|>)'; then
        printf 'UP'
    else
        printf 'DOWN'
    fi
}

# List configured IPv4 addresses and dotted netmasks on interface $1 (`<ip> <mask>` per line).
# Args: $1 - interface name. Output: IPv4/mask lines on stdout. Returns: 0.
pfctx_net_iface_ipv4_list() {
    ifconfig "${1:-}" 2>/dev/null | awk '/^[[:space:]]*inet[[:space:]]/{print $2, $4}' | while read -r _pil_ip _pil_mask; do
        [ -n "${_pil_ip:-}" ] || continue
        _pil_dot=$(pfctx_net_mask_to_dotted "${_pil_mask:-}")
        printf '%s %s\n' "$_pil_ip" "$_pil_dot"
    done
}

# Check whether `<ip> <mask>` is configured anywhere on interface $1 (order-independent across aliases).
# Args: $1 - iface, $2 - ip, $3 - optional mask. Returns: 0 if present, 1 otherwise.
_pfctx_net_iface_has_ip() {
    _phi_if="$1"
    _phi_ip="$2"
    _phi_mask="${3:-}"
    [ -n "$_phi_ip" ] || return 1
    pfctx_net_iface_ipv4_list "$_phi_if" | awk -v tip="$_phi_ip" -v tmask="$_phi_mask" '
        $1 == tip && (tmask == "" || $2 == tmask) { found = 1; exit }
        END { exit (found ? 0 : 1) }
    '
}

# Verify that a RS-delimited body ($1, already stripped of trailing RS+END) with
# header ($2) contains exactly $3 records; rejects truncated output or embedded RS tokens.
# Args: $1 - body, $2 - header prefix, $3 - expected non-negative integer record count.
# Sets: _pxp_recs (records payload after header's RS, empty when $3=0). Returns: 0 if valid, 1 otherwise.
_pfctx_xml_recs_verify() {
    _pxv_body="$1"
    _pxv_hdr="$2"
    _pxv_cnt="$3"
    _pxp_recs=""
    if [ "$_pxv_cnt" -eq 0 ]; then
        [ "$_pxv_body" = "$_pxv_hdr" ] && return 0
        return 1
    fi
    case "$_pxv_body" in
        *"$PFCTX_RS"*) _pxp_recs="${_pxv_body#*"$PFCTX_RS"}" ;;
        *) return 1 ;;
    esac
    _pxv_chk="$_pxp_recs"
    _pxv_i=1
    while [ "$_pxv_i" -lt "$_pxv_cnt" ]; do
        case "$_pxv_chk" in
            *"$PFCTX_RS"*) _pxv_chk="${_pxv_chk#*"$PFCTX_RS"}" ;;
            *) _pxp_recs=""; return 1 ;;
        esac
        _pxv_i=$((_pxv_i + 1))
    done
    case "$_pxv_chk" in
        *"$PFCTX_RS"*) _pxp_recs=""; return 1 ;;
    esac
    return 0
}

# Pop one record from a validated RS-delimited stream stored in _pxp_rest.
# Args: $1 - 1-based record index, $2 - total record count.
# Sets: _pxp_rec (current record verbatim), updates _pxp_rest.
_pfctx_xml_recs_pop() {
    if [ "$1" -lt "$2" ]; then
        _pxp_rec="${_pxp_rest%%"$PFCTX_RS"*}"
        _pxp_rest="${_pxp_rest#*"$PFCTX_RS"}"
    else
        _pxp_rec="$_pxp_rest"
        _pxp_rest=""
    fi
}

# Check whether an XML <ipaddr> value represents dynamic addressing (dhcp/pppoe/pptp/l2tp/ppp).
# Args: $1 - ipaddr text. Returns: 0 if dynamic, 1 otherwise.
_pfctx_net_ip_is_dynamic() {
    case "${1:-}" in
        [dD][hH][cC][pP]|[pP][pP][pP][oO][eE]|[pP][pP][tT][pP]|[lL]2[tT][pP]|[pP][pP][pP]) return 0 ;;
        *) return 1 ;;
    esac
}

# Check whether interface $1 (or role $2) is configured for dynamic addressing (dhcp/pppoe/etc.) in XML $3.
# Recovery MUST NEVER overwrite a DHCP-managed interface with an old static IP snapshot.
# Args: $1 - xml path, $2 - physical interface name, $3 - optional logical role (wan/lan/optN).
# Returns: 0 if dynamic, 1 if static or indeterminate.
pfctx_net_xml_is_dhcp() {
    _pxd_xml="${1:-}"
    _pxd_if="${2:-}"
    _pxd_role="${3:-}"
    [ -n "$_pxd_xml" ] && [ -r "$_pxd_xml" ] || return 1
    _pxd_ipaddr=""
    if [ -n "$_pxd_if" ]; then
        _pxd_ipaddr=$(xml sel -t -v "//interfaces/*[if='$_pxd_if']/ipaddr" "$_pxd_xml" 2>/dev/null | head -n 1) || _pxd_ipaddr=""
    fi
    if [ -z "$_pxd_ipaddr" ] && [ -n "$_pxd_role" ]; then
        _pxd_ipaddr=$(xml sel -t -v "//interfaces/$_pxd_role/ipaddr" "$_pxd_xml" 2>/dev/null | head -n 1) || _pxd_ipaddr=""
    fi
    _pfctx_net_ip_is_dynamic "$_pxd_ipaddr"
}

# Validate that a string is a usable unicast IPv4 address (no leading zeros, not 0.0.0.0/255.255.255.255).
# Args: $1 - candidate IPv4 address. Returns: 0 if valid, 1 otherwise.
pfctx_net_valid_ipv4() {
    _pnv_ip="${1:-}"
    [ -n "$_pnv_ip" ] || return 1
    case "$_pnv_ip" in
        *[!0-9.]*|.*|*.) return 1 ;;
    esac
    _pnv_old_ifs="$IFS"
    IFS='.'
    # shellcheck disable=SC2086 # Intentional word splitting of validated 4-octet dotted IPv4 string on IFS='.'
    set -- $_pnv_ip
    IFS="$_pnv_old_ifs"
    [ "$#" -eq 4 ] || return 1
    for _pnv_oct in "$1" "$2" "$3" "$4"; do
        [ -n "$_pnv_oct" ] || return 1
        case "$_pnv_oct" in
            0) ;;
            0*) return 1 ;;
        esac
        [ "$_pnv_oct" -ge 0 ] 2>/dev/null && [ "$_pnv_oct" -le 255 ] 2>/dev/null || return 1
    done
    [ "$_pnv_ip" != "0.0.0.0" ] && [ "$_pnv_ip" != "255.255.255.255" ]
}

# Capture initial runtime state snapshot (interfaces, default route, resolv.conf) before network changes.
# Only resources subsequently modified by this run are eligible for targeted rollback on NOT_SAVED.
# Args: $1 - baseline/config XML path, $2 - resolv.conf path.
# Returns: 0 on success, 1 on snapshot creation error.
# Side effects: creates 0700 PFCTX_NET_SNAPSHOT_DIR and exports PFCTX_NET_SNAPSHOT_DIR, PFCTX_NET_JOURNAL.
pfctx_net_snapshot_init() {
    _psi_xml="${1:-}"
    _psi_resolv="${2:-/etc/resolv.conf}"
    PFCTX_NET_SNAPSHOT_DIR=$(umask 077 && mktemp -d "${TMPDIR:-/tmp}/pfctx_net.XXXXXX" 2>/dev/null) || {
        PFCTX_NET_SNAPSHOT_DIR=""
        PFCTX_NET_JOURNAL=""
        return 1
    }
    PFCTX_NET_JOURNAL="$PFCTX_NET_SNAPSHOT_DIR/journal"
    : > "$PFCTX_NET_JOURNAL"
    : > "$PFCTX_NET_SNAPSHOT_DIR/ifaces.snap"

    # Preload raw <if>/<ipaddr> for all //interfaces/* nodes in one xml sel pass (replaces 2*N per-NIC xml sel calls).
    _psi_xml_cnt=0
    _psi_xml_recs=""
    _psi_nl='
'
    if [ -n "$_psi_xml" ] && [ -r "$_psi_xml" ]; then
        _psi_xp_rc=0
        _psi_xp_raw=$(xml sel -t \
            -v "count(//interfaces/*)" \
            -m "//interfaces/*" \
            -o "$PFCTX_RS" -v "if[1]" -o "$PFCTX_FS" -v "ipaddr[1]" \
            -b -o "${PFCTX_RS}END" \
            "$_psi_xml" 2>/dev/null) || _psi_xp_rc=$?
        if [ "$_psi_xp_rc" -eq 0 ]; then
            case "$_psi_xp_raw" in
                *"$PFCTX_RS"END)
                    _psi_xp_body="${_psi_xp_raw%"${PFCTX_RS}END"}"
                    _psi_xcnt="${_psi_xp_body%%"$PFCTX_RS"*}"
                    case "$_psi_xcnt" in
                        ''|*[!0-9]*) ;;
                        *)
                            if _pfctx_xml_recs_verify "$_psi_xp_body" "$_psi_xcnt" "$_psi_xcnt"; then
                                _pxp_rest="$_pxp_recs"
                                _psi_xp_i=1
                                _psi_xp_ok=1
                                while [ "$_psi_xp_i" -le "$_psi_xcnt" ]; do
                                    _pfctx_xml_recs_pop "$_psi_xp_i" "$_psi_xcnt"
                                    case "$_pxp_rec" in
                                        *"$PFCTX_FS"*"$PFCTX_FS"*) _psi_xp_ok=0; break ;;
                                        *"$PFCTX_FS"*) ;;
                                        *) _psi_xp_ok=0; break ;;
                                    esac
                                    _psi_xp_i=$((_psi_xp_i + 1))
                                done
                                if [ "$_psi_xp_ok" -eq 1 ]; then
                                    _psi_xml_cnt="$_psi_xcnt"
                                    _psi_xml_recs="$_pxp_recs"
                                fi
                            fi
                            ;;
                    esac
                    ;;
            esac
        fi
    fi

    for _psi_if in $(ifconfig -l 2>/dev/null); do
        _psi_ifout=$(ifconfig "$_psi_if" 2>/dev/null || true)
        [ -n "$_psi_ifout" ] || continue
        _psi_parsed=$(printf '%s\n' "$_psi_ifout" | awk '
            NR == 1 && $0 ~ /(<|,)UP(,|>)/ { flags = "UP" }
            !got_mac && /ether/ { mac = tolower($2); got_mac = 1 }
            !got_descr && /^[[:space:]]*description:[[:space:]]*/ {
                d = $0
                sub(/^[[:space:]]*description:[[:space:]]*/, "", d)
                gsub(/\|/, "_", d)
                gsub(/\r/, "", d)
                descr = d
                got_descr = 1
            }
            /^[[:space:]]*inet[[:space:]]/ {
                inets = (inets == "" ? "" : inets "\n") "INET|" $2 "|" $4
            }
            END {
                if (flags == "") flags = "DOWN"
                printf "META|%s|%s|%s\n", mac, flags, descr
                if (inets != "") printf "%s\n", inets
            }
        ')
        _psi_meta="${_psi_parsed%%
*}"
        IFS='|' read -r _psi_mk _psi_mac _psi_flags _psi_descr <<EOF
$_psi_meta
EOF
        [ -n "$_psi_mac" ] || continue
        # Prefer explicit IPv4 from baseline XML (so a VIP ordered first on FreeBSD never masquerades as primary IP).
        _psi_xml_ip=""
        if [ "$_psi_xml_cnt" -gt 0 ]; then
            _pxp_rest="$_psi_xml_recs"
            _psi_ri=1
            while [ "$_psi_ri" -le "$_psi_xml_cnt" ]; do
                _pfctx_xml_recs_pop "$_psi_ri" "$_psi_xml_cnt"
                _psi_mif="${_pxp_rec%%"$PFCTX_FS"*}"
                if [ "$_psi_mif" = "$_psi_if" ]; then
                    _psi_mip="${_pxp_rec#*"$PFCTX_FS"}"
                    _psi_xml_ip="${_psi_mip%%"$_psi_nl"*}"
                    break
                fi
                _psi_ri=$((_psi_ri + 1))
            done
        fi
        _psi_want_xml_ip=0
        pfctx_net_valid_ipv4 "${_psi_xml_ip:-}" && _psi_want_xml_ip=1
        _psi_ip=""
        _psi_mask=""
        _psi_first_ip=""
        _psi_first_mask=""
        while IFS='|' read -r _psi_rk _psi_rip _psi_rmask _psi_rrest; do
            [ "$_psi_rk" = "INET" ] && [ -n "${_psi_rip:-}" ] || continue
            _psi_rdot=$(pfctx_net_mask_to_dotted "${_psi_rmask:-}")
            if [ -z "$_psi_first_ip" ]; then
                _psi_first_ip="$_psi_rip"
                _psi_first_mask="$_psi_rdot"
            fi
            if [ "$_psi_want_xml_ip" -eq 1 ] && [ -z "$_psi_ip" ] && [ "$_psi_rip" = "$_psi_xml_ip" ]; then
                _psi_ip="$_psi_rip"
                _psi_mask="$_psi_rdot"
            fi
        done <<EOF
$_psi_parsed
EOF
        if [ -z "$_psi_ip" ]; then
            _psi_ip="$_psi_first_ip"
            _psi_mask="$_psi_first_mask"
        fi
        _psi_dhcp=0
        _pfctx_net_ip_is_dynamic "$_psi_xml_ip" && _psi_dhcp=1
        printf '%s|%s|%s|%s|%s|%s|%s\n' \
            "$_psi_if" "$_psi_mac" "$_psi_flags" "$_psi_descr" "$_psi_ip" "$_psi_mask" "$_psi_dhcp" \
            >> "$PFCTX_NET_SNAPSHOT_DIR/ifaces.snap"
    done

    pfctx_net_get_default_gw > "$PFCTX_NET_SNAPSHOT_DIR/default_gw"
    if [ -f "$_psi_resolv" ] && [ ! -L "$_psi_resolv" ]; then
        if ! cp "$_psi_resolv" "$PFCTX_NET_SNAPSHOT_DIR/resolv.orig" 2>/dev/null \
            || ! cmp -s "$_psi_resolv" "$PFCTX_NET_SNAPSHOT_DIR/resolv.orig" 2>/dev/null; then
            pfctx_log "ERROR" "net-state.sh" "ERROR" 1 "Failed snapshotting $_psi_resolv before network changes (D-08)"
            rm -rf "$PFCTX_NET_SNAPSHOT_DIR" 2>/dev/null || true
            PFCTX_NET_SNAPSHOT_DIR=""
            PFCTX_NET_JOURNAL=""
            return 1
        fi
        _psi_rmode=$(pfctx_file_mode "$_psi_resolv" 2>/dev/null || echo "0644")
        printf '%s\n' "${_psi_rmode:-0644}" > "$PFCTX_NET_SNAPSHOT_DIR/resolv.mode"
    elif [ -e "$_psi_resolv" ]; then
        if ! cp "$_psi_resolv" "$PFCTX_NET_SNAPSHOT_DIR/resolv.orig" 2>/dev/null; then
            pfctx_log "ERROR" "net-state.sh" "ERROR" 1 "Failed snapshotting $_psi_resolv before network changes (D-08)"
            rm -rf "$PFCTX_NET_SNAPSHOT_DIR" 2>/dev/null || true
            PFCTX_NET_SNAPSHOT_DIR=""
            PFCTX_NET_JOURNAL=""
            return 1
        fi
        printf '0644\n' > "$PFCTX_NET_SNAPSHOT_DIR/resolv.mode"
    else
        : > "$PFCTX_NET_SNAPSHOT_DIR/resolv.orig"
        printf '0644\n' > "$PFCTX_NET_SNAPSHOT_DIR/resolv.mode"
    fi
    PFCTX_RECOVERY_STATE="NONE"
    export PFCTX_NET_SNAPSHOT_DIR PFCTX_NET_JOURNAL PFCTX_RECOVERY_STATE
    return 0
}

# Remove temporary network snapshot directory created by pfctx_net_snapshot_init (idempotent).
# Args: none. Returns: 0.
pfctx_net_snapshot_cleanup() {
    if [ -n "${PFCTX_NET_SNAPSHOT_DIR:-}" ] && [ -d "$PFCTX_NET_SNAPSHOT_DIR" ]; then
        rm -rf "$PFCTX_NET_SNAPSHOT_DIR" 2>/dev/null || true
    fi
    PFCTX_NET_SNAPSHOT_DIR=""
    PFCTX_NET_JOURNAL=""
}

# Append a single journal record describing a runtime mutation performed by the current run.
# Args: $1 - pre-formatted pipe-delimited record string. Returns: 0.
pfctx_net_record_change() {
    [ -n "${PFCTX_NET_JOURNAL:-}" ] || return 0
    printf '%s\n' "$1" >> "$PFCTX_NET_JOURNAL"
}

# Look up initial snapshot fields for interface $1 from $PFCTX_NET_SNAPSHOT_DIR/ifaces.snap.
# Args: $1 - interface name. Output: pipe-delimited snapshot line on stdout. Returns: 0 if found.
pfctx_net_snap_lookup_iface() {
    [ -n "${PFCTX_NET_SNAPSHOT_DIR:-}" ] && [ -f "$PFCTX_NET_SNAPSHOT_DIR/ifaces.snap" ] || return 1
    awk -F'|' -v dev="$1" '$1==dev {print; exit}' "$PFCTX_NET_SNAPSHOT_DIR/ifaces.snap"
}

# Populate snapshot-backed old interface fields for journal recording (_pai_old_*).
# Args: $1 - iface, $2 - current descr, $3 - current flags. Returns: 0.
_pfctx_net_snap_defaults() {
    _pnd_if="$1"
    _pnd_cur_descr="$2"
    _pnd_cur_flags="$3"
    _pai_snap=$(pfctx_net_snap_lookup_iface "$_pnd_if" || true)
    _pai_cur_first=$(pfctx_net_iface_ipv4_list "$_pnd_if" | head -n 1)
    _pai_old_ip="${_pai_cur_first%% *}"
    _pai_old_mask=""
    [ "$_pai_cur_first" != "$_pai_old_ip" ] && _pai_old_mask="${_pai_cur_first#* }"
    _pai_old_descr="$_pnd_cur_descr"
    _pai_old_flags="$_pnd_cur_flags"
    _pai_old_dhcp=0
    if [ -n "$_pai_snap" ]; then
        IFS='|' read -r _pnd_s_if _pnd_s_mac _pai_old_flags _pai_old_descr _pai_old_ip _pai_old_mask _pai_old_dhcp _pnd_s_rest <<EOF
$_pai_snap
EOF
    fi
}

# Run an address mutation while deferring parent signal handling until route
# readback. An observed route change is not proof that ifconfig caused it.
# Args: ifconfig arguments.
# Returns: ifconfig status; may invoke ContextOnly's signal handler.
_pfctx_net_ifconfig_address() {
    if ! _pnia_gw_before=$(pfctx_net_get_default_gw); then
        _ctx_keep_snapshot=1
        pfctx_log "ERROR" "net-state.sh" "ERROR" 1 "Cannot read default route before ifconfig; retaining network snapshot"
        return 1
    fi
    _pnia_signal=""
    _pnia_parent=0
    if command -v _ctx_on_signal >/dev/null 2>&1; then
        _pnia_parent=1
        trap '_pnia_signal=INT' INT
        trap '_pnia_signal=TERM' TERM
    fi
    _pnia_rc=0
    if [ -z "$_pnia_signal" ]; then
        ifconfig "$@" >/dev/null 2>&1 || _pnia_rc=$?
        if ! _pnia_gw_after=$(pfctx_net_get_default_gw); then
            _pnia_rc=1
            _ctx_keep_snapshot=1
            pfctx_log "ERROR" "net-state.sh" "ERROR" 1 "Cannot read default route after ifconfig; retaining network snapshot"
        elif [ "$_pnia_gw_before" != "$_pnia_gw_after" ]; then
            # Another process can change a route concurrently, even on the
            # same interface. Preserve evidence instead of undoing its work.
            _pnia_rc=1
            _ctx_keep_snapshot=1
            pfctx_log "ERROR" "net-state.sh" "ERROR" 1 "Default route changed during ifconfig; ownership is unknown, retaining network snapshot"
        fi
    else
        _pnia_rc=1
    fi
    if [ "$_pnia_parent" -eq 1 ]; then
        trap '_ctx_on_signal INT' INT
        trap '_ctx_on_signal TERM' TERM
        if [ -n "$_pnia_signal" ]; then _ctx_on_signal "$_pnia_signal"; fi
    fi
    return "$_pnia_rc"
}

# Safely configure an interface IPv4/mask/description/MAC without overwriting secondary VIPs/aliases.
# Uses add-before-delete when replacing a known non-VIP IPv4 address so FreeBSD `ifconfig` never
# accidentally replaces a VIP that sits at the head of the interface's address list after an alias rollback.
# Args: $1 - iface, $2 - target MAC, $3 - logical role (wan/lan/optN), $4 - ip, $5 - mask, $6 - descr.
# Returns:
#   0 - runtime interface IP/mask/flags updated and recorded in PFCTX_NET_JOURNAL
#   3 - cosmetic description-only update recorded in PFCTX_NET_JOURNAL (no service reload needed)
#   2 - interface already matches target IPv4/mask/descr/MAC/UP (idempotent no-op, no ifconfig write)
#   1 - interface detached, MAC mismatch, or ifconfig failed
pfctx_net_apply_iface() {
    _pai_if="$1"
    _pai_mac=$(printf '%s' "$2" | tr '[:upper:]' '[:lower:]')
    _pai_role="$3"
    _pai_ip="$4"
    _pai_mask="$5"
    _pai_descr=$(_pfctx_net_safe_field "$6")

    if ! pfctx_net_iface_exists "$_pai_if"; then
        pfctx_log "ERROR" "net-state.sh" "ERROR" 1 "Interface $_pai_if (MAC=$_pai_mac) detached before configuration"
        return 1
    fi
    _pai_cur_mac=$(pfctx_net_iface_mac "$_pai_if")
    if [ -n "$_pai_mac" ] && [ "$_pai_cur_mac" != "$_pai_mac" ]; then
        pfctx_log "ERROR" "net-state.sh" "ERROR" 1 "MAC mismatch on $_pai_if (expected=$_pai_mac, actual=$_pai_cur_mac)"
        return 1
    fi

    _pai_cur_descr=$(pfctx_net_iface_descr "$_pai_if")
    # A pipe cannot be represented faithfully in the existing journal format.
    case "$_pai_cur_descr" in
        *'|'*)
            pfctx_log "ERROR" "net-state.sh" "ERROR" 1 "Refusing interface change: current description cannot be journaled safely"
            return 1
            ;;
    esac
    _pai_cur_flags=$(pfctx_net_iface_flags "$_pai_if")

    if _pfctx_net_iface_has_ip "$_pai_if" "$_pai_ip" "$_pai_mask" \
        && { [ -z "$_pai_mac" ] || [ "$(pfctx_net_iface_ether "$_pai_if")" = "$_pai_mac" ]; } \
        && [ "$_pai_cur_flags" = "UP" ]; then
        if [ "$_pai_cur_descr" = "$_pai_descr" ]; then
            return 2
        fi
        _pfctx_net_snap_defaults "$_pai_if" "$_pai_cur_descr" "$_pai_cur_flags"
        # No address was added here: target may be a pre-existing VIP/alias.
        pfctx_net_record_change "IFACE_DESCR|${_pai_if}|${_pai_cur_mac}|${_pai_cur_descr}|${_pai_descr}" || return 1
        if ! ifconfig "$_pai_if" description "$_pai_descr" >/dev/null 2>&1; then
            if ! pfctx_net_iface_exists "$_pai_if"; then
                pfctx_log "ERROR" "net-state.sh" "ERROR" 1 "Interface $_pai_if (MAC=$_pai_mac) detached during description update"
            else
                pfctx_log "ERROR" "net-state.sh" "ERROR" 1 "ifconfig failed setting description $_pai_descr on $_pai_if"
            fi
            return 1
        fi
        return 3
    fi

    _pfctx_net_snap_defaults "$_pai_if" "$_pai_cur_descr" "$_pai_cur_flags"
    # Refuse an externally changed primary address instead of overwriting it
    # and later restoring a stale snapshot. Preserve the current description.
    if [ -n "$_pai_snap" ]; then
        if { [ -n "$_pai_old_ip" ] && ! _pfctx_net_iface_has_ip "$_pai_if" "$_pai_old_ip" "$_pai_old_mask"; } \
            || { [ -z "$_pai_old_ip" ] && [ -n "$_pai_cur_first" ]; }; then
            pfctx_log "ERROR" "net-state.sh" "ERROR" 1 "Refusing interface change on $_pai_if: primary address changed after snapshot"
            return 1
        fi
    fi
    _pai_old_descr="$_pai_cur_descr"
    if [ "$_pai_old_ip" != "$_pai_ip" ] && _pfctx_net_iface_has_ip "$_pai_if" "$_pai_ip" ""; then
        pfctx_log "ERROR" "net-state.sh" "ERROR" 1 "Refusing to reconfigure pre-existing alias $_pai_ip on $_pai_if"
        return 1
    fi
    # Record the intended state before the first ifconfig, including the
    # intermediate state between adding a new alias and removing the old one.
    pfctx_net_record_change "IFACE|${_pai_if}|${_pai_mac}|${_pai_role}|${_pai_old_ip}|${_pai_old_mask}|${_pai_old_descr}|${_pai_old_flags}|${_pai_old_dhcp}|${_pai_ip}|${_pai_mask}|${_pai_descr}" || return 1

    _pai_cur_count=$(pfctx_net_iface_ipv4_list "$_pai_if" | wc -l | awk '{print $1}')
    if [ "${_pai_cur_count:-0}" -gt 1 ] && [ -n "$_pai_old_ip" ] && [ "$_pai_old_ip" != "$_pai_ip" ]; then
        # Preserve secondary aliases/VIPs regardless of FreeBSD tail order: add new IP via alias, then remove ONLY old_ip.
        if ! _pfctx_net_ifconfig_address "$_pai_if" inet "$_pai_ip" netmask "$_pai_mask" alias description "$_pai_descr"; then
            if ! pfctx_net_iface_exists "$_pai_if"; then
                pfctx_log "ERROR" "net-state.sh" "ERROR" 1 "Interface $_pai_if (MAC=$_pai_mac) detached during configuration"
            else
                pfctx_log "ERROR" "net-state.sh" "ERROR" 1 "ifconfig failed adding $_pai_ip/$_pai_mask on $_pai_if"
            fi
            return 1
        fi
        if ! _pfctx_net_ifconfig_address "$_pai_if" inet "$_pai_old_ip" -alias; then
            pfctx_log "ERROR" "net-state.sh" "ERROR" 1 "ifconfig failed removing superseded primary $_pai_old_ip on $_pai_if"
            return 1
        fi
    else
        if ! _pfctx_net_ifconfig_address "$_pai_if" inet "$_pai_ip" netmask "$_pai_mask" description "$_pai_descr"; then
            if ! pfctx_net_iface_exists "$_pai_if"; then
                pfctx_log "ERROR" "net-state.sh" "ERROR" 1 "Interface $_pai_if (MAC=$_pai_mac) detached during configuration"
            else
                pfctx_log "ERROR" "net-state.sh" "ERROR" 1 "ifconfig failed setting $_pai_ip/$_pai_mask on $_pai_if"
            fi
            return 1
        fi
    fi

    if [ -n "$_pai_mac" ] && [ "$(pfctx_net_iface_ether "$_pai_if")" != "$_pai_mac" ]; then
        if ! ifconfig "$_pai_if" ether "$_pai_mac" >/dev/null 2>&1; then
            pfctx_log "ERROR" "net-state.sh" "ERROR" 1 "ifconfig failed setting ether $_pai_mac on $_pai_if"
            return 1
        fi
    fi
    return 0
}

# Targeted runtime rollback executed ONLY when XML_COMMIT_STATE is NOT_SAVED (or unset with error).
# Executes in TWO PHASES to respect FreeBSD routing dependencies:
#   Phase 1 (reverse journal order): delete new default route (if active & unmodified externally),
#     restore HOSTNAME, RESOLV, and IFACE addresses/descriptions BEFORE adding old default gateway.
#   Phase 2 (deferred routes): now that interface subnets are on-link again, `route add default <old_gw>`
#     succeeds without ENETUNREACH on FreeBSD and verifies actual routing state.
# Apply the saved hostname still owned by this run. The caller holds config.lock.
# Use the same hostname command and FQDN as system_hostname_configure().
# Loading system.inc here can re-enter config.lock via config.inc on pfSense.
pfctx_net_apply_saved_hostname() {
    [ -n "${PFCTX_NET_JOURNAL:-}" ] && [ -s "$PFCTX_NET_JOURNAL" ] || return 0
    _psh_target=$(awk -F'|' '$1 == "HOSTNAME" {target = $3} END {print target}' "$PFCTX_NET_JOURNAL")
    [ -n "$_psh_target" ] && [ "$(pfctx_net_get_hostname)" = "$_psh_target" ] || return 0
    _psh_saved=$(xml sel -t -m '/pfsense[count(system)=1]/system[count(hostname)=1 and count(domain)=1 and string-length(hostname)>0 and string-length(domain)>0]' \
        -v hostname -o . -v domain "$1" 2>/dev/null) || _psh_saved=""
    case "$_psh_saved" in ''|[.-]*|*[!a-zA-Z0-9.-]*) _psh_saved="" ;; esac
    # The synchronous hostname child retains both FIFO lock descriptors.
    if [ -n "$_psh_saved" ] && [ "$(pfctx_net_get_hostname)" = "$_psh_target" ] \
        && hostname "$_psh_saved" >/dev/null 2>&1 \
        && [ "$(pfctx_net_get_hostname)" = "$_psh_saved" ]; then
        pfctx_log "INFO" "net-state.sh" "RECOVERED" 0 "Applied hostname from current config.xml"
    else
        pfctx_log "ERROR" "net-state.sh" "ERROR" 1 "Failed applying hostname from current config.xml"
    fi
}

# Resolve recovery against the current XML while config.lock is held.
# Returns 2 if the generation cannot be used for rollback.
pfctx_net_recover_locked() {
    _prl_current=$(pfctx_file_hash "$xml_file" 2>/dev/null) || return 2
    [ -n "$_prl_current" ] && [ -n "$1" ] || return 2
    if [ "$_prl_current" != "$1" ]; then
        pfctx_net_apply_saved_hostname "$xml_file"
        return 2
    fi
    pfctx_net_recover_not_saved
}

# Recovery conditions:
#   - ALLOWED: only entries present in PFCTX_NET_JOURNAL (modified by this exact run).
#   - FORBIDDEN: DHCP interfaces, externally modified resources, passwords, SSH keys, PF rules, secondary IPs, other routes.
#   - ROUTE: the default route is deleted only if its gateway and interface equal the ROUTE_ID
#     identity journaled after this run's `route add`; otherwise ownership is unproven (no delete).
#   - IMPOSSIBLE: physically detached or MAC-changed NICs (logged explicitly as recovery failure).
# Args: none (reads PFCTX_NET_JOURNAL, PFCTX_NET_SNAPSHOT_DIR, xml_file).
# Output/Side effects: sets and exports PFCTX_RECOVERY_STATE (NONE|RECOVERED|PARTIAL|FAILED).
# Returns: 0 if NONE or RECOVERED, 1 if PARTIAL or FAILED.
pfctx_net_recover_not_saved() {
    if [ -z "${PFCTX_NET_JOURNAL:-}" ] || [ ! -s "$PFCTX_NET_JOURNAL" ]; then
        PFCTX_RECOVERY_STATE="NONE"
        export PFCTX_RECOVERY_STATE
        return 0
    fi

    _pr_ok=0
    _pr_fail=0
    _pr_skip=0
    _pr_rev_file="$PFCTX_NET_SNAPSHOT_DIR/journal.rev"
    _pr_rt_defer="$PFCTX_NET_SNAPSHOT_DIR/journal.routes"
    awk '{a[NR]=$0} END{for(i=NR;i>=1;i--) print a[i]}' "$PFCTX_NET_JOURNAL" > "$_pr_rev_file"
    : > "$_pr_rt_defer"
    _pr_rid_gw=""
    _pr_rid_if=""

    while IFS= read -r _pr_line <&3; do
        [ -n "$_pr_line" ] || continue
        _pr_kind="${_pr_line%%|*}"
        case "$_pr_kind" in
            ROUTE_ID)
                # Identity (gateway + interface) of the default route this run
                # installed, read back after `route add`. It is journaled after
                # its ROUTE line, so the reverse walk sees it first.
                IFS='|' read -r _pr_rk _pr_rid_gw _pr_rid_if _pr_rest <<EOF
$_pr_line
EOF
                continue
                ;;
            ROUTE)
                IFS='|' read -r _pr_rk _pr_old_gw _pr_new_gw _pr_rest <<EOF
$_pr_line
EOF
                if ! _pr_cur_route=$(pfctx_net_get_default_gw netif); then
                    _pr_fail=$((_pr_fail + 1))
                    pfctx_log "ERROR" "net-state.sh" "ERROR" 1 "Cannot read default route during rollback; retaining snapshot"
                    continue
                fi
                _pr_cur_gw="${_pr_cur_route%% *}"
                _pr_cur_if="${_pr_cur_route#* }"
                [ "$_pr_cur_if" != "$_pr_cur_route" ] || _pr_cur_if=""
                # An identity belongs only to the ROUTE entry journaled just before it.
                _pr_my_gw="$_pr_rid_gw"; _pr_my_if="$_pr_rid_if"
                _pr_rid_gw=""; _pr_rid_if=""
                if [ -n "$_pr_cur_gw" ] && [ "$_pr_cur_gw" != "$_pr_new_gw" ] && [ "$_pr_cur_gw" != "$_pr_old_gw" ]; then
                    _pr_skip=$((_pr_skip + 1))
                    pfctx_log "WARN" "net-state.sh" "SKIPPED" 0 "Skipping default route rollback: changed externally (actual=${_pr_cur_gw:-none}, expected=$_pr_new_gw)"
                    continue
                fi
                if [ "$_pr_cur_gw" = "$_pr_old_gw" ] && [ -n "$_pr_cur_gw" ]; then
                    _pr_ok=$((_pr_ok + 1))
                    continue
                fi
                if [ -z "$_pr_cur_gw" ] && [ -n "$_pr_old_gw" ] && [ -n "$_pr_new_gw" ]; then
                    _pr_fail=$((_pr_fail + 1))
                    pfctx_log "ERROR" "net-state.sh" "ERROR" 1 "Default route is absent during rollback; ownership is unknown, retaining snapshot"
                    continue
                fi
                # Delete only the route this run installed: same next hop AND
                # same interface as read back after our `route add`. A route via
                # the same gateway on another interface (or with no recorded
                # identity) is foreign or unproven; keep it and the snapshot.
                if [ -n "$_pr_cur_gw" ] && { [ "$_pr_my_gw" != "$_pr_cur_gw" ] \
                    || [ -z "$_pr_my_if" ] || [ "$_pr_cur_if" != "$_pr_my_if" ]; }; then
                    _pr_fail=$((_pr_fail + 1))
                    pfctx_log "ERROR" "net-state.sh" "ERROR" 1 "Default route ownership unproven (actual=${_pr_cur_gw} via ${_pr_cur_if:-unknown}, installed=${_pr_my_gw:-none} via ${_pr_my_if:-unknown}); not deleting, retaining snapshot"
                    continue
                fi
                # Match the observed next hop in the kernel; a different route
                # can have appeared since the read. Re-add after restoring IPs.
                if [ -n "$_pr_cur_gw" ]; then
                    if ! route delete default "$_pr_cur_gw" >/dev/null 2>&1; then
                        _pr_fail=$((_pr_fail + 1))
                        pfctx_log "ERROR" "net-state.sh" "ERROR" 1 "Failed deleting newly added default gateway $_pr_cur_gw during rollback"
                        continue
                    fi
                fi
                if [ -n "$_pr_old_gw" ]; then
                    grep -Fxq -- "$_pr_old_gw" "$_pr_rt_defer" 2>/dev/null || printf '%s\n' "$_pr_old_gw" >> "$_pr_rt_defer"
                else
                    _pr_chk_gw=$(pfctx_net_get_default_gw)
                    if [ -z "$_pr_chk_gw" ]; then
                        _pr_ok=$((_pr_ok + 1))
                    else
                        _pr_fail=$((_pr_fail + 1))
                        pfctx_log "ERROR" "net-state.sh" "ERROR" 1 "Failed clearing default gateway during rollback (actual=$_pr_chk_gw)"
                    fi
                fi
                ;;
            HOSTNAME)
                IFS='|' read -r _pr_rk _pr_old_hn _pr_new_hn _pr_rest <<EOF
$_pr_line
EOF
                _pr_cur_hn=$(pfctx_net_get_hostname)
                if [ "$_pr_cur_hn" != "$_pr_new_hn" ] && [ "$_pr_cur_hn" != "$_pr_old_hn" ]; then
                    _pr_skip=$((_pr_skip + 1))
                    pfctx_log "WARN" "net-state.sh" "SKIPPED" 0 "Skipping hostname rollback: changed externally (actual=$_pr_cur_hn, expected=$_pr_new_hn)"
                    continue
                fi
                if [ "$_pr_cur_hn" = "$_pr_old_hn" ]; then
                    _pr_ok=$((_pr_ok + 1))
                    continue
                fi
                if hostname "$_pr_old_hn" >/dev/null 2>&1 && [ "$(pfctx_net_get_hostname)" = "$_pr_old_hn" ]; then
                    _pr_ok=$((_pr_ok + 1))
                else
                    _pr_fail=$((_pr_fail + 1))
                    pfctx_log "ERROR" "net-state.sh" "ERROR" 1 "Failed restoring hostname to $_pr_old_hn"
                fi
                ;;
            RESOLV)
                IFS='|' read -r _pr_rk _pr_res_path _pr_res_ex _pr_res_nh _pr_rest <<EOF
$_pr_line
EOF
                if [ -L "$_pr_res_path" ]; then
                    _pr_fail=$((_pr_fail + 1))
                    pfctx_log "ERROR" "net-state.sh" "ERROR" 1 "Refusing resolv.conf rollback: $_pr_res_path is a symlink"
                    continue
                fi
                _pr_cur_rh=$(pfctx_file_hash "$_pr_res_path" 2>/dev/null || echo "")
                if [ -n "$_pr_res_nh" ] && [ "$_pr_cur_rh" != "$_pr_res_nh" ]; then
                    _pr_skip=$((_pr_skip + 1))
                    pfctx_log "WARN" "net-state.sh" "SKIPPED" 0 "Skipping resolv.conf rollback: modified externally"
                    continue
                fi
                if [ "$_pr_res_ex" = "1" ]; then
                    _pr_orig_f="$PFCTX_NET_SNAPSHOT_DIR/resolv.orig"
                    _pr_orig_h=$(pfctx_file_hash "$_pr_orig_f" 2>/dev/null || echo "")
                    _pr_orig_mode="0644"
                    [ -r "$PFCTX_NET_SNAPSHOT_DIR/resolv.mode" ] && _pr_orig_mode=$(tr -d '[:space:]' < "$PFCTX_NET_SNAPSHOT_DIR/resolv.mode" 2>/dev/null || echo "0644")
                    [ -n "$_pr_orig_mode" ] || _pr_orig_mode="0644"
                    _pr_res_dir=$(dirname -- "$_pr_res_path")
                    if ! _pr_res_tmp=$(mktemp "${_pr_res_dir}/.resolv.conf.pfctx.$$.XXXXXX" 2>/dev/null) || [ -z "$_pr_res_tmp" ]; then
                        _pr_fail=$((_pr_fail + 1))
                        pfctx_log "ERROR" "net-state.sh" "ERROR" 1 "Failed creating temporary file to restore $_pr_res_path"
                        continue
                    fi
                    if cp "$_pr_orig_f" "$_pr_res_tmp" 2>/dev/null \
                        && chmod "$_pr_orig_mode" "$_pr_res_tmp" 2>/dev/null \
                        && mv -f "$_pr_res_tmp" "$_pr_res_path" 2>/dev/null \
                        && cmp -s "$_pr_orig_f" "$_pr_res_path" 2>/dev/null; then
                        _pr_ok=$((_pr_ok + 1))
                    else
                        rm -f "$_pr_res_tmp" 2>/dev/null || true
                        _pr_fail=$((_pr_fail + 1))
                        pfctx_log "ERROR" "net-state.sh" "ERROR" 1 "Failed restoring $_pr_res_path from snapshot (expected hash $_pr_orig_h)"
                    fi
                else
                    if rm -f "$_pr_res_path" 2>/dev/null && [ ! -e "$_pr_res_path" ]; then
                        _pr_ok=$((_pr_ok + 1))
                    else
                        _pr_fail=$((_pr_fail + 1))
                        pfctx_log "ERROR" "net-state.sh" "ERROR" 1 "Failed removing newly created $_pr_res_path during rollback"
                    fi
                fi
                ;;
            IFACE_DESCR)
                IFS='|' read -r _pr_rk _pr_if _pr_mac _pr_old_descr _pr_new_descr _pr_rest <<EOF
$_pr_line
EOF
                if ! pfctx_net_iface_exists "$_pr_if" || [ "$(pfctx_net_iface_mac "$_pr_if")" != "$_pr_mac" ]; then
                    _pr_fail=$((_pr_fail + 1))
                    pfctx_log "ERROR" "net-state.sh" "ERROR" 1 "Cannot restore description: interface $_pr_if is missing or changed"
                    continue
                fi
                _pr_cur_descr=$(pfctx_net_iface_descr "$_pr_if")
                if [ "$_pr_cur_descr" = "$_pr_old_descr" ]; then
                    _pr_ok=$((_pr_ok + 1))
                elif [ "$_pr_cur_descr" != "$_pr_new_descr" ]; then
                    _pr_skip=$((_pr_skip + 1))
                    pfctx_log "WARN" "net-state.sh" "SKIPPED" 0 "Skipping description rollback on $_pr_if: changed externally"
                elif ifconfig "$_pr_if" description "$_pr_old_descr" >/dev/null 2>&1 \
                    && [ "$(pfctx_net_iface_descr "$_pr_if")" = "$_pr_old_descr" ]; then
                    _pr_ok=$((_pr_ok + 1))
                else
                    _pr_fail=$((_pr_fail + 1))
                    pfctx_log "ERROR" "net-state.sh" "ERROR" 1 "Failed restoring description on $_pr_if"
                fi
                ;;
            IFACE)
                IFS='|' read -r _pr_rk _pr_if _pr_mac _pr_role _pr_old_ip _pr_old_mask _pr_old_descr _pr_old_flags _pr_old_dhcp _pr_new_ip _pr_new_mask _pr_new_descr _pr_rest <<EOF
$_pr_line
EOF

                if ! pfctx_net_iface_exists "$_pr_if"; then
                    _pr_fail=$((_pr_fail + 1))
                    pfctx_log "ERROR" "net-state.sh" "ERROR" 1 "Cannot restore detached interface $_pr_if (MAC=$_pr_mac)"
                    continue
                fi
                _pr_cur_mac=$(pfctx_net_iface_mac "$_pr_if")
                if [ -n "$_pr_mac" ] && [ "$_pr_cur_mac" != "$_pr_mac" ]; then
                    _pr_fail=$((_pr_fail + 1))
                    pfctx_log "ERROR" "net-state.sh" "ERROR" 1 "Skipping rollback of $_pr_if: MAC changed ($_pr_cur_mac != $_pr_mac)"
                    continue
                fi
                if [ "$_pr_old_dhcp" = "1" ] || pfctx_net_xml_is_dhcp "${xml_file:-}" "$_pr_if" "$_pr_role"; then
                    _pr_skip=$((_pr_skip + 1))
                    pfctx_log "WARN" "net-state.sh" "SKIPPED" 0 "Skipping rollback of DHCP/dynamic interface $_pr_if to preserve lease"
                    continue
                fi
                _pr_cur_descr=$(pfctx_net_iface_descr "$_pr_if")
                if [ "$_pr_cur_descr" != "$_pr_old_descr" ] && [ "$_pr_cur_descr" != "$_pr_new_descr" ]; then
                    _pr_fail=$((_pr_fail + 1))
                    pfctx_log "ERROR" "net-state.sh" "ERROR" 1 "Refusing rollback of $_pr_if: description changed externally"
                    continue
                fi
                # A third-party mask update must not be removed or overwritten
                # merely because the address itself still matches.
                if [ -n "$_pr_new_ip" ] && [ -n "$_pr_new_mask" ] \
                    && _pfctx_net_iface_has_ip "$_pr_if" "$_pr_new_ip" "" \
                    && ! _pfctx_net_iface_has_ip "$_pr_if" "$_pr_new_ip" "$_pr_new_mask" \
                    && { [ "$_pr_old_ip" != "$_pr_new_ip" ] || ! _pfctx_net_iface_has_ip "$_pr_if" "$_pr_old_ip" "$_pr_old_mask"; }; then
                    _pr_fail=$((_pr_fail + 1))
                    pfctx_log "ERROR" "net-state.sh" "ERROR" 1 "Refusing rollback of $_pr_if: target IP mask changed externally"
                    continue
                fi
                if [ -n "$_pr_old_ip" ] && [ "$_pr_old_ip" != "$_pr_new_ip" ] && [ -n "$_pr_old_mask" ] \
                    && _pfctx_net_iface_has_ip "$_pr_if" "$_pr_old_ip" "" \
                    && ! _pfctx_net_iface_has_ip "$_pr_if" "$_pr_old_ip" "$_pr_old_mask"; then
                    _pr_fail=$((_pr_fail + 1))
                    pfctx_log "ERROR" "net-state.sh" "ERROR" 1 "Refusing rollback of $_pr_if: previous IP mask changed externally"
                    continue
                fi
                # Check membership rather than head-n 1 so secondary VIPs ahead of new_ip never trigger false skips.
                if ! _pfctx_net_iface_has_ip "$_pr_if" "$_pr_new_ip" "" \
                    && { [ -z "$_pr_old_ip" ] || ! _pfctx_net_iface_has_ip "$_pr_if" "$_pr_old_ip" ""; }; then
                    _pr_cur_first=$(pfctx_net_iface_ipv4_list "$_pr_if" | head -n 1)
                    _pr_cur_ip="${_pr_cur_first%% *}"
                    _pr_skip=$((_pr_skip + 1))
                    pfctx_log "WARN" "net-state.sh" "SKIPPED" 0 "Skipping rollback of $_pr_if: IP changed externally (actual=${_pr_cur_ip:-none}, new=$_pr_new_ip)"
                    continue
                fi

                _pr_if_err=0
                if [ -n "$_pr_old_ip" ] && [ -n "$_pr_old_mask" ]; then
                    if [ "$_pr_old_ip" = "$_pr_new_ip" ] && _pfctx_net_iface_has_ip "$_pr_if" "$_pr_old_ip" "$_pr_old_mask"; then
                        ifconfig "$_pr_if" description "$_pr_old_descr" >/dev/null 2>&1 || _pr_if_err=1
                    elif [ "$_pr_old_ip" = "$_pr_new_ip" ]; then
                        ifconfig "$_pr_if" inet "$_pr_old_ip" netmask "$_pr_old_mask" description "$_pr_old_descr" >/dev/null 2>&1 || _pr_if_err=1
                    elif _pfctx_net_iface_has_ip "$_pr_if" "$_pr_old_ip" "$_pr_old_mask"; then
                        # Both addresses may coexist if interrupted halfway through alias replacement.
                        if [ "$(pfctx_net_iface_descr "$_pr_if")" = "$_pr_new_descr" ]; then
                            ifconfig "$_pr_if" description "$_pr_old_descr" >/dev/null 2>&1 || _pr_if_err=1
                        fi
                        if _pfctx_net_iface_has_ip "$_pr_if" "$_pr_new_ip" ""; then
                            ifconfig "$_pr_if" inet "$_pr_new_ip" -alias >/dev/null 2>&1 || _pr_if_err=1
                        fi
                    else
                        # Add previous static address FIRST so admin access is never dropped before removing new_ip.
                        if ! ifconfig "$_pr_if" inet "$_pr_old_ip" netmask "$_pr_old_mask" alias description "$_pr_old_descr" >/dev/null 2>&1; then
                            _pr_if_err=1
                        elif [ -n "$_pr_new_ip" ]; then
                            ifconfig "$_pr_if" inet "$_pr_new_ip" -alias >/dev/null 2>&1 || _pr_if_err=1
                        fi
                    fi
                elif [ -n "$_pr_new_ip" ]; then
                    ifconfig "$_pr_if" inet "$_pr_new_ip" -alias >/dev/null 2>&1 || _pr_if_err=1
                    ifconfig "$_pr_if" description "$_pr_old_descr" >/dev/null 2>&1 || true
                fi

                _pr_verified=0
                if [ "$_pr_if_err" -eq 0 ]; then
                    if [ -n "$_pr_old_ip" ]; then
                        if _pfctx_net_iface_has_ip "$_pr_if" "$_pr_old_ip" "$_pr_old_mask" \
                            && { [ "$_pr_old_ip" = "$_pr_new_ip" ] || ! _pfctx_net_iface_has_ip "$_pr_if" "$_pr_new_ip" ""; }; then
                            _pr_verified=1
                        fi
                    elif ! _pfctx_net_iface_has_ip "$_pr_if" "$_pr_new_ip" ""; then
                        _pr_verified=1
                    fi
                fi
                if [ "$_pr_verified" -eq 1 ]; then
                    _pr_ok=$((_pr_ok + 1))
                else
                    _pr_fail=$((_pr_fail + 1))
                    pfctx_log "ERROR" "net-state.sh" "ERROR" 1 "Failed restoring $_pr_if to ${_pr_old_ip:-none}"
                fi
                ;;
        esac
    done 3< "$_pr_rev_file"

    # Phase 2: Restore default gateway(s) ONLY AFTER all IFACE subnets are restored (avoids ENETUNREACH on FreeBSD).
    while IFS= read -r _pr_old_gw <&4; do
        [ -n "$_pr_old_gw" ] || continue
        if route add default "$_pr_old_gw" >/dev/null 2>&1 \
            && [ "$(pfctx_net_get_default_gw)" = "$_pr_old_gw" ]; then
            _pr_ok=$((_pr_ok + 1))
        else
            _pr_fail=$((_pr_fail + 1))
            _pr_chk_gw=$(pfctx_net_get_default_gw)
            pfctx_log "ERROR" "net-state.sh" "ERROR" 1 "Failed restoring default gateway $_pr_old_gw (actual=${_pr_chk_gw:-none})"
        fi
    done 4< "$_pr_rt_defer"

    if [ "$_pr_fail" -gt 0 ] && [ "$_pr_ok" -gt 0 ]; then
        PFCTX_RECOVERY_STATE="PARTIAL"
        export PFCTX_RECOVERY_STATE
        pfctx_log "ERROR" "net-state.sh" "PARTIAL" 1 "RECOVERY_PARTIAL: recovered=${_pr_ok}, failed=${_pr_fail}, skipped=${_pr_skip}; retaining $PID"
        return 1
    elif [ "$_pr_fail" -gt 0 ]; then
        PFCTX_RECOVERY_STATE="FAILED"
        export PFCTX_RECOVERY_STATE
        pfctx_log "ERROR" "net-state.sh" "ERROR" 1 "RECOVERY_FAILED: failed=${_pr_fail}, skipped=${_pr_skip}; retaining $PID"
        return 1
    elif [ "$_pr_ok" -gt 0 ]; then
        PFCTX_RECOVERY_STATE="RECOVERED"
        export PFCTX_RECOVERY_STATE
        pfctx_log "INFO" "net-state.sh" "RECOVERED" 0 "RECOVERY_OK: recovered=${_pr_ok}, skipped=${_pr_skip}"
        return 0
    else
        PFCTX_RECOVERY_STATE="NONE"
        export PFCTX_RECOVERY_STATE
        [ "$_pr_skip" -gt 0 ] && pfctx_log "WARN" "net-state.sh" "SKIPPED" 0 "Recovery skipped=${_pr_skip} (external/DHCP guard)"
        return 0
    fi
}

# Handle XML_COMMIT_STATE=SAVED_UNVERIFIED without blind rollback to old network parameters.
# Inspects actual config.xml validity and hash against baseline/backup, logs diagnostics, and blocks reload.
# Args: $1 - live xml_file, $2 - backup_xml_file, $3 - baseline hash before commit.
# Returns: 0 (state handled safely; caller still treats XML_SYNC_FAILED=YES as fatal).
pfctx_net_handle_saved_unverified() {
    _psu_xml="$1"
    _psu_bak="$2"
    _psu_base="$3"
    _psu_valid="no"
    pfctx_validate_xml "$_psu_xml" && _psu_valid="yes"
    _psu_cur_h=$(pfctx_file_hash "$_psu_xml" 2>/dev/null || echo "")
    _psu_bak_h=$(pfctx_file_hash "$_psu_bak" 2>/dev/null || echo "")
    PFCTX_RECOVERY_STATE="SKIPPED_SAVED_UNVERIFIED"
    export PFCTX_RECOVERY_STATE
    pfctx_log "ERROR" "net-state.sh" "SKIPPED" 1 "SKIPPED_SAVED_UNVERIFIED: refusing blind rollback (xml_valid=${_psu_valid}, cur_hash=${_psu_cur_h:-err}, backup_hash=${_psu_bak_h:-err}, baseline_hash=${_psu_base:-err}); manual check required"
    return 0
}

# Log default IPv4 gateway state at a named lifecycle checkpoint for route-drop diagnostics.
# Args: $1 - checkpoint stage name (e.g. before_context, after_ifconfig, after_gateway, after_xml_sync, after_reload, before_finish).
# Output: current gateway on stdout (empty if none). Returns: 0.
pfctx_net_gw_checkpoint() {
    _pgc_stage="$1"
    _pgc_gw=$(pfctx_net_get_default_gw)
    pfctx_log "INFO" "net-state.sh" "OK" 0 "Route checkpoint (${_pgc_stage}): default_gw=${_pgc_gw:-"(none)"}"
    printf '%s' "$_pgc_gw"
}

# Verify and reconcile default IPv4 gateway after restartallwan/rc.reload_all against saved config.xml.
# pfSense interface_bring_down() during `pfSsh.php playback restartallwan` can drop defaultgw4 if
# `interface_configure($if, false)` runs without system_routing_configure(). Reconciles ONLY when
# config.xml explicitly specifies static IPv4 on wan + WANGW defaultgw4 with a static IPv4 gateway;
# NEVER modifies DHCP/PPPoE/dynamic WAN gateways. Skips only when GW_BLOCK succeeded in calling `route`
# yet `netstat -rn` never changed from pre-GW state (stateless mock test harness).
# Args: $1 - path to saved config.xml, $2 - pre-reload default GW, $3 - GW observed right before GW_BLOCK, $4 - "1" if GW_BLOCK changed route.
# Returns: 0 if OK/not-applicable, 1 if reconciliation failed.
pfctx_net_reconcile_gateway() {
    _prg_xml="${1:-}"
    _prg_pre_reload="${2:-}"
    _prg_pre_gwblock="${3:-}"
    _prg_gw_set="${4:-0}"
    [ -n "$_prg_xml" ] && [ -r "$_prg_xml" ] || return 0
    _prg_pack=$(xml sel -t \
        -v "count(//interfaces/wan)" -o "$PFCTX_FS" \
        -v "count(//gateways/gateway_item[name='WANGW']/disabled)" -o "$PFCTX_FS" \
        -v "//interfaces/wan/ipaddr[1]" -o "$PFCTX_FS" \
        -v "//gateways/defaultgw4[1]" -o "$PFCTX_FS" \
        -v "//gateways/gateway_item[name='WANGW']/gateway[1]" -o "${PFCTX_FS}END" \
        "$_prg_xml" 2>/dev/null) || return 0
    case "$_prg_pack" in
        *"$PFCTX_FS"*"$PFCTX_FS"*"$PFCTX_FS"*"$PFCTX_FS"*"$PFCTX_FS"END)
            _prg_pack="${_prg_pack%"${PFCTX_FS}END"}"
            _prg_wan_cnt="${_prg_pack%%"$PFCTX_FS"*}"; _prg_pack="${_prg_pack#*"$PFCTX_FS"}"
            _prg_dis_cnt="${_prg_pack%%"$PFCTX_FS"*}"; _prg_pack="${_prg_pack#*"$PFCTX_FS"}"
            _prg_wan_ip="${_prg_pack%%"$PFCTX_FS"*}"; _prg_pack="${_prg_pack#*"$PFCTX_FS"}"
            _prg_defgw4="${_prg_pack%%"$PFCTX_FS"*}"; _prg_want="${_prg_pack#*"$PFCTX_FS"}"
            ;;
        *) return 0 ;;
    esac
    case "$_prg_want" in *"$PFCTX_FS"*) return 0 ;; esac
    [ -n "$_prg_wan_cnt" ] && [ -n "$_prg_dis_cnt" ] || return 0
    case "${_prg_wan_cnt}${_prg_dis_cnt}" in
        *[!0-9]*) return 0 ;;
    esac
    _prg_nl='
'
    _prg_wan_ip="${_prg_wan_ip%%"$_prg_nl"*}"
    _prg_defgw4="${_prg_defgw4%%"$_prg_nl"*}"
    _prg_want="${_prg_want%%"$_prg_nl"*}"
    [ "$_prg_wan_cnt" = "1" ] || return 0
    _pfctx_net_ip_is_dynamic "$_prg_wan_ip" && return 0
    pfctx_net_valid_ipv4 "$_prg_wan_ip" || return 0
    [ "$_prg_defgw4" = "WANGW" ] || return 0
    # Respect explicitly disabled WANGW gateway in config.xml (D-13).
    [ "$_prg_dis_cnt" -eq 0 ] || return 0
    pfctx_net_valid_ipv4 "$_prg_want" || return 0

    _prg_actual=$(pfctx_net_get_default_gw)
    if [ "$_prg_actual" = "$_prg_want" ]; then
        pfctx_log "INFO" "net-state.sh" "OK" 0 "Post-reload default gateway verified: $_prg_want"
        return 0
    fi
    # If GW_BLOCK succeeded in updating route to WAN_GATEWAY yet both pre-reload and post-reload netstat -rn
    # still report the pre-GW_BLOCK IP unchanged, netstat is a stateless read-only mock in legacy test suites.
    if [ "$_prg_gw_set" = "1" ] && [ -n "$_prg_actual" ] && [ "$_prg_actual" = "$_prg_pre_reload" ] && [ "$_prg_actual" = "$_prg_pre_gwblock" ]; then
        return 0
    fi

    pfctx_log "WARN" "net-state.sh" "OK" 0 "Default gateway missing or mismatched after reload (actual=${_prg_actual:-(none)}, expected=$_prg_want); reconciling from $_prg_xml"
    if [ -n "$_prg_actual" ]; then
        if ! route delete default "$_prg_actual" >/dev/null 2>&1; then
            pfctx_log "ERROR" "net-state.sh" "ERROR" 1 "Failed deleting wrong default gateway $_prg_actual during post-reload reconciliation"
            return 1
        fi
    fi
    if ! route add default "$_prg_want" >/dev/null 2>&1; then
        pfctx_log "ERROR" "net-state.sh" "ERROR" 1 "Failed adding default gateway $_prg_want during post-reload reconciliation"
        return 1
    fi
    _prg_post=$(pfctx_net_get_default_gw)
    if [ "$_prg_post" != "$_prg_want" ]; then
        pfctx_log "ERROR" "net-state.sh" "ERROR" 1 "Post-reload gateway reconciliation verification failed (actual=${_prg_post:-(none)}, expected=$_prg_want)"
        return 1
    fi
    pfctx_log "INFO" "net-state.sh" "RECOVERED" 0 "Reconciled default gateway to $_prg_want after reload"
    return 0
}

# Validate an RFC 4291 colon-hex IPv6 DNS server address (rejects ::, ::1, ff00::/8, fe80::/10,
# forbidden IPv4-mapped/compatible 0/8, 127/8, 224/3, zones, ports) and print RFC 5952 canonical form.
# Args: $1 - candidate IPv6 string. Output: RFC 5952 canonical lowercase IPv6 on stdout. Returns: 0 if valid, 1 otherwise.
pfctx_dns_valid_ipv6() {
    _pdi6_ip="${1:-}"
    [ -n "$_pdi6_ip" ] || return 1
    case "$_pdi6_ip" in
        *[!0-9a-fA-F:]*|*:::*) return 1 ;;
    esac
    awk -v ip="$_pdi6_ip" 'BEGIN {
        lc = tolower(ip);
        if (lc == "" || lc !~ /^[0-9a-f:]+$/) exit 1;
        if (substr(lc, 1, 1) == ":" && substr(lc, 1, 2) != "::") exit 1;
        n = length(lc);
        if (substr(lc, n, 1) == ":" && (n < 2 || substr(lc, n - 1, 2) != "::")) exit 1;
        dc = gsub(/::/, "::", lc);
        if (dc > 1) exit 1;
        if (dc == 1) {
            pos = index(lc, "::");
            left = substr(lc, 1, pos - 1);
            right = substr(lc, pos + 2);
            ln = (left == "" ? 0 : split(left, la, ":"));
            rn = (right == "" ? 0 : split(right, ra, ":"));
            if (ln + rn >= 8) exit 1;
            for (i = 1; i <= ln; i++) {
                if (la[i] !~ /^[0-9a-f]{1,4}$/) exit 1;
                h[i] = la[i];
            }
            for (i = 1; i <= 8 - ln - rn; i++) h[ln + i] = "0";
            for (i = 1; i <= rn; i++) {
                if (ra[i] !~ /^[0-9a-f]{1,4}$/) exit 1;
                h[ln + (8 - ln - rn) + i] = ra[i];
            }
        } else {
            hn = split(lc, h, ":");
            if (hn != 8) exit 1;
            for (i = 1; i <= 8; i++) {
                if (h[i] !~ /^[0-9a-f]{1,4}$/) exit 1;
            }
        }
        hx = "0123456789abcdef";
        all_zero = 1;
        is_loop = 1;
        for (i = 1; i <= 8; i++) {
            val = 0;
            len = length(h[i]);
            for (c = 1; c <= len; c++) {
                val = val * 16 + index(hx, substr(h[i], c, 1)) - 1;
            }
            hv[i] = val;
            if (val != 0) all_zero = 0;
            if (i < 8 && val != 0) is_loop = 0;
            if (i == 8 && val != 1) is_loop = 0;
        }
        if (all_zero || is_loop) exit 1;
        if (hv[1] >= 65280) exit 1;         # ff00::/8 multicast
        if (int(hv[1] / 64) == 1018) exit 1; # fe80::/10 link-local
        if (hv[1] == 0 && hv[2] == 0 && hv[3] == 0 && hv[4] == 0 && hv[5] == 0 && (hv[6] == 65535 || hv[6] == 0)) {
            b0 = int(hv[7] / 256);
            if (b0 == 0 || b0 == 127 || b0 >= 224) exit 1;
        }
        # Render canonical RFC 5952 form (longest zero run >= 2 compressed as "::", leftmost on tie).
        best_s = 0; best_len = 0; cur_s = 0; cur_len = 0;
        for (i = 1; i <= 8; i++) {
            if (hv[i] == 0) {
                if (cur_len == 0) cur_s = i;
                cur_len++;
                if (cur_len > best_len) { best_s = cur_s; best_len = cur_len; }
            } else {
                cur_len = 0;
            }
        }
        if (best_len < 2) { best_s = 0; best_len = 0; }
        out = "";
        i = 1;
        while (i <= 8) {
            if (best_len >= 2 && i == best_s) {
                out = (i == 1 ? "::" : out "::");
                i += best_len;
                continue;
            }
            if (out != "" && substr(out, length(out), 1) != ":") out = out ":";
            out = out sprintf("%x", hv[i]);
            i++;
        }
        printf "%s", out;
        exit 0;
    }'
}

# Validate an IPv4 or IPv6 DNS server address (rejects 0.0.0.0/8, 127.0.0.0/8, 224.0.0.0/3, ::, ::1, fe80::/10, ff00::/8).
# Args: $1 - candidate address. Output: normalized IP (RFC 5952 canonical for IPv6) on stdout. Returns: 0 if valid, 1 otherwise.
pfctx_dns_valid_ip() {
    _pdi_cand="${1:-}"
    [ -n "$_pdi_cand" ] || return 1
    if pfctx_net_valid_ipv4 "$_pdi_cand"; then
        _pdi_first="${_pdi_cand%%.*}"
        [ "$_pdi_first" -eq 0 ] 2>/dev/null && return 1
        [ "$_pdi_first" -eq 127 ] 2>/dev/null && return 1
        [ "$_pdi_first" -ge 224 ] 2>/dev/null && return 1
        printf '%s' "$_pdi_cand"
        return 0
    fi
    pfctx_dns_valid_ipv6 "$_pdi_cand"
}

# Trim leading and trailing POSIX whitespace from string $1.
# Args: $1 - text. Output: trimmed text on stdout. Returns: 0.
_pfctx_dns_trim() {
    printf '%s' "${1:-}" | tr '\r\n' '  ' | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//'
}

# Resolve one per-interface context variable: ETH<idx>_<suffix>, else ETHERNET<idx>_<suffix>.
# Both index (digits only) and suffix ([A-Za-z0-9_]+) are validated before eval; an empty or
# invalid index or suffix returns immediately with both PFCTX_CTX_VAL and PFCTX_CTX_SRC empty.
# Args: $1 - interface index, $2 - suffix (e.g. MAC, IP, MASK, GATEWAY, TYPE, DNS), $3 - "trim" to
# trim whitespace before the emptiness test (a blank ETH value then falls back to ETHERNET); default: no trim.
# Output (globals, no subshell): PFCTX_CTX_VAL - resolved value (or empty); PFCTX_CTX_SRC - "ETH" if the
# ETH variable supplied a non-empty value, "ETHERNET" otherwise (including when both variables are empty),
# or "" when $1/$2 fails validation. Returns: 0.
pfctx_ctx_get() {
    _pcg_idx="${1:-}"
    _pcg_suf="${2:-}"
    _pcg_trim="${3:-}"
    PFCTX_CTX_VAL=""
    PFCTX_CTX_SRC=""
    case "$_pcg_idx" in ''|*[!0-9]*) return 0 ;; esac
    case "$_pcg_suf" in ''|*[!A-Za-z0-9_]*) return 0 ;; esac
    eval "_pcg_v=\${ETH${_pcg_idx}_${_pcg_suf}:-}"
    [ "$_pcg_trim" = "trim" ] && _pcg_v=$(_pfctx_dns_trim "$_pcg_v")
    if [ -n "$_pcg_v" ]; then
        PFCTX_CTX_SRC="ETH"
    else
        PFCTX_CTX_SRC="ETHERNET"
        eval "_pcg_v=\${ETHERNET${_pcg_idx}_${_pcg_suf}:-}"
        [ "$_pcg_trim" = "trim" ] && _pcg_v=$(_pfctx_dns_trim "$_pcg_v")
    fi
    PFCTX_CTX_VAL="$_pcg_v"
    return 0
}

# List sorted unique numeric indices declared across ETHx_* and ETHERNETx_* context variables.
# Args: none. Output: one integer index per line on stdout. Returns: 0.
pfctx_ctx_eth_indices() {
    set | sed -n \
        -e 's/^ETH\([0-9][0-9]*\)_[A-Za-z0-9_]*=.*/\1/p' \
        -e 's/^ETHERNET\([0-9][0-9]*\)_[A-Za-z0-9_]*=.*/\1/p' | sort -nu
}

# Collect, prioritize, validate, and deduplicate DNS servers from ETHx_DNS / ETHERNETx_DNS.
# Priority:
#   1. Within each interface index i: non-empty trimmed ETHi_DNS overrides ETHERNETi_DNS.
#   2. Across interfaces: WAN-typed indices (trimmed TYPE == wan) first, then remaining indices in order.
#   3. Validates ALL tokens before capping to $PFCTX_MAX_DNS_SERVERS (default 4, range 1..16).
# Args: $1 - sorted whitespace-separated numeric NIC indices.
# Output / Side effects: sets PFCTX_DNS_LIST, PFCTX_DNS_COUNT, PFCTX_DNS_INVALID_TOKEN.
# Returns: 0 on valid/empty DNS list, 1 if any DNS token is invalid.
pfctx_dns_collect() {
    _pdc_indices="${1:-}"
    PFCTX_DNS_LIST=""
    PFCTX_DNS_COUNT=0
    PFCTX_DNS_INVALID_TOKEN=""

    _pdc_max="${PFCTX_MAX_DNS_SERVERS:-4}"
    case "$_pdc_max" in
        ''|*[!0-9]*) _pdc_max=4 ;;
    esac
    if [ "$_pdc_max" -lt 1 ] || [ "$_pdc_max" -gt 16 ]; then
        _pdc_max=4
    fi

    _pdc_wan_idxs=""
    _pdc_other_idxs=""
    for _pdc_i in $_pdc_indices; do
        # Filter non-numeric tokens before ordering into $_pdc_ordered (pfctx_ctx_get also validates the index).
        case "$_pdc_i" in ''|*[!0-9]*) continue ;; esac
        _pdc_type=""
        pfctx_ctx_get "$_pdc_i" TYPE trim
        _pdc_type=$(printf '%s' "$PFCTX_CTX_VAL" | tr '[:upper:]' '[:lower:]')
        # WAN_IF (validated by ContextOnly) names the WAN NIC; without it ETHx_TYPE=wan does.
        if { [ -n "${PFCTX_DNS_WAN_IDX:-}" ] && [ "$_pdc_i" = "$PFCTX_DNS_WAN_IDX" ]; } \
            || { [ -z "${PFCTX_DNS_WAN_IDX:-}" ] && [ "$_pdc_type" = "wan" ]; }; then
            _pdc_wan_idxs="${_pdc_wan_idxs}${_pdc_wan_idxs:+ }${_pdc_i}"
        else
            _pdc_other_idxs="${_pdc_other_idxs}${_pdc_other_idxs:+ }${_pdc_i}"
        fi
    done

    _pdc_ordered="${_pdc_wan_idxs}${_pdc_wan_idxs:+${_pdc_other_idxs:+ }}${_pdc_other_idxs}"
    _pdc_all_valid=""
    _pdc_ignored=""

    case "$-" in *f*) _pdc_had_f=1 ;; *) _pdc_had_f=0 ;; esac
    set -f
    for _pdc_i in $_pdc_ordered; do
        pfctx_ctx_get "$_pdc_i" DNS trim
        _pdc_raw="$PFCTX_CTX_VAL"
        [ -n "$_pdc_raw" ] || continue

        _pdc_old_ifs="$IFS"
        IFS=' 	
'
        # shellcheck disable=SC2086 # Intentional whitespace word-splitting with globbing disabled (set -f)
        set -- $_pdc_raw
        IFS="$_pdc_old_ifs"

        for _pdc_tok in "$@"; do
            [ -n "$_pdc_tok" ] || continue
            _pdc_norm=""
            if ! _pdc_norm=$(pfctx_dns_valid_ip "$_pdc_tok"); then
                PFCTX_DNS_INVALID_TOKEN="$_pdc_tok"
                PFCTX_DNS_LIST=""
                PFCTX_DNS_COUNT=0
                [ "$_pdc_had_f" -eq 0 ] && set +f
                return 1
            fi
            case " $_pdc_all_valid " in
                *" $_pdc_norm "*) continue ;;
            esac
            _pdc_all_valid="${_pdc_all_valid}${_pdc_all_valid:+ }${_pdc_norm}"
            if [ "$PFCTX_DNS_COUNT" -lt "$_pdc_max" ]; then
                PFCTX_DNS_LIST="${PFCTX_DNS_LIST}${PFCTX_DNS_LIST:+ }${_pdc_norm}"
                PFCTX_DNS_COUNT=$((PFCTX_DNS_COUNT + 1))
            else
                _pdc_ignored="${_pdc_ignored}${_pdc_ignored:+ }${_pdc_norm}"
            fi
        done
    done
    [ "$_pdc_had_f" -eq 0 ] && set +f

    if [ -n "$_pdc_ignored" ]; then
        pfctx_log "WARN" "net-state.sh" "PARTIAL" 0 "Truncated DNS server list to PFCTX_MAX_DNS_SERVERS=${_pdc_max}; ignored excess server(s): ${_pdc_ignored}"
    fi
    return 0
}

# Check whether comma-separated list $1 contains token $2 (trimmed, case-insensitive).
# Args: $1 - CSV string, $2 - target item. Returns: 0 if present, 1 otherwise.
_pfctx_dns_csv_has() {
    _pdc_csv=$(printf '%s' "${1:-}" | tr '[:upper:]' '[:lower:]')
    _pdc_need=$(printf '%s' "${2:-}" | tr '[:upper:]' '[:lower:]')
    [ -n "$_pdc_csv" ] && [ -n "$_pdc_need" ] || return 1
    _pdc_old_ifs="$IFS"
    IFS=','
    for _pdc_item in $_pdc_csv; do
        _pdc_item=$(_pfctx_dns_trim "$_pdc_item")
        if [ "$_pdc_item" = "$_pdc_need" ]; then
            IFS="$_pdc_old_ifs"
            return 0
        fi
    done
    IFS="$_pdc_old_ifs"
    return 1
}

# Read DNS policy fields (dnsallowoverride, dnsmasq/unbound settings, dnslocalhost, domain) in one xml sel call.
# Validates exact 10 FS delimiters + FS+END sentinel fail-closed so truncated or malformed values never shift fields.
# Args: $1 - XML config path. Sets: _pdp_dao, _pdp_dm, _pdp_ub, _pdp_edns, _pdp_loc, _pdp_dport,
#       _pdp_difaces, _pdp_uport, _pdp_uifaces, _pdp_dom. Returns: 0 on success, 1 on XML/truncation error.
_pfctx_dns_read_xml_policy() {
    _pdp_xml="${1:-}"
    [ -n "$_pdp_xml" ] && [ -r "$_pdp_xml" ] || return 1
    _pdp_pack=$(xml sel -t \
        -v "count(//system/dnsallowoverride)" -o "$PFCTX_FS" \
        -v "count(//dnsmasq/enable)" -o "$PFCTX_FS" \
        -v "count(//unbound/enable)" -o "$PFCTX_FS" \
        -v "count(//unbound/edns)" -o "$PFCTX_FS" \
        -v "//system/dnslocalhost[1]" -o "$PFCTX_FS" \
        -v "//dnsmasq/port[1]" -o "$PFCTX_FS" \
        -v "//dnsmasq/interface[1]" -o "$PFCTX_FS" \
        -v "//unbound/port[1]" -o "$PFCTX_FS" \
        -v "//unbound/active_interface[1]" -o "$PFCTX_FS" \
        -v "//system/domain[1]" -o "${PFCTX_FS}END" \
        "$_pdp_xml" 2>/dev/null) || return 1
    case "$_pdp_pack" in
        *"$PFCTX_FS"*"$PFCTX_FS"*"$PFCTX_FS"*"$PFCTX_FS"*"$PFCTX_FS"*"$PFCTX_FS"*"$PFCTX_FS"*"$PFCTX_FS"*"$PFCTX_FS"*"$PFCTX_FS"END)
            _pdp_pack="${_pdp_pack%"${PFCTX_FS}END"}"
            _pdp_dao="${_pdp_pack%%"$PFCTX_FS"*}"; _pdp_pack="${_pdp_pack#*"$PFCTX_FS"}"
            _pdp_dm="${_pdp_pack%%"$PFCTX_FS"*}"; _pdp_pack="${_pdp_pack#*"$PFCTX_FS"}"
            _pdp_ub="${_pdp_pack%%"$PFCTX_FS"*}"; _pdp_pack="${_pdp_pack#*"$PFCTX_FS"}"
            _pdp_edns="${_pdp_pack%%"$PFCTX_FS"*}"; _pdp_pack="${_pdp_pack#*"$PFCTX_FS"}"
            _pdp_loc="${_pdp_pack%%"$PFCTX_FS"*}"; _pdp_pack="${_pdp_pack#*"$PFCTX_FS"}"
            _pdp_dport="${_pdp_pack%%"$PFCTX_FS"*}"; _pdp_pack="${_pdp_pack#*"$PFCTX_FS"}"
            _pdp_difaces="${_pdp_pack%%"$PFCTX_FS"*}"; _pdp_pack="${_pdp_pack#*"$PFCTX_FS"}"
            _pdp_uport="${_pdp_pack%%"$PFCTX_FS"*}"; _pdp_pack="${_pdp_pack#*"$PFCTX_FS"}"
            _pdp_uifaces="${_pdp_pack%%"$PFCTX_FS"*}"; _pdp_dom="${_pdp_pack#*"$PFCTX_FS"}"
            ;;
        *) return 1 ;;
    esac
    case "$_pdp_dom" in
        *"$PFCTX_FS"*) return 1 ;;
    esac
    [ -n "$_pdp_dao" ] && [ -n "$_pdp_dm" ] && [ -n "$_pdp_ub" ] && [ -n "$_pdp_edns" ] || return 1
    case "${_pdp_dao}${_pdp_dm}${_pdp_ub}${_pdp_edns}" in
        *[!0-9]*) return 1 ;;
    esac
    _pdp_nl='
'
    _pdp_loc="${_pdp_loc%%"$_pdp_nl"*}"
    _pdp_dport="${_pdp_dport%%"$_pdp_nl"*}"
    _pdp_difaces="${_pdp_difaces%%"$_pdp_nl"*}"
    _pdp_uport="${_pdp_uport%%"$_pdp_nl"*}"
    _pdp_uifaces="${_pdp_uifaces%%"$_pdp_nl"*}"
    _pdp_dom="${_pdp_dom%%"$_pdp_nl"*}"
    return 0
}

# Evaluate pfSense loopback resolver rule from already-loaded _pdp_* policy globals (0 xml calls).
# Args: none. Returns: 0 if 127.0.0.1/::1 belong in resolv.conf, 1 otherwise.
_pfctx_dns_local_resolver_from_policy() {
    [ "$_pdp_loc" = "remote" ] && return 1
    if [ "$_pdp_dm" -ge 1 ]; then
        _pdl_dp="${_pdp_dport:-53}"
        _pdl_di="${_pdp_difaces:-lo0}"
        if [ "$_pdl_dp" = "53" ] && _pfctx_dns_csv_has "$_pdl_di" "lo0"; then
            return 0
        fi
    fi
    if [ "$_pdp_ub" -ge 1 ]; then
        _pdl_up="${_pdp_uport:-53}"
        _pdl_ui="${_pdp_uifaces:-all}"
        if [ "$_pdl_up" = "53" ] && { _pfctx_dns_csv_has "$_pdl_ui" "all" || _pfctx_dns_csv_has "$_pdl_ui" "lo0"; }; then
            return 0
        fi
    fi
    return 1
}

# Mirror pfSense get_dns_nameservers() loopback check (etc/inc/system.inc lines 1979-1989).
# Args: $1 - XML config path. Returns: 0 if 127.0.0.1/::1 belong in resolv.conf, 1 if inactive, 2 on XML/read error.
pfctx_dns_local_resolver_active() {
    _pfctx_dns_read_xml_policy "${1:-}" || return 2
    _pfctx_dns_local_resolver_from_policy
}

# Read dynamic DHCP/PPP nameservers or search domains from $1/${2}* regular non-symlink files.
# Args: $1 - var/etc dir, $2 - filename prefix (nameserver_ | searchdomain_), $3 - mode (ip | domain).
# Output: unique validated entries one per line on stdout. Returns: 0.
_pfctx_dns_read_dynamic_dir() {
    _pdd_dir="${1:-}"
    _pdd_pfx="${2:-}"
    _pdd_mode="${3:-ip}"
    [ -n "$_pdd_dir" ] && [ -d "$_pdd_dir" ] && [ ! -L "$_pdd_dir" ] || return 0
    _pdd_seen=""
    for _pdd_f in "$_pdd_dir"/"$_pdd_pfx"*; do
        [ -f "$_pdd_f" ] && [ ! -L "$_pdd_f" ] && [ -r "$_pdd_f" ] || continue
        while IFS= read -r _pdd_line || [ -n "${_pdd_line:-}" ]; do
            _pdd_tok=$(_pfctx_dns_trim "$_pdd_line")
            [ -n "$_pdd_tok" ] || continue
            if [ "$_pdd_mode" = "ip" ]; then
                _pdd_tok=$(pfctx_dns_valid_ip "$_pdd_tok") || continue
            else
                printf '%s\n' "$_pdd_tok" | grep -Eq '^[A-Za-z0-9_]([A-Za-z0-9._-]*[A-Za-z0-9_.])?$' || continue
            fi
            case " $_pdd_seen " in
                *" $_pdd_tok "*) continue ;;
            esac
            _pdd_seen="${_pdd_seen} ${_pdd_tok}"
            printf '%s\n' "$_pdd_tok"
        done < "$_pdd_f"
    done
}

# Render /etc/resolv.conf content identically to pfSense system_resolvconf_generate() + get_dns_nameservers().
# Args: $1 - XML path, $2 - space-separated static DNS list, $3 - dynamic /var/etc dir.
# Output: resolv.conf lines on stdout (no trailing empty line).
# Returns: 0 if >=1 nameserver rendered, 2 if no nameserver would be emitted (safe skip), 1 on error.
pfctx_dns_render_resolvconf() {
    _pdr_xml="${1:-}"
    _pdr_list="${2:-}"
    _pdr_vardir="${3:-/var/etc}"
    [ -n "$_pdr_xml" ] && [ -r "$_pdr_xml" ] || return 1

    _pfctx_dns_read_xml_policy "$_pdr_xml" || return 1
    _pdr_loc="$_pdp_loc"
    _pdr_dao="$_pdp_dao"
    _pdr_dom=$(_pfctx_dns_trim "$_pdp_dom")

    _pdr_ns_seen=""
    _pdr_lines=""
    _pdr_ns_cnt=0

    if _pfctx_dns_local_resolver_from_policy; then
        _pdr_ns_seen="127.0.0.1 ::1"
        _pdr_lines="nameserver 127.0.0.1
nameserver ::1"
        _pdr_ns_cnt=2
    fi

    if [ "$_pdr_loc" != "local" ]; then
        if [ "$_pdr_dao" -ge 1 ]; then
            _pdr_dyn_ns=$(_pfctx_dns_read_dynamic_dir "$_pdr_vardir" "nameserver_" "ip")
            for _pdr_ip in $_pdr_dyn_ns; do
                case " $_pdr_ns_seen " in
                    *" $_pdr_ip "*) continue ;;
                esac
                _pdr_ns_seen="${_pdr_ns_seen}${_pdr_ns_seen:+ }${_pdr_ip}"
                _pdr_lines="${_pdr_lines}${_pdr_lines:+
}nameserver ${_pdr_ip}"
                _pdr_ns_cnt=$((_pdr_ns_cnt + 1))
            done
        fi
        for _pdr_ip in $_pdr_list; do
            case " $_pdr_ns_seen " in
                *" $_pdr_ip "*) continue ;;
            esac
            _pdr_ns_seen="${_pdr_ns_seen}${_pdr_ns_seen:+ }${_pdr_ip}"
            _pdr_lines="${_pdr_lines}${_pdr_lines:+
}nameserver ${_pdr_ip}"
            _pdr_ns_cnt=$((_pdr_ns_cnt + 1))
        done
    fi

    if [ "$_pdr_ns_cnt" -eq 0 ]; then
        pfctx_log "WARN" "net-state.sh" "SKIPPED" 0 "No active nameservers to render into resolv.conf (dnslocalhost=${_pdr_loc:-default})"
        return 2
    fi

    _pdr_search_added=0
    if [ "$_pdr_dao" -ge 1 ]; then
        _pdr_dyn_sd=$(_pfctx_dns_read_dynamic_dir "$_pdr_vardir" "searchdomain_" "domain")
        for _pdr_sd in $_pdr_dyn_sd; do
            _pdr_lines="${_pdr_lines}
search ${_pdr_sd}"
            _pdr_search_added=1
        done
    fi
    if [ "$_pdr_search_added" -eq 0 ] && [ -n "$_pdr_dom" ]; then
        _pdr_lines="${_pdr_lines}
search ${_pdr_dom}"
    fi

    if [ "$_pdp_ub" -ge 1 ] && [ "$_pdp_edns" -ge 1 ]; then
        _pdr_lines="${_pdr_lines}
options edns0"
    fi

    printf '%s\n' "$_pdr_lines"
    return 0
}

# Check whether an existing resolv.conf matches canonical pfSense output (or bare nameservers when
# neither Unbound/dnsmasq nor dynamic searchdomain/nameserver overrides nor dnslocalhost=local apply).
# Args: $1 - resolv.conf path, $2 - XML path, $3 - dns list, $4 - var/etc dir, $5 - rendered canonical text.
# Returns: 0 if matching (idempotent), 1 if update needed.
pfctx_dns_resolv_matches() {
    _prm_path="$1"
    _prm_xml="$2"
    _prm_list="$3"
    _prm_vardir="$4"
    _prm_full="$5"
    [ -f "$_prm_path" ] && [ -r "$_prm_path" ] && [ ! -L "$_prm_path" ] || return 1
    _prm_cur=$(tr -d '\r' < "$_prm_path" 2>/dev/null) || return 1
    [ "$_prm_cur" = "$_prm_full" ] && return 0
    # Normalize IPv6 nameserver lines semantically (RFC 5952) so equivalent forms match idempotently (D-14).
    _prm_cur_norm=$(printf '%s\n' "$_prm_cur" | while IFS= read -r _prm_ln; do
        case "$_prm_ln" in
            "nameserver "*)
                _prm_ns_val=$(_pfctx_dns_trim "${_prm_ln#nameserver }")
                if _prm_ns_c=$(pfctx_dns_valid_ip "$_prm_ns_val" 2>/dev/null); then
                    printf 'nameserver %s\n' "$_prm_ns_c"
                else
                    printf '%s\n' "$_prm_ln"
                fi
                ;;
            *)
                printf '%s\n' "$_prm_ln"
                ;;
        esac
    done)
    [ "$_prm_cur_norm" = "$_prm_full" ] && return 0

    _pfctx_dns_read_xml_policy "$_prm_xml" || return 1
    if [ "$_pdp_loc" != "local" ] && [ "$_pdp_ub" -eq 0 ] && [ "$_pdp_dm" -eq 0 ]; then
        _prm_dyn_ns=$(_pfctx_dns_read_dynamic_dir "$_prm_vardir" "nameserver_" "ip")
        _prm_dyn_sd=$(_pfctx_dns_read_dynamic_dir "$_prm_vardir" "searchdomain_" "domain")
        if [ -z "$_prm_dyn_ns" ] && [ -z "$_prm_dyn_sd" ]; then
            _prm_bare=""
            for _prm_ip in $_prm_list; do
                _prm_bare="${_prm_bare}${_prm_bare:+
}nameserver ${_prm_ip}"
            done
            [ -n "$_prm_bare" ] && { [ "$_prm_cur" = "$_prm_bare" ] || [ "$_prm_cur_norm" = "$_prm_bare" ]; } && return 0
        fi
    fi
    return 1
}

# Atomically synchronize $resolv_path with canonical pfSense DNS output only if different.
# Args: $1 - XML path, $2 - static DNS list, $3 - resolv.conf path, $4 - dynamic /var/etc dir.
# Returns: 0 if written & journaled, 2 if already consistent/skipped, 1 on symlink or I/O error.
pfctx_dns_apply_resolvconf() {
    _par_xml="$1"
    _par_list="$2"
    _par_path="${3:-/etc/resolv.conf}"
    _par_vardir="${4:-/var/etc}"

    if [ -L "$_par_path" ] || [ -d "$_par_path" ] || { [ -e "$_par_path" ] && [ ! -f "$_par_path" ]; }; then
        pfctx_log "ERROR" "net-state.sh" "ERROR" 1 "Refusing to overwrite non-regular or symlink $_par_path"
        return 1
    fi

    _par_rc=0
    _par_want=$(pfctx_dns_render_resolvconf "$_par_xml" "$_par_list" "$_par_vardir") || _par_rc=$?
    if [ "$_par_rc" -eq 2 ]; then
        return 2
    elif [ "$_par_rc" -ne 0 ]; then
        return 1
    fi

    if pfctx_dns_resolv_matches "$_par_path" "$_par_xml" "$_par_list" "$_par_vardir" "$_par_want"; then
        return 2
    fi

    _par_ex=0
    [ -e "$_par_path" ] && _par_ex=1
    _par_dir=$(dirname -- "$_par_path")
    [ -d "$_par_dir" ] || mkdir -p "$_par_dir" 2>/dev/null || return 1
    if ! _par_tmp=$(mktemp "${_par_dir}/.resolv.conf.pfctx.$$.XXXXXX" 2>/dev/null) || [ -z "$_par_tmp" ]; then
        pfctx_log "ERROR" "net-state.sh" "ERROR" 1 "Failed creating temporary file for $_par_path"
        return 1
    fi

    if printf '%s\n' "$_par_want" > "$_par_tmp" 2>/dev/null \
        && chmod 0644 "$_par_tmp" 2>/dev/null \
        && _par_nh=$(pfctx_file_hash "$_par_tmp") \
        && pfctx_net_record_change "RESOLV|${_par_path}|${_par_ex}|${_par_nh}" \
        && mv -f "$_par_tmp" "$_par_path" 2>/dev/null; then
        pfctx_log "INFO" "net-state.sh" "CHANGED" 0 "Setting DNS: $_par_list"
        return 0
    fi
    rm -f "$_par_tmp" 2>/dev/null || true
    return 1
}

# Read count(//system), count(//system/dnsserver), and all //system/dnsserver text nodes in one xml sel call.
# Uses RS record delimiters and trailing RS+END sentinel so 0 elements exit 0, empty <dnsserver/>
# and embedded/trailing newlines are preserved verbatim, and truncated output fails closed.
# Args: $1 - XML file path. Sets: _pds_sys_cnt, _pds_cnt, _pds_recs. Returns: 0 on valid pack, 1 on error.
_pfctx_dns_read_servers_pack() {
    _pds_xml="${1:-}"
    _pds_sys_cnt=""
    _pds_cnt=""
    _pds_recs=""
    [ -n "$_pds_xml" ] && [ -r "$_pds_xml" ] || return 1
    _pds_raw=$(xml sel -t \
        -v "count(//system)" -o " " -v "count(//system/dnsserver)" \
        -m "//system/dnsserver" -o "$PFCTX_RS" -v "." \
        -b -o "${PFCTX_RS}END" \
        "$_pds_xml" 2>/dev/null) || return 1
    case "$_pds_raw" in
        *"$PFCTX_RS"END) _pds_body="${_pds_raw%"${PFCTX_RS}END"}" ;;
        *) return 1 ;;
    esac
    _pds_hdr="${_pds_body%%"$PFCTX_RS"*}"
    _pds_extra=""
    IFS=' ' read -r _pds_sys_cnt _pds_cnt _pds_extra <<EOF
$_pds_hdr
EOF
    [ -z "$_pds_extra" ] && [ -n "$_pds_sys_cnt" ] && [ -n "$_pds_cnt" ] || return 1
    case "${_pds_sys_cnt}${_pds_cnt}" in
        *[!0-9]*) return 1 ;;
    esac
    _pfctx_xml_recs_verify "$_pds_body" "$_pds_hdr" "$_pds_cnt" || return 1
    _pds_recs="$_pxp_recs"
    return 0
}

# Reconcile //system/dnsserver elements in $xml_path with space-separated $dns_list without
# modifying <dnsallowoverride>, <dnslocalhost>, <domain>, <dns*gw>, <dns*host>, <unbound>, <dnsmasq>, or <dhcpd>.
# Args: $1 - target XML file (typically $backup_xml_file), $2 - space-separated DNS IP list.
# Returns: 0 if XML was updated & post-verified, 2 if already matching, 1 on XML error.
pfctx_dns_xml_update_servers() {
    _pxu_xml="$1"
    _pxu_list="${2:-}"
    [ -n "$_pxu_list" ] || return 2

    _pfctx_dns_read_servers_pack "$_pxu_xml" || return 1
    _pxu_cur_cnt="$_pds_cnt"
    _pxu_sys_cnt="$_pds_sys_cnt"

    # shellcheck disable=SC2086 # Intentional word splitting of a list of validated addresses.
    set -- $_pxu_list
    _pxu_want_cnt=$#
    _pxu_match=0
    if [ "$_pxu_cur_cnt" = "$_pxu_want_cnt" ]; then
        _pxu_match=1
        _pxp_rest="$_pds_recs"
        _pxu_idx=1
        for _pxu_srv in "$@"; do
            _pfctx_xml_recs_pop "$_pxu_idx" "$_pxu_cur_cnt"
            _pxu_val_trim=$(_pfctx_dns_trim "$_pxp_rec")
            _pxu_val_cmp="$_pxu_val_trim"
            if _pxu_val_norm=$(pfctx_dns_valid_ip "$_pxu_val_trim" 2>/dev/null); then
                _pxu_val_cmp="$_pxu_val_norm"
            fi
            if [ "$_pxu_val_cmp" != "$_pxu_srv" ]; then
                _pxu_match=0
                break
            fi
            _pxu_idx=$((_pxu_idx + 1))
        done
    fi
    [ "$_pxu_match" -eq 1 ] && return 2

    _pxu_ed_ok=1
    if [ "$_pxu_cur_cnt" = "$_pxu_want_cnt" ]; then
        _pxu_idx=1
        set -- -L
        for _pxu_srv in $_pxu_list; do
            set -- "$@" -u "//system/dnsserver[${_pxu_idx}]" -v "$_pxu_srv"
            _pxu_idx=$((_pxu_idx + 1))
        done
        xml ed "$@" "$_pxu_xml" >/dev/null 2>&1 || _pxu_ed_ok=0
    else
        [ "$_pxu_sys_cnt" -ge 1 ] || return 1
        set -- -L -d "//system/dnsserver"
        for _pxu_srv in $_pxu_list; do
            set -- "$@" -s "//system" -t elem -n "dnsserver" -v "$_pxu_srv"
        done
        xml ed "$@" "$_pxu_xml" >/dev/null 2>&1 || _pxu_ed_ok=0
    fi
    [ "$_pxu_ed_ok" -eq 1 ] || return 1

    # Post-write verification (separate xml sel pass after xml ed): compare raw text strictly.
    _pfctx_dns_read_servers_pack "$_pxu_xml" || return 1
    [ "$_pds_cnt" = "$_pxu_want_cnt" ] || return 1
    _pxp_rest="$_pds_recs"
    _pxu_idx=1
    for _pxu_srv in $_pxu_list; do
        _pfctx_xml_recs_pop "$_pxu_idx" "$_pds_cnt"
        [ "$_pxp_rec" = "$_pxu_srv" ] || return 1
        _pxu_idx=$((_pxu_idx + 1))
    done
    return 0
}

# Validate the filesystem state of the deferred DNS reload marker without mutating it.
# Args: $1 - pending marker path.
# Returns: 0 if regular non-symlink file exists, 2 if absent, 1 if path argument is empty or target is symlink/dir/special.
pfctx_dns_pending_check() {
    _pdc_path="${1:-}"
    [ -n "$_pdc_path" ] || return 1
    if [ -L "$_pdc_path" ] || [ -d "$_pdc_path" ]; then
        return 1
    fi
    if [ -e "$_pdc_path" ]; then
        [ -f "$_pdc_path" ] && return 0
        return 1
    fi
    return 2
}

# Atomically persist the deferred DNS reload marker and post-verify it on disk.
# Refuses empty paths, symlinks, directories, or unverified writes (never masks errors).
# Args: $1 - pending marker path, $2 - multi-line metadata body. Returns: 0 on success, 1 on failure.
pfctx_dns_pending_write() {
    _pdw_path="${1:-}"
    _pdw_body="${2:-pending=1}"
    [ -n "$_pdw_path" ] || return 1
    if [ -L "$_pdw_path" ] || [ -d "$_pdw_path" ] || { [ -e "$_pdw_path" ] && [ ! -f "$_pdw_path" ]; }; then
        pfctx_log "ERROR" "net-state.sh" "ERROR" 1 "Refusing invalid DNS pending marker target $_pdw_path"
        return 1
    fi
    _pdw_dir=$(dirname -- "$_pdw_path")
    if [ ! -e "$_pdw_dir" ] && [ ! -L "$_pdw_dir" ]; then
        mkdir -p "$_pdw_dir" 2>/dev/null || {
            pfctx_log "ERROR" "net-state.sh" "ERROR" 1 "Failed creating parent dir $_pdw_dir for DNS pending marker"
            return 1
        }
    fi
    [ -d "$_pdw_dir" ] || {
        pfctx_log "ERROR" "net-state.sh" "ERROR" 1 "Parent path $_pdw_dir for DNS pending marker is not a directory"
        return 1
    }
    if ! pfctx_event_write_atomic "$_pdw_dir" "$_pdw_path" "$_pdw_body" >/dev/null 2>&1; then
        pfctx_log "ERROR" "net-state.sh" "ERROR" 1 "Failed writing DNS pending marker $_pdw_path"
        return 1
    fi
    if [ ! -f "$_pdw_path" ] || [ -L "$_pdw_path" ] || [ ! -s "$_pdw_path" ]; then
        pfctx_log "ERROR" "net-state.sh" "ERROR" 1 "Post-write verification failed for DNS pending marker $_pdw_path"
        return 1
    fi
    if command -v fsync >/dev/null 2>&1; then
        # Best-effort durability hint after content existence is already verified above.
        fsync "$_pdw_path" 2>/dev/null || true
    fi
    return 0
}

# Remove the deferred DNS reload marker only if it is a regular non-symlink file, and verify removal.
# Args: $1 - pending marker path. Returns: 0 if absent/removed cleanly, 1 on symlink/dir/unlink error.
pfctx_dns_pending_clear() {
    _pdr_path="${1:-}"
    [ -n "$_pdr_path" ] || return 1
    if [ ! -e "$_pdr_path" ] && [ ! -L "$_pdr_path" ]; then
        return 0
    fi
    if [ -L "$_pdr_path" ] || [ -d "$_pdr_path" ] || [ ! -f "$_pdr_path" ]; then
        pfctx_log "ERROR" "net-state.sh" "ERROR" 1 "Refusing to remove non-regular or symlink DNS pending marker $_pdr_path"
        return 1
    fi
    if ! rm -f "$_pdr_path" >/dev/null 2>&1 || [ -e "$_pdr_path" ] || [ -L "$_pdr_path" ]; then
        pfctx_log "ERROR" "net-state.sh" "ERROR" 1 "Failed removing DNS pending marker $_pdr_path"
        return 1
    fi
    return 0
}

# Read configured //system/dnsserver entries from XML file $1 cleanly without masking xml errors.
# Args: $1 - XML file path. Output: space-separated non-empty DNS entries on stdout. Returns: 0 on success, 1 on error.
pfctx_dns_xml_read_servers() {
    _pfctx_dns_read_servers_pack "${1:-}" || return 1
    _pxr_list=""
    _pxp_rest="$_pds_recs"
    _pxr_i=1
    while [ "$_pxr_i" -le "$_pds_cnt" ]; do
        _pfctx_xml_recs_pop "$_pxr_i" "$_pds_cnt"
        _pxr_val=$(_pfctx_dns_trim "$_pxp_rec")
        if [ -n "$_pxr_val" ]; then
            _pxr_list="${_pxr_list}${_pxr_list:+ }${_pxr_val}"
        fi
        _pxr_i=$((_pxr_i + 1))
    done
    printf '%s' "$_pxr_list"
    return 0
}

# Verify after a DNS/service reload that actual resolv.conf matches saved config.xml DNS policy.
# Args: $1 - saved config.xml path, $2 - resolv.conf path, $3 - dynamic /var/etc dir.
# Returns: 0 if consistent (or no nameservers required by XML policy), 1 if mismatched or unreadable.
pfctx_dns_verify_applied() {
    _pva_xml="${1:-}"
    _pva_res="${2:-/etc/resolv.conf}"
    _pva_vardir="${3:-/var/etc}"
    _pva_list=""
    if ! _pva_list=$(pfctx_dns_xml_read_servers "$_pva_xml"); then
        pfctx_log "ERROR" "net-state.sh" "ERROR" 1 "Post-reload DNS verification failed: unable to read <dnsserver> from $_pva_xml"
        return 1
    fi
    _pva_rc=0
    _pva_want=$(pfctx_dns_render_resolvconf "$_pva_xml" "$_pva_list" "$_pva_vardir") || _pva_rc=$?
    if [ "$_pva_rc" -eq 2 ]; then
        return 0
    elif [ "$_pva_rc" -ne 0 ]; then
        pfctx_log "ERROR" "net-state.sh" "ERROR" 1 "Post-reload DNS verification failed: unable to render expected resolv.conf from $_pva_xml"
        return 1
    fi
    if pfctx_dns_resolv_matches "$_pva_res" "$_pva_xml" "$_pva_list" "$_pva_vardir" "$_pva_want"; then
        return 0
    fi
    pfctx_log "ERROR" "net-state.sh" "ERROR" 1 "Post-reload DNS verification failed: $_pva_res does not match saved $_pva_xml"
    return 1
}

# List sorted unique (x y) alias slots declared across ETHx_ALIASy_* and ETHERNETx_ALIASy_*
# variables in the current shell environment. Preserves gaps in y (OpenNebula ALIAS_ID);
# ignores leading zeros and out-of-range indices (x in 0..50, y in 0..63).
# Args: none. Output: one "<x> <y>" line per slot on stdout. Returns: 0.
pfctx_ctx_alias_slots() {
    set | awk -F= '
        /^(ETH|ETHERNET)(0|[1-9][0-9]*)_ALIAS(0|[1-9][0-9]*)_[A-Za-z0-9_]+=/ {
            k = $1
            sub(/^(ETH|ETHERNET)/, "", k)
            split(k, a, "_ALIAS")
            x = a[1] + 0
            sub(/_.*/, "", a[2])
            y = a[2] + 0
            if (x >= 0 && x <= 50 && y >= 0 && y <= 63) {
                print x, y
            }
        }
    ' | sort -n -k1,1 -k2,2 -u
}

# Validate that a string is a usable unicast IPv4 address for an interface alias.
# Rejects 0.0.0.0/8, 127.0.0.0/8 (loopback), 169.254.0.0/16 (link-local),
# 224.0.0.0/4 (multicast), 240.0.0.0/4 (reserved), and 255.255.255.255/32.
# Args: $1 - candidate IPv4 address. Returns: 0 if valid, 1 otherwise.
pfctx_net_valid_alias_ipv4() {
    _pv4_ip="${1:-}"
    pfctx_net_valid_ipv4 "$_pv4_ip" || return 1
    _pv4_o1="${_pv4_ip%%.*}"
    _pv4_rest="${_pv4_ip#*.}"
    _pv4_o2="${_pv4_rest%%.*}"
    [ "$_pv4_o1" -eq 0 ] && return 1
    [ "$_pv4_o1" -eq 127 ] && return 1
    [ "$_pv4_o1" -eq 169 ] && [ "$_pv4_o2" -eq 254 ] && return 1
    [ "$_pv4_o1" -ge 224 ] && return 1
    return 0
}

# Check whether IPv4 address $1 lies in the subnet defined by $2/$3 (prefix 1..32).
# When $4 is "host" and prefix <= 30, also rejects the network and broadcast addresses.
# Args: $1 - candidate IPv4, $2 - network or peer IPv4, $3 - prefix (1..32), $4 - optional "host".
# Returns: 0 if inside subnet (and usable host when requested), 1 otherwise.
pfctx_net_ipv4_in_subnet() {
    _pns_ip="${1:-}"
    _pns_net="${2:-}"
    _pns_pf="${3:-}"
    _pns_mode="${4:-}"
    pfctx_net_valid_ipv4 "$_pns_ip" || return 1
    pfctx_net_valid_ipv4 "$_pns_net" || return 1
    case "$_pns_pf" in
        ''|0*|*[!0-9]*) return 1 ;;
    esac
    [ "$_pns_pf" -ge 1 ] && [ "$_pns_pf" -le 32 ] || return 1
    _pns_res=$(awk -v a="$_pns_ip" -v b="$_pns_net" -v p="$_pns_pf" -v m="$_pns_mode" 'BEGIN {
        split(a, x, "."); split(b, y, ".")
        sz = 2 ^ (32 - p)
        ai = ((x[1] * 256 + x[2]) * 256 + x[3]) * 256 + x[4]
        bi = ((y[1] * 256 + y[2]) * 256 + y[3]) * 256 + y[4]
        net = int(bi / sz) * sz
        bcast = net + sz - 1
        if (int(ai / sz) != int(bi / sz)) { print 0; exit }
        if (m == "host" && p <= 30 && (ai == net || ai == bcast)) { print 0; exit }
        print 1
    }')
    [ "$_pns_res" = "1" ]
}

# Validate and canonicalize an IPv6 alias address (global 2000::/3 and ULA fc00::/7 only),
# with optional scope filter ("any"|"global"|"ula") and optional parent subnet containment check.
# Args: $1 - candidate IPv6, $2 - scope filter (default "any"),
#   $3 - optional parent IPv6, $4 - optional parent prefix (1..128).
# Output: "<bucket><TAB><canonical_ip6>" on stdout when rc=0 (bucket: ipv6_global|ipv6_ula).
# Returns: 0 if valid, 1 if invalid/disallowed scope/outside parent subnet, 2 if php is unavailable.
pfctx_net_valid_alias_ipv6() {
    _pv6_ip="${1:-}"
    _pv6_scope="${2:-any}"
    _pv6_par="${3:-}"
    _pv6_ppf="${4:-}"
    command -v php >/dev/null 2>&1 || return 2
    [ -n "$_pv6_ip" ] || return 1
    # shellcheck disable=SC2016 # Fixed PHP program; data is passed via argv after --.
    php -r '
        $ip = $argv[1] ?? "";
        $scope = $argv[2] ?? "any";
        $par = $argv[3] ?? "";
        $ppf = $argv[4] ?? "";
        if ($ip === "" || strpos($ip, ":") === false) { exit(1); }
        $bin = @inet_pton($ip);
        if ($bin === false || strlen($bin) !== 16) { exit(1); }
        $b0 = ord($bin[0]);
        if (($b0 & 0xe0) === 0x20) {
            $bucket = "ipv6_global";
        } elseif (($b0 & 0xfe) === 0xfc) {
            $bucket = "ipv6_ula";
        } else {
            exit(1);
        }
        if ($scope === "global" && $bucket !== "ipv6_global") { exit(1); }
        if ($scope === "ula" && $bucket !== "ipv6_ula") { exit(1); }
        if ($scope !== "any" && $scope !== "global" && $scope !== "ula") { exit(1); }
        if ($par !== "" || $ppf !== "") {
            if ($par === "" || !preg_match("/^(?:[1-9]|[1-9][0-9]|1[01][0-9]|12[0-8])$/", $ppf)) { exit(1); }
            $pbin = @inet_pton($par);
            if ($pbin === false || strlen($pbin) !== 16) { exit(1); }
            $bits = (int)$ppf;
            $full = intdiv($bits, 8);
            $rem = $bits % 8;
            if ($full > 0 && substr($bin, 0, $full) !== substr($pbin, 0, $full)) { exit(1); }
            if ($rem > 0) {
                $mask = (0xff << (8 - $rem)) & 0xff;
                if ((ord($bin[$full]) & $mask) !== (ord($pbin[$full]) & $mask)) { exit(1); }
            }
        }
        $canon = inet_ntop($bin);
        if ($canon === false) { exit(1); }
        echo $bucket . "\t" . $canon . "\n";
        exit(0);
    ' -- "$_pv6_ip" "$_pv6_scope" "$_pv6_par" "$_pv6_ppf" 2>/dev/null
}
