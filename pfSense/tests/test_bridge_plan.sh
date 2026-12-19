#!/bin/sh
# =============================================================================
# Script: test_bridge_plan.sh
# Purpose: Isolated regression tests for BRIDGEn bridges part 1 (ContextOnly:
#   parsing, validation, reservation, config.xml generation, ownership file
#   intent/confirmed lifecycle, no live creation/reload/sysctl, rerun cleanup;
#   stage 7: removal without BRIDGEn (removing records) and the transit record of a
#   one-card swap (written with intent before the commit, SAVED/NOT_SAVED, reconciliation)).
# Inputs:
#   PFCTX_SRC_DIR (optional, defaults to repo root), PHP_BINARY, XMLSTARLET_BINARY,
#   PFCTX_CASE_JOBS (default 4).
# Outputs / Exit codes:
#   PASS/FAIL/SKIP per scenario and SUMMARY line; exits 0 when FAIL=0.
# Dependencies: tests/lib_common.sh, tests/lib_netmock.sh, php, xmlstarlet, md5sum, lockf or flock.
# Modified files: only its own mktemp directory (removed on exit).
# Side effects: none outside sandbox; all OS mutators are mocks.
# FreeBSD / pfSense specifics: ifconfig/netstat/route/sysctl/pfSsh.php/xml mocks
#   emulate pfSense CE 2.9.2 bridge XML and FreeBSD ifconfig bridge member output.
# =============================================================================
set -u

SCRIPT_DIR=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
# shellcheck source=tests/lib_common.sh
. "$SCRIPT_DIR/lib_common.sh"
# shellcheck source=tests/lib_netmock.sh
. "$SCRIPT_DIR/lib_netmock.sh"
REPO_DIR=$(CDPATH='' cd -- "$SCRIPT_DIR/.." && pwd)
SRC_DIR="${PFCTX_SRC_DIR:-$REPO_DIR}"

CONTEXT_ONLY="$SRC_DIR/etc/context.d/ContextOnly"
FIXTURE_XML="$SCRIPT_DIR/fixtures/config.xml"

PASS_COUNT=0
FAIL_COUNT=0
SKIP_COUNT=0

PHP_REAL=$(first_executable "${PHP_BINARY:-php}" php php8.3 /opt/pf/php-tools/extracted/usr/bin/php8.3 || true)
REAL_XMLSTARLET=$(first_executable "${XMLSTARLET_BINARY:-xmlstarlet}" xmlstarlet xml /opt/pf/php-tools/extracted/usr/bin/xmlstarlet || true)
REAL_MD5SUM=$(first_executable md5sum || true)
if [ -z "$PHP_REAL" ] || [ -z "$REAL_XMLSTARLET" ] || [ -z "$REAL_MD5SUM" ] || [ -z "$T_LOCK_BIN" ]; then
    report_case "0" "Dependencies (php, xmlstarlet, md5sum, lockf|flock)" "SKIP" "dependency_missing"
    echo "SUMMARY: PASS=$PASS_COUNT FAIL=$FAIL_COUNT SKIP=$SKIP_COUNT"
    exit 0
fi
for _req in "$CONTEXT_ONLY" "$FIXTURE_XML"; do
    if [ ! -f "$_req" ]; then
        report_case "0" "Project file $_req" "FAIL" "missing_required_file"
        echo "SUMMARY: PASS=$PASS_COUNT FAIL=1 SKIP=$SKIP_COUNT"
        exit 1
    fi
done

PFCTX_CASE_JOBS="${PFCTX_CASE_JOBS:-4}"
TMPDIR_ROOT=$(umask 077 && mktemp -d "${TMPDIR:-/tmp}/pfctx_bridge.XXXXXX")
trap 'rm -rf "$TMPDIR_ROOT"' EXIT
MOCK_BIN="$TMPDIR_ROOT/bin"
mkdir -p "$MOCK_BIN"

# Host guard (L2): pfSense files of the host that this suite must never create, remove or modify.
# The listing, the size/mtime/ctime of every path and the entries newer than the suite start are
# compared at the end; a difference is reported as a FAIL instead of a silent host leak. A pure read
# cannot be seen this way, so every PHP run and the DNS reload are pinned to the sandbox below.
# /tmp/config.cache is deliberately NOT guarded: pfSense itself rewrites it (an open web GUI on a public
# WAN is enough - scanners), so it would fail every run without a test involved.
HOST_GUARD_PATHS="/etc/inc /etc/version /etc/resolv.conf /etc/context.d /etc/ssh /cf/conf /var/etc
/tmp/config.lock /tmp/dhcpd.sh /tmp/rules.debug /usr/local/sbin/pfSsh.php
/usr/local/etc/rc.d/pfcontext.sh /var/log/context.log"
# Print the fingerprint of the guarded host paths; $1 - stamp file, entries newer than it are listed.
host_guard_fp() {
    for _hgf in $HOST_GUARD_PATHS; do
        if [ -e "$_hgf" ] || [ -L "$_hgf" ]; then
            printf '%s %s\n' "$_hgf" "$(stat -c '%s.%Y.%Z' "$_hgf" 2>/dev/null || stat -f '%z.%m.%c' "$_hgf" 2>/dev/null || echo '?')"
            [ -d "$_hgf" ] || continue
            find "$_hgf" -newer "$1" -print 2>/dev/null | head -n 20
        else
            printf '%s absent\n' "$_hgf"
        fi
    done
}
: > "$TMPDIR_ROOT/host.guard.start"
host_guard_fp "$TMPDIR_ROOT/host.guard.start" > "$TMPDIR_ROOT/host.guard.before"

netmock_install "$MOCK_BIN"

# Extend ifconfig mock to print IPv6 addresses (IP6=...) and bridge members (MEMBER=...)
# stored in the per-interface state file, while delegating mutations to the base netmock.
mv "$MOCK_BIN/ifconfig" "$MOCK_BIN/ifconfig.base"
cat > "$MOCK_BIN/ifconfig" <<EOF
#!/bin/sh
if [ "\$#" -eq 1 ] && [ "\$1" != "-l" ] && [ -n "\${MOCK_NET_DIR:-}" ] && [ -f "\$MOCK_NET_DIR/ifaces/\$1" ]; then
    "$MOCK_BIN/ifconfig.base" "\$1" || exit \$?
    _f="\$MOCK_NET_DIR/ifaces/\$1"
    sed -n 's/^IP6=//p' "\$_f" | while IFS= read -r _ip6; do
        printf '\tinet6 %s prefixlen 64\n' "\$_ip6"
    done
    sed -n 's/^MEMBER=//p' "\$_f" | while IFS='|' read -r _mem _mflags; do
        [ -n "\$_mflags" ] || _mflags="143<LEARNING,DISCOVER,AUTOEDGE,AUTOPTP>"
        printf '\tmember: %s flags=%s\n' "\$_mem" "\$_mflags"
    done
    exit 0
fi
# Member and STP commands on an existing bridge (stage 7, in-place change of an own bridge).
if [ "\$#" -eq 3 ] && [ -n "\${MOCK_NET_DIR:-}" ] && [ -f "\$MOCK_NET_DIR/ifaces/\$1" ]; then
    case "\$2" in
        addm|deletem|stp|-stp|proto)
            echo "ifconfig \$*" >> "\${IFACE_LOG:-/dev/null}"
            _f="\$MOCK_NET_DIR/ifaces/\$1"
            _tmp="\${_f}.tmp.\$\$"
            case "\$2" in
                addm) printf 'MEMBER=%s|%s\n' "\$3" "143<LEARNING,DISCOVER,AUTOEDGE,AUTOPTP>" >> "\$_f" ;;
                deletem) awk -v m="\$3" '!(\$0 == "MEMBER=" m || index(\$0, "MEMBER=" m "|") == 1)' "\$_f" > "\$_tmp" && mv "\$_tmp" "\$_f" ;;
                stp|-stp)
                    _fl="1c7<LEARNING,DISCOVER,STP,AUTOEDGE,PTP,AUTOPTP>"
                    [ "\$2" = "stp" ] || _fl="143<LEARNING,DISCOVER,AUTOEDGE,AUTOPTP>"
                    awk -v m="\$3" -v fl="\$_fl" '{ if (\$0 == "MEMBER=" m || index(\$0, "MEMBER=" m "|") == 1) print "MEMBER=" m "|" fl; else print }' "\$_f" > "\$_tmp" && mv "\$_tmp" "\$_f" ;;
                proto) : ;;
            esac
            exit 0
            ;;
    esac
fi
if [ "\$#" -eq 2 ] && [ "\$2" = "up" ] && [ -n "\${MOCK_NET_DIR:-}" ] && [ -f "\$MOCK_NET_DIR/ifaces/\$1" ]; then
    echo "ifconfig \$1 up" >> "\${IFACE_LOG:-/dev/null}"
    _f="\$MOCK_NET_DIR/ifaces/\$1"
    _tmp="\${_f}.tmp.\$\$"
    sed 's/^FLAGS=.*/FLAGS=UP/' "\$_f" > "\$_tmp" && mv "\$_tmp" "\$_f"
    exit 0
fi
exec "$MOCK_BIN/ifconfig.base" "\$@"
EOF
chmod +x "$MOCK_BIN/ifconfig"

cat > "$MOCK_BIN/xml" <<EOF
#!/bin/sh
if [ "\${1:-}" = "sel" ] && [ -n "\${MOCK_XML_FAIL_MATCH:-}" ]; then
    case "\$*" in *"\$MOCK_XML_FAIL_MATCH"*) exit 1 ;; esac
fi
if [ "\${1:-}" = "ed" ]; then
    echo "xml \$*" >> "\${XML_ED_LOG:-/dev/null}"
    # MOCK_SNAP_BRIDGES: the records file as it is when a bridge node is edited (stage 7 transit).
    case "\$*" in *bridged*)
        [ -z "\${MOCK_SNAP_BRIDGES:-}" ] || cat "\${PFCTX_BRIDGES_FILE:-/dev/null}" > "\$MOCK_SNAP_BRIDGES" 2>/dev/null || true ;;
    esac
    if [ -n "\${MOCK_CONCURRENT_EDIT_XML:-}" ] && [ -f "\$MOCK_CONCURRENT_EDIT_XML" ] && [ -n "\${MOCK_XML_FILE:-}" ] && [ -f "\$MOCK_XML_FILE" ]; then
        rm -f "\$MOCK_CONCURRENT_EDIT_XML"
        printf '\n<!-- concurrent WebGUI edit -->\n' >> "\$MOCK_XML_FILE"
    fi
fi
exec "$REAL_XMLSTARLET" "\$@"
EOF
cat > "$MOCK_BIN/php" <<EOF
#!/bin/sh
# -n: no php.ini of the host, so no auto_prepend_file (pfSense's config.inc on /tmp/config.cache), no
# include_path entry /etc/inc and no pfSense PHP extension.
exec "$PHP_REAL" -n -d auto_prepend_file= -d auto_append_file= "\$@"
EOF
cat > "$MOCK_BIN/$T_LOCK_TOOL" <<EOF
#!/bin/sh
exec "$T_LOCK_BIN" "\$@"
EOF
cat > "$MOCK_BIN/pfSsh.php" <<EOF
#!/bin/sh
echo "pfSsh.php \$*" >> "\${PFSSH_LOG:-/dev/null}"
if [ "\${1:-}" = "playback" ] && [ "\${2:-}" = "pfctxBridgeCreate" ]; then
    _bif="\${PFCTX_BRIDGE_IF:-}"
    [ -n "\$_bif" ] || { echo "PFCTX_BRIDGE:bad_request"; exit 1; }
    _mroles=\$("$REAL_XMLSTARLET" sel -t -v "//bridges/bridged[bridgeif='\${_bif}'][1]/members" "\${MOCK_XML_FILE:-}" 2>/dev/null || true)
    _enst=\$("$REAL_XMLSTARLET" sel -t -v "count(//bridges/bridged[bridgeif='\${_bif}'][1]/enablestp)" "\${MOCK_XML_FILE:-}" 2>/dev/null || echo 0)
    _mflags="143<LEARNING,DISCOVER,AUTOEDGE,AUTOPTP>"
    [ "\$_enst" = "1" ] && _mflags="1c7<LEARNING,DISCOVER,STP,AUTOEDGE,PTP,AUTOPTP>"
    _bf="\${MOCK_NET_DIR:?}/ifaces/\${_bif}"
    {
        printf 'MAC=58:9c:fc:10:00:01\n'
        printf 'FLAGS=UP\n'
        printf 'DESCR=\n'
    } > "\$_bf"
    grep -qx "\$_bif" "\${MOCK_NET_DIR}/if_order" 2>/dev/null || printf '%s\n' "\$_bif" >> "\${MOCK_NET_DIR}/if_order"
    _oifs=\$IFS; IFS=','
    for _r in \$_mroles; do
        IFS=\$_oifs
        _dev=\$("$REAL_XMLSTARLET" sel -t -v "//interfaces/\${_r}/if[1]" "\${MOCK_XML_FILE:-}" 2>/dev/null || true)
        [ -n "\$_dev" ] && printf 'MEMBER=%s|%s\n' "\$_dev" "\$_mflags" >> "\$_bf"
        IFS=','
    done
    IFS=\$_oifs
    echo "PFCTX_BRIDGE:ok"
    exit 0
fi
# Live bridge destroy (stage 7): the device disappears; MOCK_BR_DESTROY_FAIL=1 fails it.
if [ "\${1:-}" = "playback" ] && [ "\${2:-}" = "pfctxBridgeDestroy" ]; then
    [ "\${MOCK_BR_DESTROY_FAIL:-0}" != "1" ] || { echo "PFCTX_BRIDGE:destroy_failed"; exit 1; }
    rm -f "\${MOCK_NET_DIR:?}/ifaces/\${PFCTX_BRIDGE_IF:?}"
    echo "PFCTX_BRIDGE:ok"
    exit 0
fi
exit 0
EOF
cat > "$MOCK_BIN/rc.reload_all" <<'EOF'
#!/bin/sh
echo "rc.reload_all $*" >> "${PFSSH_LOG:-/dev/null}"
exit 0
EOF
cat > "$MOCK_BIN/dns-reload" <<'EOF'
#!/bin/sh
exit 0
EOF
# Tripwire for the pfSense DNS reload through /etc/inc: if PFCTX_DNS_RELOAD_CMD is ever missing, the
# reload must not reach the host's PHP API; it fails loudly and records the call.
cat > "$MOCK_BIN/dns-php-tripwire" <<'EOF'
#!/bin/sh
printf '%s\n' "FORBIDDEN dns php tripwire $*" >> "${FORBIDDEN_OPS_LOG:-/dev/null}"
exit 1
EOF
cat > "$MOCK_BIN/sysctl" <<'EOF'
#!/bin/sh
# Bridge filtering tunables are stateful (MOCK_SYSCTL_DIR, defaults pfil_bridge=0, pfil_member=1):
# reads are not logged, writes are logged to SYSCTL_LOG; MOCK_SYSCTL_FAIL="pfil_bridge pfil_member"
# fails the named writes. Any other sysctl call is forbidden.
case "$*" in
    "-n net.link.bridge.pfil_bridge"|"-n net.link.bridge.pfil_member")
        _k="${2##*.}"
        if [ -n "${MOCK_SYSCTL_DIR:-}" ] && [ -f "$MOCK_SYSCTL_DIR/$_k" ]; then
            cat "$MOCK_SYSCTL_DIR/$_k"
        elif [ "$_k" = pfil_bridge ]; then
            echo 0
        else
            echo 1
        fi
        exit 0
        ;;
    net.link.bridge.pfil_bridge=[01]|net.link.bridge.pfil_member=[01])
        echo "sysctl $*" >> "${SYSCTL_LOG:-/dev/null}"
        _k="${1%%=*}"; _k="${_k##*.}"
        case " ${MOCK_SYSCTL_FAIL:-} " in *" $_k "*) echo "sysctl: $_k: Operation not permitted" >&2; exit 1 ;; esac
        [ -z "${MOCK_SYSCTL_DIR:-}" ] || printf '%s\n' "${1#*=}" > "$MOCK_SYSCTL_DIR/$_k"
        exit 0
        ;;
esac
echo "sysctl $*" >> "${SYSCTL_LOG:-/dev/null}"
echo "FORBIDDEN sysctl $*" >> "${FORBIDDEN_OPS_LOG:-/dev/null}"
exit 0
EOF
cat > "$MOCK_BIN/netstat" <<'EOF'
#!/bin/sh
PATH="${T_SYS_PATH:-/usr/bin:/bin}"
echo "Routing tables"
echo "Internet:"
echo "Destination        Gateway            Netif"
if [ -f "${MOCK_ROUTES_FILE:-}" ]; then
    cat "$MOCK_ROUTES_FILE"
fi
if [ -f "${MOCK_ROUTES6_FILE:-}" ] && [ -s "${MOCK_ROUTES6_FILE:-}" ]; then
    echo ""
    echo "Internet6:"
    echo "Destination        Gateway            Netif"
    cat "$MOCK_ROUTES6_FILE"
fi
exit 0
EOF
chmod +x "$MOCK_BIN/xml" "$MOCK_BIN/php" "$MOCK_BIN/$T_LOCK_TOOL" \
    "$MOCK_BIN/pfSsh.php" "$MOCK_BIN/rc.reload_all" "$MOCK_BIN/dns-reload" \
    "$MOCK_BIN/sysctl" "$MOCK_BIN/netstat"

# Helpers
xsel() { "$REAL_XMLSTARLET" sel -t -v "$1" "$2" 2>/dev/null || true; }
file_md5() { "$REAL_MD5SUM" "$1" | awk '{print $1}'; }
count_lines() { [ -f "$1" ] || { echo 0; return; }; wc -l < "$1" | tr -d '[:space:]'; }
file_mode() { stat -c '%a' "$1" 2>/dev/null || stat -f '%Lp' "$1" 2>/dev/null; }

# Write pfSense config.xml fixture with optional interfaces and extra top-level sections.
# Args: $1 - output path, $2 - interfaces XML body, $3 - extra sections XML body.
write_xml() {
    _wx_out="$1"; _wx_if="${2:-}"; _wx_extra="${3:-}"
    {
        printf '<?xml version="1.0" encoding="utf-8"?>\n<pfsense>\n'
        printf '  <system>\n    <hostname>pfsense-br</hostname>\n    <domain>localdomain</domain>\n'
        printf '    <dnsserver>1.1.1.1</dnsserver>\n    <dnsallowoverride></dnsallowoverride>\n'
        # shellcheck disable=SC2016 # Literal bcrypt hash string in XML fixture.
        printf '    <user><name>admin</name><scope>system</scope><groupname>admins</groupname><bcrypt-hash>$2y$10$abcdefghijklmnopqrstuuABCDEFGHIJKLMNOPQRSTUVWXYZ01234</bcrypt-hash><uid>0</uid></user>\n'
        printf '  </system>\n'
        if [ -n "$_wx_if" ]; then
            printf '  <interfaces>\n%s\n  </interfaces>\n' "$_wx_if"
        else
            printf '  <interfaces/>\n'
        fi
        [ -n "$_wx_extra" ] && printf '%s\n' "$_wx_extra"
        printf '</pfsense>\n'
    } > "$_wx_out"
}

# Add a clean UP physical NIC with no IP to the mock network dir.
# Args: $1 - net dir, $2 - iface name, $3 - MAC, $4 - optional IP, $5 - optional mask.
add_nic() {
    netmock_add_iface "$1" "$2" "$3" UP "" "${4:-}" "${5:-}"
}

# Add a live bridge device to the mock network dir with optional member lines.
# Args: $1 - net dir, $2 - bridge name (e.g. bridge0), $3.. - member iface names.
add_live_bridge() {
    _alb_dir="$1"; _alb_name="$2"; shift 2
    netmock_add_iface "$_alb_dir" "$_alb_name" "58:9c:fc:10:00:01" UP "" "" ""
    for _alb_m in "$@"; do
        printf 'MEMBER=%s\n' "$_alb_m" >> "$_alb_dir/ifaces/$_alb_name"
    done
}

# Initialize an isolated per-case sandbox with LAN vtnet0 (192.168.1.10/24) + clean vtnet1/vtnet2.
# Args: $1 - case name, $2 - optional interfaces XML, $3 - optional extra top-level XML.
sandbox() {
    d="$TMPDIR_ROOT/$1"
    mkdir -p "$d/backup" "$d/tmp" "$d/mnt" "$d/modules" "$d/events" "$d/net/ifaces" "$d/var_etc" "$d/ssh"
    for _v in PFCTX_EVENT_TYPE PFCTX_RERUN_COUNT PFCTX_LOCK_INHERITED _pfctx_rl_dir _pfctx_rl_pid \
              PFCTX_CLAIMED_EVENTS PFCTX_ERROR_CLASS PFCTX_ERROR_REASON PF_CONTEXT PF_CONTEXT_LOG_LEVEL \
              NETWORK WAN_GATEWAY WAN_IF LAN_IF RC_RELOAD_ALL RC_RELOAD_IFACE \
              MOCK_XML_FAIL_MATCH MOCK_CONCURRENT_EDIT_XML MOCK_BR_DESTROY_FAIL MOCK_SNAP_BRIDGES; do
        unset "$_v" 2>/dev/null || true
    done
    xml_file="$d/config.xml"
    BRIDGES_FILE="$d/bridges"
    LOG="$d/ctx.log"
    _def_ifaces='    <lan>
      <descr>LAN</descr>
      <enable/>
      <if>vtnet0</if>
      <spoofmac>02:00:00:00:00:11</spoofmac>
      <ipaddr>192.168.1.10</ipaddr>
      <subnet>24</subnet>
    </lan>'
    write_xml "$xml_file" "${2-$_def_ifaces}" "${3:-}" || return 1
    : > "$LOG"
    : > "$d/firstboot"
    : > "$d/cd0"
    : > "$d/net/if_order"
    : > "$d/net/routes6"
    printf 'nameserver 1.1.1.1\n' > "$d/resolv.conf"
    printf 'pfsense-br\n' > "$d/net/hostname"
    printf '192.168.1.0/24\tlink#1\tvtnet0\n' > "$d/net/routes"
    echo "Enabled" > "$d/pfctl.state"
    netmock_add_iface "$d/net" vtnet0 "02:00:00:00:00:11" UP "LAN" "192.168.1.10" "255.255.255.0"
    add_nic "$d/net" vtnet1 "02:00:00:00:00:22"
    add_nic "$d/net" vtnet2 "02:00:00:00:00:33"
    # shellcheck disable=SC2031
    export TMPDIR="$d/tmp" PFCTX_LOG="$LOG" PFCTX_LOGLEVEL_FILE="$d/loglevel" \
        PFCTX_BRIDGES_FILE="$BRIDGES_FILE" \
        PFCTX_CONFIG_LOCK="$d/config.lock" PFCTX_CONFIG_CACHE="$d/config.cache" \
        PFCTX_RUN_LOCK="$d/pfcontext.lock" PFCTX_EVENT_DIR="$d/events" PFCTX_LOCK_TIMEOUT=5 \
        PFCTX_MODULES_DIR="$d/modules" PFCTX_CONTEXT_BIN="$d/ContextOnly" \
        PFCTX_FIRSTBOOT_FLAG="$d/firstboot" PFCTX_RESIZE_LOCK="$d/resize.lock" PFCTX_PKG_BUSY_FILE="$d/pkg.busy" \
        PFCTX_BOOTING_FILE="$d/booting" PFCTX_VAR_ETC_DIR="$d/var_etc" PFCTX_RESOLV_CONF="$d/resolv.conf" \
        PFCTX_DNS_PENDING_FILE="$d/pfcontext.dns.pending" PFCTX_APPLY_PENDING_FILE="$d/pfcontext.apply.pending" \
        PFCTX_DNS_RELOAD_CMD="$MOCK_BIN/dns-reload" PFCTX_PF_PID_FILE="$d/pfctlcontext.pid" \
        PFCTX_PFSENSE_INC_DIR="$d/pfsense_inc_absent" PFCTX_DNS_PHP_BIN="$MOCK_BIN/dns-php-tripwire" \
        AUTHORIZED_KEYS_FILE="$d/authorized_keys" MOCK_XML_FILE="$xml_file" MOCK_NET_DIR="$d/net" \
        MOCK_HOSTNAME_FILE="$d/net/hostname" MOCK_ROUTES_FILE="$d/net/routes" MOCK_ROUTES6_FILE="$d/net/routes6" \
        MOCK_PFCTL_STATE_FILE="$d/pfctl.state" \
        IFACE_LOG="$d/iface.log" ROUTE_LOG="$d/route.log" SYSCTL_LOG="$d/sysctl.log" \
        HOSTNAME_LOG="$d/hostname.log" PFCTL_LOG="$d/pfctl.log" \
        XML_ED_LOG="$d/xmled.log" PFSSH_LOG="$d/pfssh.log" FORBIDDEN_OPS_LOG="$d/forbidden.log"
    mkdir -p "$d/sysctl"
    unset MOCK_SYSCTL_FAIL 2>/dev/null || true
    export MOCK_SYSCTL_DIR="$d/sysctl"
    netmock_patch_tree "$d" "$SRC_DIR" "$CONTEXT_ONLY" "$MOCK_BIN" "$MOCK_BIN:$T_SYS_PATH" || return 1
}

write_ctx() {
    printf '%s\n' "$1" > "$d/mnt/context.sh"
}

run_ctx() { sh "$d/ContextOnly" "$@"; }

# ---------------------------------------------------------------- 1
# Happy path: create BRIDGE0 with spaces and default RSTP=YES; verify XML,
# 0644 ownership file, INFO "after reboot", zero reload/sysctl, and strict
# repeat idempotency (same id, zero xml ed, identical file hashes).
t01() {
    sandbox t01 || return 1
    write_ctx "NETWORK='YES'
ETH0_MAC='02:00:00:00:00:11'
ETH0_IP='192.168.1.10'
ETH0_MASK='255.255.255.0'
ETH0_TYPE='lan'
ETH1_MAC='02:00:00:00:00:22'
ETH2_MAC='02:00:00:00:00:33'
BRIDGE0=' ETH1 , ETH2 '"
    run_ctx || return 1

    _br_if=$(xsel '//bridges/bridged[1]/bridgeif' "$xml_file")
    _br_mem=$(xsel '//bridges/bridged[1]/members' "$xml_file")
    _br_descr=$(xsel '//bridges/bridged[1]/descr' "$xml_file")
    _br_stp=$(xsel '//bridges/bridged[1]/stp' "$xml_file")
    _br_proto=$(xsel '//bridges/bridged[1]/proto' "$xml_file")
    _br_enst=$(xsel 'count(//bridges/bridged[1]/enablestp)' "$xml_file")
    if [ "$_br_if" != "bridge0" ] || [ "$_br_mem" != "opt1,opt2" ] \
        || [ "$_br_enst" != "1" ] || [ "$_br_proto" != "rstp" ] || [ "$_br_stp" != "opt1,opt2" ]; then
        echo "t01 bridged XML mismatch: if=$_br_if mem=$_br_mem enst=$_br_enst proto=$_br_proto stp=$_br_stp"; return 1
    fi
    case "$_br_descr" in
        "pfcontext BRIDGE0 #"[0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f]) ;;
        *) echo "t01 bad bridged descr: $_br_descr"; return 1 ;;
    esac
    _id="${_br_descr#pfcontext BRIDGE0 \#}"

    # Member roles opt1/opt2 enabled without IP; bridge opt3 has if=bridge0, descr=BRIDGE0, enable, no IP.
    if [ "$(xsel '//interfaces/opt1/if' "$xml_file")" != "vtnet1" ] \
        || [ "$(xsel '//interfaces/opt1/spoofmac' "$xml_file")" != "02:00:00:00:00:22" ] \
        || [ "$(xsel 'count(//interfaces/opt1/enable)' "$xml_file")" != "1" ] \
        || [ "$(xsel 'count(//interfaces/opt1/ipaddr)' "$xml_file")" != "0" ] \
        || [ "$(xsel '//interfaces/opt2/if' "$xml_file")" != "vtnet2" ] \
        || [ "$(xsel '//interfaces/opt2/spoofmac' "$xml_file")" != "02:00:00:00:00:33" ] \
        || [ "$(xsel 'count(//interfaces/opt2/enable)' "$xml_file")" != "1" ] \
        || [ "$(xsel 'count(//interfaces/opt2/ipaddr)' "$xml_file")" != "0" ] \
        || [ "$(xsel '//interfaces/opt3/if' "$xml_file")" != "bridge0" ] \
        || [ "$(xsel '//interfaces/opt3/descr' "$xml_file")" != "BRIDGE0" ] \
        || [ "$(xsel 'count(//interfaces/opt3/enable)' "$xml_file")" != "1" ] \
        || [ "$(xsel 'count(//interfaces/opt3/ipaddr)' "$xml_file")" != "0" ]; then
        echo "t01 member/bridge interface XML mismatch"; return 1
    fi

    # Ownership file: 0644, exact confirmed line with sorted MACs.
    if [ ! -f "$BRIDGES_FILE" ] || [ "$(file_mode "$BRIDGES_FILE")" != "644" ] \
        || [ "$(cat "$BRIDGES_FILE")" != "confirmed|0|${_id}|bridge0|02:00:00:00:00:22|02:00:00:00:00:33" ]; then
        echo "t01 ownership file mismatch: $(cat "$BRIDGES_FILE" 2>/dev/null)"; return 1
    fi

    # No reload (restartallwan/rc.reload_all), no filter rules, live bridge created; the only
    # sysctl writes and items are the own bridge filtering ones (pfil_bridge=1 before pfil_member=0).
    if grep -qE 'restartallwan|rc\.reload_all' "$PFSSH_LOG" 2>/dev/null \
        || [ "$(cat "$SYSCTL_LOG" 2>/dev/null)" != "$BRF_WRITES" ] \
        || [ "$(brf_items "$xml_file")" != "$BRF_OWN_ITEMS" ] \
        || [ "$(xsel 'count(//filter)' "$xml_file")" != "0" ] \
        || ! grep -q '\[INFO\].*Created live bridge BRIDGE0' "$LOG"; then
        echo "t01 side-effect or live-create INFO mismatch"; return 1
    fi

    # Repeat run: zero XML writes, identical XML and ownership file, same id, no reload.
    _xmd5=$(file_md5 "$xml_file")
    _bmd5=$(file_md5 "$BRIDGES_FILE")
    : > "$XML_ED_LOG"
    : > "$PFSSH_LOG"
    : > "$SYSCTL_LOG"
    run_ctx || return 1
    if [ "$(file_md5 "$xml_file")" != "$_xmd5" ] \
        || [ "$(file_md5 "$BRIDGES_FILE")" != "$_bmd5" ] \
        || [ "$(count_lines "$XML_ED_LOG")" -ne 0 ] \
        || [ "$(count_lines "$SYSCTL_LOG")" -ne 0 ] \
        || [ "$(count_lines "$PFSSH_LOG")" -ne 0 ]; then
        echo "t01 repeat not strictly idempotent"; return 1
    fi
}

# ---------------------------------------------------------------- 2
# BRIDGEn_RSTP: NO removes enablestp/proto/stp; case-insensitive Yes restores them
# while preserving optM, filter rules, and unrelated bridged tags (maxaddr);
# invalid RSTP logs WARN and defaults to YES.
t02() {
    sandbox t02 || return 1
    write_ctx "NETWORK='YES'
ETH0_MAC='02:00:00:00:00:11'
ETH0_IP='192.168.1.10'
ETH0_MASK='255.255.255.0'
ETH0_TYPE='lan'
ETH1_MAC='02:00:00:00:00:22'
ETH2_MAC='02:00:00:00:00:33'
BRIDGE0='ETH1,ETH2'
BRIDGE0_RSTP='no'"
    run_ctx || return 1
    if [ "$(xsel 'count(//bridges/bridged[1]/enablestp)' "$xml_file")" != "0" ] \
        || [ "$(xsel 'count(//bridges/bridged[1]/proto)' "$xml_file")" != "0" ] \
        || [ "$(xsel 'count(//bridges/bridged[1]/stp)' "$xml_file")" != "0" ]; then
        echo "t02 RSTP=no kept STP tags"; return 1
    fi
    _id1=$(xsel '//bridges/bridged[1]/descr' "$xml_file")
    _id1="${_id1#pfcontext BRIDGE0 \#}"

    # Add custom maxaddr on bridged and a firewall rule on opt3.
    "$REAL_XMLSTARLET" ed -L \
        -s '//bridges/bridged[1]' -t elem -n 'maxaddr' -v '500' \
        -s '/pfsense' -t elem -n 'filter' -v '' \
        -s '/pfsense/filter' -t elem -n 'rule' -v '' \
        -s '/pfsense/filter/rule[1]' -t elem -n 'interface' -v 'opt3' \
        -s '/pfsense/filter/rule[1]' -t elem -n 'descr' -v 'keep-bridge-rule' \
        "$xml_file" || return 1

    # Switch to RSTP='Yes' -> updates STP, generates new id, preserves opt3/rule/maxaddr, no reload.
    : > "$PFSSH_LOG"
    write_ctx "NETWORK='YES'
ETH0_MAC='02:00:00:00:00:11'
ETH0_IP='192.168.1.10'
ETH0_MASK='255.255.255.0'
ETH0_TYPE='lan'
ETH1_MAC='02:00:00:00:00:22'
ETH2_MAC='02:00:00:00:00:33'
BRIDGE0='ETH1,ETH2'
BRIDGE0_RSTP='Yes'"
    run_ctx || return 1
    _id2=$(xsel '//bridges/bridged[1]/descr' "$xml_file")
    _id2="${_id2#pfcontext BRIDGE0 \#}"
    if [ "$_id2" = "$_id1" ] \
        || [ "$(xsel 'count(//bridges/bridged[1]/enablestp)' "$xml_file")" != "1" ] \
        || [ "$(xsel '//bridges/bridged[1]/proto' "$xml_file")" != "rstp" ] \
        || [ "$(xsel '//bridges/bridged[1]/stp' "$xml_file")" != "opt1,opt2" ] \
        || [ "$(xsel '//bridges/bridged[1]/maxaddr' "$xml_file")" != "500" ] \
        || [ "$(xsel '//interfaces/opt3/if' "$xml_file")" != "bridge0" ] \
        || [ "$(xsel '//filter/rule[1]/descr' "$xml_file")" != "keep-bridge-rule" ] \
        || [ "$(count_lines "$PFSSH_LOG")" -ne 0 ] \
        || ! grep -qx "confirmed|0|${_id2}|bridge0|02:00:00:00:00:22|02:00:00:00:00:33" "$BRIDGES_FILE"; then
        echo "t02 RSTP=Yes update failed"; return 1
    fi

    # Invalid RSTP -> WARN and defaults to YES (no change needed since already YES).
    _xmd5=$(file_md5 "$xml_file")
    : > "$LOG"
    write_ctx "NETWORK='YES'
ETH0_MAC='02:00:00:00:00:11'
ETH0_IP='192.168.1.10'
ETH0_MASK='255.255.255.0'
ETH0_TYPE='lan'
ETH1_MAC='02:00:00:00:00:22'
ETH2_MAC='02:00:00:00:00:33'
BRIDGE0='ETH1,ETH2'
BRIDGE0_RSTP='maybe'"
    run_ctx || return 1
    if [ "$(file_md5 "$xml_file")" != "$_xmd5" ] || ! grep -q '\[WARN\].*BRIDGE0_RSTP' "$LOG"; then
        echo "t02 invalid RSTP mismatch"; return 1
    fi
}

# ---------------------------------------------------------------- 3
# Early mode (--early), NOT_SAVED intent rollback, and startup reconciliation
# (promote matching intent, drop unmatched intent keeping old confirmed, delete stale confirmed).
t03() {
    # (a) --early creates bridge atomically and confirms ownership with zero live mutations.
    sandbox t03a || return 1
    write_ctx "NETWORK='YES'
ETH0_MAC='02:00:00:00:00:11'
ETH0_IP='192.168.1.10'
ETH0_MASK='255.255.255.0'
ETH0_TYPE='lan'
ETH1_MAC='02:00:00:00:00:22'
ETH2_MAC='02:00:00:00:00:33'
BRIDGE0='ETH1,ETH2'"
    run_ctx --early || return 1
    if [ "$(xsel '//bridges/bridged[1]/bridgeif' "$xml_file")" != "bridge0" ] \
        || [ "$(count_lines "$IFACE_LOG")" -ne 0 ] \
        || [ "$(count_lines "$SYSCTL_LOG")" -ne 0 ] \
        || ! grep -q '^confirmed|0|[0-9a-f]\{8\}|bridge0|02:00:00:00:00:22|02:00:00:00:00:33$' "$BRIDGES_FILE"; then
        echo "t03a early bridge creation failed"; return 1
    fi

    # (b) NOT_SAVED rolls back intent and preserves existing confirmed entry.
    sandbox t03b || return 1
    printf 'confirmed|5|aaaa1111|bridge5|02:00:00:00:00:88|02:00:00:00:00:99\n' > "$BRIDGES_FILE"
    # Keep a matching bridge5 in XML so startup reconciliation keeps confirmed|5.
    _b5_if='    <lan><descr>LAN</descr><enable/><if>vtnet0</if><spoofmac>02:00:00:00:00:11</spoofmac><ipaddr>192.168.1.10</ipaddr><subnet>24</subnet></lan>
    <opt8><descr>OPT8</descr><enable/><if>vtnet8</if><spoofmac>02:00:00:00:00:88</spoofmac></opt8>
    <opt9><descr>OPT9</descr><enable/><if>vtnet9</if><spoofmac>02:00:00:00:00:99</spoofmac></opt9>'
    _b5_ex='  <bridges><bridged><members>opt8,opt9</members><descr>pfcontext BRIDGE5 #aaaa1111</descr><bridgeif>bridge5</bridgeif></bridged></bridges>'
    write_xml "$xml_file" "$_b5_if" "$_b5_ex"
    add_nic "$d/net" vtnet8 "02:00:00:00:00:88"
    add_nic "$d/net" vtnet9 "02:00:00:00:00:99"
    : > "$d/concurrent.trig"
    write_ctx "NETWORK='YES'
ETH0_MAC='02:00:00:00:00:11'
ETH0_IP='192.168.1.10'
ETH0_MASK='255.255.255.0'
ETH0_TYPE='lan'
ETH1_MAC='02:00:00:00:00:22'
ETH2_MAC='02:00:00:00:00:33'
BRIDGE0='ETH1,ETH2'"
    _rc=0
    export MOCK_CONCURRENT_EDIT_XML="$d/concurrent.trig"
    run_ctx || _rc=$?
    unset MOCK_CONCURRENT_EDIT_XML
    if [ "$_rc" -eq 0 ] \
        || grep -q '^intent|' "$BRIDGES_FILE" \
        || ! grep -qx 'confirmed|5|aaaa1111|bridge5|02:00:00:00:00:88|02:00:00:00:00:99' "$BRIDGES_FILE"; then
        echo "t03b NOT_SAVED intent rollback failed (rc=$_rc)"; return 1
    fi

    # (c) Startup reconciliation:
    # - intent|0 matching XML -> promoted to confirmed|0
    # - intent|1 NOT matching XML -> dropped, existing confirmed|1 kept
    # - confirmed|2 without bridge in XML -> deleted
    # BRIDGE0/BRIDGE1 are set but empty (stage 7): the own bridges are kept, not removed.
    _rc_if='    <lan><descr>LAN</descr><enable/><if>vtnet0</if><spoofmac>02:00:00:00:00:11</spoofmac><ipaddr>192.168.1.10</ipaddr><subnet>24</subnet></lan>
    <opt1><descr>OPT1</descr><enable/><if>vtnet1</if><spoofmac>02:00:00:00:00:22</spoofmac></opt1>
    <opt2><descr>OPT2</descr><enable/><if>vtnet2</if><spoofmac>02:00:00:00:00:33</spoofmac></opt2>
    <opt3><descr>OPT3</descr><enable/><if>vtnet3</if><spoofmac>02:00:00:00:00:44</spoofmac></opt3>
    <opt4><descr>OPT4</descr><enable/><if>vtnet4</if><spoofmac>02:00:00:00:00:55</spoofmac></opt4>'
    _rc_ex='  <bridges>
    <bridged><members>opt1,opt2</members><descr>pfcontext BRIDGE0 #11112222</descr><bridgeif>bridge0</bridgeif></bridged>
    <bridged><members>opt3,opt4</members><descr>pfcontext BRIDGE1 #33334444</descr><bridgeif>bridge1</bridgeif></bridged>
  </bridges>'
    sandbox t03c "$_rc_if" "$_rc_ex" || return 1
    add_nic "$d/net" vtnet3 "02:00:00:00:00:44"
    add_nic "$d/net" vtnet4 "02:00:00:00:00:55"
    cat > "$BRIDGES_FILE" <<'EOF'
intent|0|11112222|bridge0|02:00:00:00:00:22|02:00:00:00:00:33
confirmed|1|33334444|bridge1|02:00:00:00:00:44|02:00:00:00:00:55
intent|1|9999aaaa|bridge1|02:00:00:00:00:44|02:00:00:00:00:55
confirmed|2|55556666|bridge2|02:00:00:00:00:66|02:00:00:00:00:77
EOF
    write_ctx "NETWORK='YES'
ETH0_MAC='02:00:00:00:00:11'
ETH0_IP='192.168.1.10'
ETH0_MASK='255.255.255.0'
ETH0_TYPE='lan'
BRIDGE0=''
BRIDGE1=''"
    run_ctx || return 1
    if ! grep -qx 'confirmed|0|11112222|bridge0|02:00:00:00:00:22|02:00:00:00:00:33' "$BRIDGES_FILE" \
        || ! grep -qx 'confirmed|1|33334444|bridge1|02:00:00:00:00:44|02:00:00:00:00:55' "$BRIDGES_FILE" \
        || grep -q '9999aaaa' "$BRIDGES_FILE" \
        || grep -q '55556666' "$BRIDGES_FILE" \
        || grep -q '^intent|' "$BRIDGES_FILE"; then
        echo "t03c startup reconciliation mismatch: $(cat "$BRIDGES_FILE")"; return 1
    fi
}

# ---------------------------------------------------------------- 4
# Section 1 parsing & gating: NETWORK!=YES, BRIDGE11 WARN, syntax errors,
# ETHx_IP ignored with WARN on accepted member, rejected bridge leaves normal plan intact.
t04() {
    # (a) NETWORK!=YES -> BRIDGE0 skipped.
    sandbox t04a || return 1
    write_ctx "NETWORK='NO'
ETH0_MAC='02:00:00:00:00:11'
ETH0_IP='192.168.1.10'
ETH0_MASK='255.255.255.0'
ETH0_TYPE='lan'
ETH1_MAC='02:00:00:00:00:22'
ETH2_MAC='02:00:00:00:00:33'
BRIDGE0='ETH1,ETH2'"
    run_ctx || return 1
    if [ "$(xsel 'count(//bridges/bridged)' "$xml_file")" != "0" ]; then
        echo "t04a created bridge when NETWORK!=YES"; return 1
    fi

    # (b) Out-of-range BRIDGE11 -> WARN and ignored.
    sandbox t04b || return 1
    write_ctx "NETWORK='YES'
ETH0_MAC='02:00:00:00:00:11'
ETH0_IP='192.168.1.10'
ETH0_MASK='255.255.255.0'
ETH0_TYPE='lan'
ETH1_MAC='02:00:00:00:00:22'
ETH2_MAC='02:00:00:00:00:33'
BRIDGE11='ETH1,ETH2'"
    run_ctx || return 1
    if [ "$(xsel 'count(//bridges/bridged)' "$xml_file")" != "0" ] \
        || ! grep -q '\[WARN\].*BRIDGE11' "$LOG"; then
        echo "t04b BRIDGE11 not warned/ignored"; return 1
    fi

    # (c) Bad syntax tokens -> WARN and rejected, rc=0.
    _n=0
    for _bad in "ETH1" "ETH1,ETH2,ETH3" "ETH1,ETH1" "eth1,ETH2" "ETH1,ETH51"; do
        _n=$((_n + 1))
        sandbox "t04c_$_n" || return 1
        write_ctx "NETWORK='YES'
ETH0_MAC='02:00:00:00:00:11'
ETH0_IP='192.168.1.10'
ETH0_MASK='255.255.255.0'
ETH0_TYPE='lan'
ETH1_MAC='02:00:00:00:00:22'
ETH2_MAC='02:00:00:00:00:33'
BRIDGE0='${_bad}'"
        run_ctx || { echo "t04c_$_n rc!=0"; return 1; }
        if [ "$(xsel 'count(//bridges/bridged)' "$xml_file")" != "0" ] \
            || [ "$(grep -c '\[WARN\].*BRIDGE0' "$LOG")" -ne 1 ]; then
            echo "t04c_$_n ($_bad) mismatch"; return 1
        fi
    done

    # (d) Accepted bridge: ETH1_IP is ignored with WARN; member gets no IP in XML or ifconfig.
    sandbox t04d || return 1
    write_ctx "NETWORK='YES'
ETH0_MAC='02:00:00:00:00:11'
ETH0_IP='192.168.1.10'
ETH0_MASK='255.255.255.0'
ETH0_TYPE='lan'
ETH1_MAC='02:00:00:00:00:22'
ETH1_IP='10.5.0.10'
ETH1_MASK='255.255.255.0'
ETH2_MAC='02:00:00:00:00:33'
BRIDGE0='ETH1,ETH2'"
    run_ctx || return 1
    if [ "$(xsel '//bridges/bridged[1]/bridgeif' "$xml_file")" != "bridge0" ] \
        || [ "$(xsel 'count(//interfaces/opt1/ipaddr)' "$xml_file")" != "0" ] \
        || grep -q '10\.5\.0\.10' "$IFACE_LOG" 2>/dev/null \
        || ! grep -q '\[WARN\].*ETH1_IP' "$LOG"; then
        echo "t04d member IP not ignored properly"; return 1
    fi

    # (e) Rejected bridge (missing ETH9_MAC) does NOT drop ETH1 from the normal plan!
    sandbox t04e || return 1
    write_ctx "NETWORK='YES'
ETH0_MAC='02:00:00:00:00:11'
ETH0_IP='192.168.1.10'
ETH0_MASK='255.255.255.0'
ETH0_TYPE='lan'
ETH1_MAC='02:00:00:00:00:22'
ETH1_IP='10.5.0.10'
ETH1_MASK='255.255.255.0'
BRIDGE0='ETH1,ETH9'"
    run_ctx || return 1
    if [ "$(xsel 'count(//bridges/bridged)' "$xml_file")" != "0" ] \
        || [ "$(xsel '//interfaces/opt1/ipaddr' "$xml_file")" != "10.5.0.10" ] \
        || ! grep -q '\[WARN\].*BRIDGE0' "$LOG"; then
        echo "t04e rejected bridge broke normal ETH1 plan"; return 1
    fi
}

# ---------------------------------------------------------------- 5
# LAN/WAN forbidden as bridge members (XML, LAN_IF, WAN_IF/TYPE); duplicate member
# across two BRIDGEn rejects BOTH while an independent valid BRIDGE2 still applies.
t05() {
    # (a) LAN by original XML -> rejected, LAN untouched.
    sandbox t05a || return 1
    write_ctx "NETWORK='YES'
ETH0_MAC='02:00:00:00:00:11'
ETH0_IP='192.168.1.10'
ETH0_MASK='255.255.255.0'
ETH1_MAC='02:00:00:00:00:22'
BRIDGE0='ETH0,ETH1'"
    run_ctx || return 1
    if [ "$(xsel 'count(//bridges/bridged)' "$xml_file")" != "0" ] \
        || [ "$(xsel '//interfaces/lan/ipaddr' "$xml_file")" != "192.168.1.10" ] \
        || ! grep -q '\[WARN\].*BRIDGE0' "$LOG"; then
        echo "t05a LAN in XML allowed in bridge"; return 1
    fi

    # (b) LAN by LAN_IF and WAN by ETHx_TYPE=wan -> both rejected, roles intact.
    sandbox t05b "" "" || return 1
    add_nic "$d/net" vtnet3 "02:00:00:00:00:44"
    write_ctx "NETWORK='YES'
LAN_IF='ETH0'
ETH0_MAC='02:00:00:00:00:11'
ETH0_IP='192.168.1.10'
ETH0_MASK='255.255.255.0'
ETH1_MAC='02:00:00:00:00:22'
ETH1_IP='198.51.100.10'
ETH1_MASK='255.255.255.0'
ETH1_TYPE='wan'
ETH2_MAC='02:00:00:00:00:33'
ETH3_MAC='02:00:00:00:00:44'
BRIDGE0='ETH0,ETH2'
BRIDGE1='ETH1,ETH3'"
    run_ctx || return 1
    if [ "$(xsel 'count(//bridges/bridged)' "$xml_file")" != "0" ] \
        || [ "$(xsel '//interfaces/lan/ipaddr' "$xml_file")" != "192.168.1.10" ] \
        || [ "$(xsel '//interfaces/wan/ipaddr' "$xml_file")" != "198.51.100.10" ] \
        || ! grep -q '\[WARN\].*BRIDGE0' "$LOG" \
        || ! grep -q '\[WARN\].*BRIDGE1' "$LOG"; then
        echo "t05b LAN_IF/WAN TYPE allowed in bridge"; return 1
    fi

    # (c) Duplicate member across BRIDGE0 & BRIDGE1 rejects BOTH; disjoint BRIDGE2 succeeds.
    sandbox t05c || return 1
    add_nic "$d/net" vtnet3 "02:00:00:00:00:44"
    add_nic "$d/net" vtnet4 "02:00:00:00:00:55"
    add_nic "$d/net" vtnet5 "02:00:00:00:00:66"
    write_ctx "NETWORK='YES'
ETH0_MAC='02:00:00:00:00:11'
ETH0_IP='192.168.1.10'
ETH0_MASK='255.255.255.0'
ETH0_TYPE='lan'
ETH1_MAC='02:00:00:00:00:22'
ETH2_MAC='02:00:00:00:00:33'
ETH3_MAC='02:00:00:00:00:44'
ETH4_MAC='02:00:00:00:00:55'
ETH5_MAC='02:00:00:00:00:66'
BRIDGE0='ETH1,ETH2'
BRIDGE1='ETH2,ETH3'
BRIDGE2='ETH4,ETH5'"
    run_ctx || return 1
    if [ "$(xsel 'count(//bridges/bridged)' "$xml_file")" != "1" ] \
        || [ "$(xsel '//bridges/bridged[1]/bridgeif' "$xml_file")" != "bridge2" ] \
        || ! grep -q '\[WARN\].*BRIDGE0' "$LOG" \
        || ! grep -q '\[WARN\].*BRIDGE1' "$LOG"; then
        echo "t05c duplicate member handling failed"; return 1
    fi
}

# ---------------------------------------------------------------- 6
# Member structural blockers: disabled role, LAGG, VLAN parent, QinQ parent,
# PPP port, live bridge membership outside XML, another saved bridge.
t06() {
    _base_if='    <lan><descr>LAN</descr><enable/><if>vtnet0</if><spoofmac>02:00:00:00:00:11</spoofmac><ipaddr>192.168.1.10</ipaddr><subnet>24</subnet></lan>'
    _clean_o1='    <opt1><descr>OPT1</descr><enable/><if>vtnet1</if><spoofmac>02:00:00:00:00:22</spoofmac></opt1>'
    _dis_o1='    <opt1><descr>OPT1</descr><if>vtnet1</if><spoofmac>02:00:00:00:00:22</spoofmac></opt1>'
    _ctx_br0="NETWORK='YES'
ETH0_MAC='02:00:00:00:00:11'
ETH0_IP='192.168.1.10'
ETH0_MASK='255.255.255.0'
ETH0_TYPE='lan'
ETH1_MAC='02:00:00:00:00:22'
ETH2_MAC='02:00:00:00:00:33'
BRIDGE0='ETH1,ETH2'"

    for _k in disabled lagg vlan qinq ppp live_br other_br; do
        _if="$_base_if"
        _ex=""
        case "$_k" in
            disabled) _if="$_base_if
$_dis_o1" ;;
            lagg) _if="$_base_if
$_clean_o1"; _ex='  <laggs><lagg><members>vtnet1,vtnet9</members><laggif>lagg0</laggif></lagg></laggs>' ;;
            vlan) _if="$_base_if
$_clean_o1"; _ex='  <vlans><vlan><if>vtnet1</if><tag>10</tag><vlanif>vtnet1.10</vlanif></vlan></vlans>' ;;
            qinq) _if="$_base_if
$_clean_o1"; _ex='  <qinqs><qinqentry><if>vtnet1</if><tag>20</tag></qinqentry></qinqs>' ;;
            ppp) _if="$_base_if
$_clean_o1"; _ex='  <ppps><ppp><ports>vtnet1</ports><if>pppoe0</if></ppp></ppps>' ;;
            live_br) _if="$_base_if
$_clean_o1" ;;
            other_br)
                _if="$_base_if
$_clean_o1
    <opt9><descr>OPT9</descr><enable/><if>vtnet9</if><spoofmac>02:00:00:00:00:99</spoofmac></opt9>"
                _ex='  <bridges><bridged><members>opt1,opt9</members><descr>manual</descr><bridgeif>bridge9</bridgeif></bridged></bridges>' ;;
        esac
        sandbox "t06_$_k" "$_if" "$_ex" || return 1
        [ "$_k" = "other_br" ] && add_nic "$d/net" vtnet9 "02:00:00:00:00:99"
        [ "$_k" = "live_br" ] && add_live_bridge "$d/net" bridge7 vtnet1
        _md5=$(file_md5 "$xml_file")
        write_ctx "$_ctx_br0"
        run_ctx || { echo "t06_$_k rc!=0"; return 1; }
        if [ "$(file_md5 "$xml_file")" != "$_md5" ] || ! grep -q '\[WARN\].*BRIDGE0' "$LOG"; then
            echo "t06_$_k modified XML or missing WARN"; return 1
        fi
    done
}

# ---------------------------------------------------------------- 7
# Member address/service blockers (XML IPv4/DHCP/IPv6/track6, live IPv4/IPv6,
# gateway, VIP, DHCP/RA server, live route), foreign descr=BRIDGE0,
# owned bridge interface with IP, and bridged extra fields (span/edge).
t07() {
    _base_if='    <lan><descr>LAN</descr><enable/><if>vtnet0</if><spoofmac>02:00:00:00:00:11</spoofmac><ipaddr>192.168.1.10</ipaddr><subnet>24</subnet></lan>'
    _clean_o1='    <opt1><descr>OPT1</descr><enable/><if>vtnet1</if><spoofmac>02:00:00:00:00:22</spoofmac></opt1>'
    _ctx_br0="NETWORK='YES'
ETH0_MAC='02:00:00:00:00:11'
ETH0_IP='192.168.1.10'
ETH0_MASK='255.255.255.0'
ETH0_TYPE='lan'
ETH1_MAC='02:00:00:00:00:22'
ETH2_MAC='02:00:00:00:00:33'
BRIDGE0='ETH1,ETH2'"

    for _k in xml_ipv4 xml_dhcp xml_ipv6 live_ipv4 live_ipv6 gw vip dhcpd dhcpdv6_ra live_rt foreign_descr; do
        _if="$_base_if
$_clean_o1"
        _ex=""
        case "$_k" in
            xml_ipv4) _if="$_base_if
    <opt1><descr>OPT1</descr><enable/><if>vtnet1</if><spoofmac>02:00:00:00:00:22</spoofmac><ipaddr>10.1.0.1</ipaddr><subnet>24</subnet></opt1>" ;;
            xml_dhcp) _if="$_base_if
    <opt1><descr>OPT1</descr><enable/><if>vtnet1</if><spoofmac>02:00:00:00:00:22</spoofmac><ipaddr>dhcp</ipaddr></opt1>" ;;
            xml_ipv6) _if="$_base_if
    <opt1><descr>OPT1</descr><enable/><if>vtnet1</if><spoofmac>02:00:00:00:00:22</spoofmac><ipaddrv6>track6</ipaddrv6></opt1>" ;;
            gw) _ex='  <gateways><gateway_item><interface>opt1</interface><gateway>10.1.0.254</gateway><name>O1GW</name><ipprotocol>inet</ipprotocol></gateway_item></gateways>' ;;
            vip) _ex='  <virtualip><vip><interface>opt1</interface><subnet>10.1.0.99</subnet></vip></virtualip>' ;;
            dhcpd) _ex='  <dhcpd><opt1><enable/><range><from>10.1.0.10</from><to>10.1.0.50</to></range></opt1></dhcpd>' ;;
            dhcpdv6_ra) _ex='  <dhcpdv6><opt1><ramode>assist</ramode></opt1></dhcpdv6>' ;;
            foreign_descr) _if="$_base_if
    <opt9><descr>BRIDGE0</descr><enable/><if>vtnet9</if><spoofmac>02:00:00:00:00:99</spoofmac></opt9>" ;;
        esac
        sandbox "t07_$_k" "$_if" "$_ex" || return 1
        [ "$_k" = "foreign_descr" ] && add_nic "$d/net" vtnet9 "02:00:00:00:00:99"
        [ "$_k" = "live_ipv4" ] && add_nic "$d/net" vtnet1 "02:00:00:00:00:22" "10.2.0.5" "255.255.255.0"
        [ "$_k" = "live_ipv6" ] && printf 'IP6=2001:db8::1\n' >> "$d/net/ifaces/vtnet1"
        [ "$_k" = "live_rt" ] && printf '10.8.0.0/24\t10.8.0.1\tvtnet1\n' >> "$d/net/routes"
        _md5=$(file_md5 "$xml_file")
        write_ctx "$_ctx_br0"
        run_ctx || { echo "t07_$_k rc!=0"; return 1; }
        if [ "$(file_md5 "$xml_file")" != "$_md5" ] || ! grep -q '\[WARN\].*BRIDGE0' "$LOG"; then
            echo "t07_$_k modified XML or missing WARN"; return 1
        fi
    done

    # Live link-local IPv6 ONLY (fe80::) on member NIC MUST be allowed!
    sandbox t07_ll6 || return 1
    printf 'IP6=fe80::200:ff:fe00:22%%vtnet1\n' >> "$d/net/ifaces/vtnet1"
    write_ctx "$_ctx_br0"
    run_ctx || return 1
    if [ "$(xsel '//bridges/bridged[1]/bridgeif' "$xml_file")" != "bridge0" ]; then
        echo "t07_ll6 rejected link-local IPv6"; return 1
    fi

    # Owned bridge with IP on optM or <span/edge> referencing external role -> rejected with WARN, untouched!
    for _k in bridge_ip span_ext edge_ext; do
        _o3='<opt3><descr>BRIDGE0</descr><enable/><if>bridge0</if></opt3>'
        _bextra=""
        case "$_k" in
            bridge_ip) _o3='<opt3><descr>BRIDGE0</descr><enable/><if>bridge0</if><ipaddr>10.9.9.1</ipaddr><subnet>24</subnet></opt3>' ;;
            span_ext) _bextra='<span>opt9</span' ; _bextra='<span>opt9</span>' ;;
            edge_ext) _bextra='<edge>opt1,opt9</edge>' ;;
        esac
        _if="$_base_if
    <opt1><descr>OPT1</descr><enable/><if>vtnet1</if><spoofmac>02:00:00:00:00:22</spoofmac></opt1>
    <opt2><descr>OPT2</descr><enable/><if>vtnet2</if><spoofmac>02:00:00:00:00:33</spoofmac></opt2>
    $_o3"
        _ex="  <bridges><bridged><members>opt1,opt2</members><descr>pfcontext BRIDGE0 #a1b2c3d4</descr><bridgeif>bridge0</bridgeif>${_bextra}</bridged></bridges>"
        sandbox "t07_$_k" "$_if" "$_ex" || return 1
        printf 'confirmed|0|a1b2c3d4|bridge0|02:00:00:00:00:22|02:00:00:00:00:33\n' > "$BRIDGES_FILE"
        _md5=$(file_md5 "$xml_file")
        write_ctx "${_ctx_br0}
BRIDGE0_RSTP='NO'"
        run_ctx || return 1
        if [ "$(file_md5 "$xml_file")" != "$_md5" ] || ! grep -q '\[WARN\].*BRIDGE0' "$LOG"; then
            echo "t07_$_k modified owned bridge despite blocker"; return 1
        fi
    done
}

# ---------------------------------------------------------------- 8
# Foreign bridges & bridgeif allocation:
# - existing manual bridge0 in XML -> BRIDGE0 picks bridge1, foreign bridge0 untouched;
# - live bridge0 in ifconfig -> BRIDGE0 picks bridge1;
# - unowned pfcontext label (no record or mismatched MAC pair) -> WARN, never adopted/modified;
# - admin removes pfcontext label -> ownership record removed, bridge treated as foreign.
t08() {
    _base_if='    <lan><descr>LAN</descr><enable/><if>vtnet0</if><spoofmac>02:00:00:00:00:11</spoofmac><ipaddr>192.168.1.10</ipaddr><subnet>24</subnet></lan>'
    _ctx_br0="NETWORK='YES'
ETH0_MAC='02:00:00:00:00:11'
ETH0_IP='192.168.1.10'
ETH0_MASK='255.255.255.0'
ETH0_TYPE='lan'
ETH1_MAC='02:00:00:00:00:22'
ETH2_MAC='02:00:00:00:00:33'
BRIDGE0='ETH1,ETH2'"

    # (a) Foreign manual bridge0 in XML -> new BRIDGE0 allocates bridge1, manual bridge0 untouched.
    _f_if="$_base_if
    <opt8><descr>OPT8</descr><enable/><if>vtnet8</if><spoofmac>02:00:00:00:00:88</spoofmac></opt8>
    <opt9><descr>OPT9</descr><enable/><if>vtnet9</if><spoofmac>02:00:00:00:00:99</spoofmac></opt9>"
    _f_ex='  <bridges><bridged><members>opt8,opt9</members><descr>Admin Bridge</descr><bridgeif>bridge0</bridgeif></bridged></bridges>'
    sandbox t08a "$_f_if" "$_f_ex" || return 1
    add_nic "$d/net" vtnet8 "02:00:00:00:00:88"
    add_nic "$d/net" vtnet9 "02:00:00:00:00:99"
    write_ctx "$_ctx_br0"
    run_ctx || return 1
    if [ "$(xsel "//bridges/bridged[bridgeif='bridge0']/descr" "$xml_file")" != "Admin Bridge" ] \
        || [ "$(xsel "count(//bridges/bridged[bridgeif='bridge1'])" "$xml_file")" != "1" ]; then
        echo "t08a bridge0 collision handling failed"; return 1
    fi

    # (b) Live bridge0 in ifconfig -> new BRIDGE0 allocates bridge1.
    sandbox t08b || return 1
    add_live_bridge "$d/net" bridge0
    write_ctx "$_ctx_br0"
    run_ctx || return 1
    if [ "$(xsel '//bridges/bridged[1]/bridgeif' "$xml_file")" != "bridge1" ]; then
        echo "t08b live bridge0 collision not avoided"; return 1
    fi

    # (c) Unowned pfcontext label (no ownership record) -> WARN, NOT adopted/modified!
    _u_if="$_base_if
    <opt1><descr>OPT1</descr><enable/><if>vtnet1</if><spoofmac>02:00:00:00:00:22</spoofmac></opt1>
    <opt2><descr>OPT2</descr><enable/><if>vtnet2</if><spoofmac>02:00:00:00:00:33</spoofmac></opt2>"
    _u_ex='  <bridges><bridged><members>opt1,opt2</members><descr>pfcontext BRIDGE0 #deadbeef</descr><bridgeif>bridge0</bridgeif></bridged></bridges>'
    sandbox t08c "$_u_if" "$_u_ex" || return 1
    _md5=$(file_md5 "$xml_file")
    write_ctx "$_ctx_br0"
    run_ctx || return 1
    if [ "$(file_md5 "$xml_file")" != "$_md5" ] || [ -s "$BRIDGES_FILE" ] \
        || ! grep -q '\[WARN\].*bridge0' "$LOG"; then
        echo "t08c unowned label adopted/modified"; return 1
    fi

    # (d) Label with ownership record whose MAC pair differs -> WARN, NOT adopted/modified!
    sandbox t08d "$_u_if" "$_u_ex" || return 1
    printf 'confirmed|0|deadbeef|bridge0|02:00:00:00:00:22|02:00:00:00:00:99\n' > "$BRIDGES_FILE"
    _md5=$(file_md5 "$xml_file")
    write_ctx "$_ctx_br0"
    run_ctx || return 1
    if [ "$(file_md5 "$xml_file")" != "$_md5" ] || ! grep -q '\[WARN\].*bridge0' "$LOG"; then
        echo "t08d mismatched MAC pair adopted/modified"; return 1
    fi

    # (e) Admin removed pfcontext label -> stale confirmed record deleted, manual bridge untouched!
    _m_ex='  <bridges><bridged><members>opt1,opt2</members><descr>My Custom Bridge</descr><bridgeif>bridge0</bridgeif></bridged></bridges>'
    sandbox t08e "$_u_if" "$_m_ex" || return 1
    printf 'confirmed|0|deadbeef|bridge0|02:00:00:00:00:22|02:00:00:00:00:33\n' > "$BRIDGES_FILE"
    _md5=$(file_md5 "$xml_file")
    write_ctx "$_ctx_br0"
    run_ctx || return 1
    if [ "$(file_md5 "$xml_file")" != "$_md5" ] \
        || grep -q 'deadbeef' "$BRIDGES_FILE" 2>/dev/null; then
        echo "t08e admin-claimed bridge still owned/modified"; return 1
    fi
}

# ---------------------------------------------------------------- 9
# Reservation of ALL saved bridge members before role planning (even without BRIDGEn),
# optN ordering after physical/explicit/user roles, and reuse of existing clean member role.
t09() {
    # (a) Saved foreign bridge members opt1/opt2 reserved when context has NO BRIDGEn and tries to assign IP to ETH1.
    _if='    <lan><descr>LAN</descr><enable/><if>vtnet0</if><spoofmac>02:00:00:00:00:11</spoofmac><ipaddr>192.168.1.10</ipaddr><subnet>24</subnet></lan>
    <opt1><descr>OPT1</descr><enable/><if>vtnet1</if><spoofmac>02:00:00:00:00:22</spoofmac></opt1>
    <opt2><descr>OPT2</descr><enable/><if>vtnet2</if><spoofmac>02:00:00:00:00:33</spoofmac></opt2>'
    _ex='  <bridges><bridged><members>opt1,opt2</members><descr>Admin Bridge</descr><bridgeif>bridge0</bridgeif></bridged></bridges>'
    sandbox t09a "$_if" "$_ex" || return 1
    _md5=$(file_md5 "$xml_file")
    write_ctx "NETWORK='YES'
ETH0_MAC='02:00:00:00:00:11'
ETH0_IP='192.168.1.10'
ETH0_MASK='255.255.255.0'
ETH0_TYPE='lan'
ETH1_MAC='02:00:00:00:00:22'
ETH1_IP='10.9.0.10'
ETH1_MASK='255.255.255.0'"
    run_ctx || return 1
    if [ "$(file_md5 "$xml_file")" != "$_md5" ] \
        || [ "$(xsel 'count(//interfaces/opt1/ipaddr)' "$xml_file")" != "0" ] \
        || [ "$(xsel 'count(//interfaces/opt2)' "$xml_file")" != "1" ] \
        || grep -q '10\.9\.0\.10' "$IFACE_LOG" 2>/dev/null; then
        echo "t09a reserved bridge member was modified/deleted/assigned IP"; return 1
    fi

    # (b) optN ordering: user opt1 + explicit ETH3_TYPE=opt2 -> BRIDGE0 members get opt3,opt4 and bridge gets opt5.
    _uif='    <lan><descr>LAN</descr><enable/><if>vtnet0</if><spoofmac>02:00:00:00:00:11</spoofmac><ipaddr>192.168.1.10</ipaddr><subnet>24</subnet></lan>
    <opt1><descr>USEROPT</descr><enable/><if>vlan10</if></opt1>'
    sandbox t09b "$_uif" || return 1
    add_nic "$d/net" vtnet3 "02:00:00:00:00:44"
    write_ctx "NETWORK='YES'
ETH0_MAC='02:00:00:00:00:11'
ETH0_IP='192.168.1.10'
ETH0_MASK='255.255.255.0'
ETH0_TYPE='lan'
ETH1_MAC='02:00:00:00:00:22'
ETH2_MAC='02:00:00:00:00:33'
ETH3_MAC='02:00:00:00:00:44'
ETH3_IP='10.20.0.10'
ETH3_MASK='255.255.255.0'
ETH3_TYPE='opt2'
BRIDGE0='ETH1,ETH2'"
    run_ctx || return 1
    if [ "$(xsel '//interfaces/opt2/ipaddr' "$xml_file")" != "10.20.0.10" ] \
        || [ "$(xsel '//bridges/bridged[1]/members' "$xml_file")" != "opt3,opt4" ] \
        || [ "$(xsel '//interfaces/opt5/if' "$xml_file")" != "bridge0" ]; then
        echo "t09b optN ordering wrong: mem=$(xsel '//bridges/bridged[1]/members' "$xml_file") opt5=$(xsel '//interfaces/opt5/if' "$xml_file")"; return 1
    fi

    # (c) Existing clean enabled role opt7 on vtnet1 is reused (not duplicated).
    _o7if='    <lan><descr>LAN</descr><enable/><if>vtnet0</if><spoofmac>02:00:00:00:00:11</spoofmac><ipaddr>192.168.1.10</ipaddr><subnet>24</subnet></lan>
    <opt7><descr>MYPORT</descr><enable/><if>vtnet1</if><spoofmac>02:00:00:00:00:22</spoofmac></opt7>'
    sandbox t09c "$_o7if" || return 1
    write_ctx "NETWORK='YES'
ETH0_MAC='02:00:00:00:00:11'
ETH0_IP='192.168.1.10'
ETH0_MASK='255.255.255.0'
ETH0_TYPE='lan'
ETH1_MAC='02:00:00:00:00:22'
ETH2_MAC='02:00:00:00:00:33'
BRIDGE0='ETH1,ETH2'"
    run_ctx || return 1
    if [ "$(xsel '//bridges/bridged[1]/members' "$xml_file")" != "opt7,opt1" ] \
        || [ "$(xsel '//interfaces/opt7/descr' "$xml_file")" != "MYPORT" ] \
        || [ "$(xsel '//interfaces/opt2/if' "$xml_file")" != "bridge0" ]; then
        echo "t09c did not reuse existing opt7"; return 1
    fi
}

# ---------------------------------------------------------------- 10
# Section 5 (v6) with stage 7: an own bridge whose member NIC is missing logs WARN and is not
# removed even without BRIDGEn (XML and member roles unchanged); with the NIC back, omitting
# BRIDGE0 removes the bridge (stage 7, contract v5 section 1).
t10() {
    sandbox t10 || return 1
    write_ctx "NETWORK='YES'
ETH0_MAC='02:00:00:00:00:11'
ETH0_IP='192.168.1.10'
ETH0_MASK='255.255.255.0'
ETH0_TYPE='lan'
ETH1_MAC='02:00:00:00:00:22'
ETH2_MAC='02:00:00:00:00:33'
BRIDGE0='ETH1,ETH2'"
    run_ctx || return 1
    _md5=$(file_md5 "$xml_file")
    _bmd5=$(file_md5 "$BRIDGES_FILE")

    # Run 2: BRIDGE0 omitted and vtnet2 gone from the host -> WARN about the missing NIC, nothing removed.
    write_ctx "NETWORK='YES'
ETH0_MAC='02:00:00:00:00:11'
ETH0_IP='192.168.1.10'
ETH0_MASK='255.255.255.0'
ETH0_TYPE='lan'
ETH1_MAC='02:00:00:00:00:22'
ETH2_MAC='02:00:00:00:00:33'"
    mv "$d/net/ifaces/vtnet2" "$d/vtnet2.saved"
    : > "$LOG"
    run_ctx || return 1
    if [ "$(file_md5 "$xml_file")" != "$_md5" ] || [ "$(file_md5 "$BRIDGES_FILE")" != "$_bmd5" ] \
        || [ "$(xsel 'count(//interfaces/opt1)' "$xml_file")" != "1" ] \
        || [ "$(xsel 'count(//interfaces/opt2)' "$xml_file")" != "1" ] \
        || [ "$(xsel 'count(//interfaces/opt3)' "$xml_file")" != "1" ] \
        || ! grep -q '\[WARN\].*BRIDGE0.*missing' "$LOG"; then
        echo "t10 missing member NIC modified XML or missed WARN"; return 1
    fi

    # Run 3: the NIC is back -> the omitted BRIDGE0 is removed, member roles stay.
    mv "$d/vtnet2.saved" "$d/net/ifaces/vtnet2"
    run_ctx || return 1
    if [ "$(xsel 'count(//bridges/bridged)' "$xml_file")" != "0" ] \
        || [ "$(xsel 'count(//interfaces/opt3)' "$xml_file")" != "0" ] \
        || [ "$(xsel 'count(//interfaces/opt1/enable) + count(//interfaces/opt2/enable)' "$xml_file")" != "2" ]; then
        echo "t10 NIC back: omitted BRIDGE0 not removed"; return 1
    fi
}

# ---------------------------------------------------------------- 11
# _ctx_exec_rerun clears BRIDGE* and NETWORK variables before re-exec while preserving unrelated vars.
t11() {
    _f="$TMPDIR_ROOT/t11.rerun.$$.sh"
    awk '/^_ctx_exec_rerun\(\)/,/^}/' "$CONTEXT_ONLY" | sed 's/^[[:space:]]*exec[[:space:]].*$/    return 0/' > "$_f"
    [ "$(grep -c '^_ctx_exec_rerun()' "$_f")" -eq 1 ] || return 1
    cat >> "$_f" <<'T11EOF'
PFCTX_RERUN_COUNT=0
_gone="BRIDGE0 BRIDGE10 BRIDGE0_RSTP BRIDGE99 BRIDGE_CUSTOM NETWORK"
_kept="NOTBRIDGE MY_BRIDGE_VAR"
for _n in $_gone $_kept; do
    eval "$_n=v_$_n; export $_n"
done
BRIDGE3="local_only"
_ctx_exec_rerun "test" || exit 1
for _n in $_gone BRIDGE3; do
    eval "[ \"\${${_n}+set}\" != set ]" || { echo "t11 not cleared: $_n"; exit 1; }
done
for _n in $_kept; do
    eval "[ \"\${${_n}:-}\" = \"v_${_n}\" ]" || { echo "t11 wrongly cleared: $_n"; exit 1; }
done
T11EOF
    sh "$_f"
}

# ---------------------------------------------------------------- 12
# PFCTX_BRIDGES_FILE is protected from context.sh override (_pfctx_ctl_vars)
# and a symlink target is rejected with WARN without touching the target.
t12() {
    # (a) context.sh attempts to override PFCTX_BRIDGES_FILE -> protected, real file used.
    sandbox t12a || return 1
    _evil="$d/evil_bridges"
    write_ctx "NETWORK='YES'
PFCTX_BRIDGES_FILE='${_evil}'
ETH0_MAC='02:00:00:00:00:11'
ETH0_IP='192.168.1.10'
ETH0_MASK='255.255.255.0'
ETH0_TYPE='lan'
ETH1_MAC='02:00:00:00:00:22'
ETH2_MAC='02:00:00:00:00:33'
BRIDGE0='ETH1,ETH2'"
    run_ctx || return 1
    if [ -e "$_evil" ] || [ ! -s "$BRIDGES_FILE" ]; then
        echo "t12a PFCTX_BRIDGES_FILE was overridden by context.sh"; return 1
    fi

    # (b) PFCTX_BRIDGES_FILE is a symlink -> WARN, symlink target untouched, bridge skipped, rc=0.
    sandbox t12b || return 1
    _tgt="$d/symlink_target"
    printf 'keep\n' > "$_tgt"
    ln -s "$_tgt" "$BRIDGES_FILE"
    _md5=$(file_md5 "$xml_file")
    write_ctx "NETWORK='YES'
ETH0_MAC='02:00:00:00:00:11'
ETH0_IP='192.168.1.10'
ETH0_MASK='255.255.255.0'
ETH0_TYPE='lan'
ETH1_MAC='02:00:00:00:00:22'
ETH2_MAC='02:00:00:00:00:33'
BRIDGE0='ETH1,ETH2'"
    run_ctx || return 1
    if [ "$(cat "$_tgt")" != "keep" ] || [ "$(file_md5 "$xml_file")" != "$_md5" ] \
        || ! grep -q '\[WARN\].*bridges' "$LOG"; then
        echo "t12b symlink PFCTX_BRIDGES_FILE not rejected safely"; return 1
    fi
}

# ---------------------------------------------------------------- 13
# Blocker 1 regressions: member role must be a single physical role with consistent
# <if> and <spoofmac>; virtual roles (manual VLAN with spoofmac), contradictory if/MAC
# (would cause members=opt7,opt7), and manual role without spoofmac reject bridge without edits.
t13() {
    _base_if='    <lan><descr>LAN</descr><enable/><if>vtnet0</if><spoofmac>02:00:00:00:00:11</spoofmac><ipaddr>192.168.1.10</ipaddr><subnet>24</subnet></lan>'
    _ctx_br0="NETWORK='YES'
ETH0_MAC='02:00:00:00:00:11'
ETH0_IP='192.168.1.10'
ETH0_MASK='255.255.255.0'
ETH0_TYPE='lan'
ETH1_MAC='02:00:00:00:00:22'
ETH2_MAC='02:00:00:00:00:33'
BRIDGE0='ETH1,ETH2'"

    # (a) Manual VLAN role opt7 (if=vlan9, spoofmac=ETH1_MAC) -> rejected, opt7 NOT overwritten!
    _if_vlan="$_base_if
    <opt7><descr>MANVLAN</descr><enable/><if>vlan9</if><spoofmac>02:00:00:00:00:22</spoofmac></opt7>"
    sandbox t13a "$_if_vlan" || return 1
    _md5=$(file_md5 "$xml_file")
    write_ctx "$_ctx_br0"
    run_ctx || return 1
    if [ "$(file_md5 "$xml_file")" != "$_md5" ] \
        || [ "$(xsel '//interfaces/opt7/if' "$xml_file")" != "vlan9" ] \
        || ! grep -q '\[WARN\].*BRIDGE0' "$LOG"; then
        echo "t13a manual VLAN opt7 was overwritten or bridge not rejected"; return 1
    fi

    # (b) Contradictory opt7 (if=vtnet1, spoofmac=ETH2_MAC) -> rejected, NO members=opt7,opt7!
    _if_conf="$_base_if
    <opt7><descr>CONFLICT</descr><enable/><if>vtnet1</if><spoofmac>02:00:00:00:00:33</spoofmac></opt7>"
    sandbox t13b "$_if_conf" || return 1
    _md5=$(file_md5 "$xml_file")
    write_ctx "$_ctx_br0"
    run_ctx || return 1
    if [ "$(file_md5 "$xml_file")" != "$_md5" ] \
        || [ "$(xsel 'count(//bridges/bridged)' "$xml_file")" != "0" ] \
        || ! grep -q '\[WARN\].*BRIDGE0' "$LOG"; then
        echo "t13b conflicting if/spoofmac was accepted or overwrote opt7"; return 1
    fi

    # (c) Manual physical role opt7 without spoofmac -> rejected, manual role NOT rewritten!
    _if_nomac="$_base_if
    <opt7><descr>MANUALPORT</descr><enable/><if>vtnet1</if></opt7>"
    sandbox t13c "$_if_nomac" || return 1
    _md5=$(file_md5 "$xml_file")
    write_ctx "$_ctx_br0"
    run_ctx || return 1
    if [ "$(file_md5 "$xml_file")" != "$_md5" ] \
        || [ "$(xsel 'count(//bridges/bridged)' "$xml_file")" != "0" ] \
        || ! grep -q '\[WARN\].*BRIDGE0' "$LOG"; then
        echo "t13c manual role without spoofmac was rewritten"; return 1
    fi
}

# ---------------------------------------------------------------- 14
# Blocker 2 regressions: non-unique bridgeif (manual bridged sharing bridge0 with own bridge)
# or duplicate ownership records/labels -> refused, neither bridged modified.
t14() {
    _if='    <lan><descr>LAN</descr><enable/><if>vtnet0</if><spoofmac>02:00:00:00:00:11</spoofmac><ipaddr>192.168.1.10</ipaddr><subnet>24</subnet></lan>
    <opt1><descr>OPT1</descr><enable/><if>vtnet1</if><spoofmac>02:00:00:00:00:22</spoofmac></opt1>
    <opt2><descr>OPT2</descr><enable/><if>vtnet2</if><spoofmac>02:00:00:00:00:33</spoofmac></opt2>
    <opt3><descr>BRIDGE0</descr><enable/><if>bridge0</if></opt3>
    <opt8><descr>OPT8</descr><enable/><if>vtnet8</if><spoofmac>02:00:00:00:00:88</spoofmac></opt8>
    <opt9><descr>OPT9</descr><enable/><if>vtnet9</if><spoofmac>02:00:00:00:00:99</spoofmac></opt9>'
    _ex='  <bridges>
    <bridged><members>opt1,opt2</members><descr>pfcontext BRIDGE0 #a1b2c3d4</descr><bridgeif>bridge0</bridgeif><enablestp/><proto>rstp</proto><stp>opt1,opt2</stp></bridged>
    <bridged><members>opt8,opt9</members><descr>Manual Dup</descr><bridgeif>bridge0</bridgeif></bridged>
  </bridges>'
    sandbox t14a "$_if" "$_ex" || return 1
    add_nic "$d/net" vtnet8 "02:00:00:00:00:88"
    add_nic "$d/net" vtnet9 "02:00:00:00:00:99"
    printf 'confirmed|0|a1b2c3d4|bridge0|02:00:00:00:00:22|02:00:00:00:00:33\n' > "$BRIDGES_FILE"
    _md5=$(file_md5 "$xml_file")
    write_ctx "NETWORK='YES'
ETH0_MAC='02:00:00:00:00:11'
ETH0_IP='192.168.1.10'
ETH0_MASK='255.255.255.0'
ETH0_TYPE='lan'
ETH1_MAC='02:00:00:00:00:22'
ETH2_MAC='02:00:00:00:00:33'
BRIDGE0='ETH1,ETH2'
BRIDGE0_RSTP='NO'"
    run_ctx || return 1
    if [ "$(file_md5 "$xml_file")" != "$_md5" ] \
        || [ "$(xsel '//bridges/bridged[2]/descr' "$xml_file")" != "Manual Dup" ] \
        || ! grep -q '\[WARN\].*bridge0' "$LOG"; then
        echo "t14a duplicate bridgeif modified XML or manual bridged"; return 1
    fi

    # (b) Duplicate confirmed ownership records for BRIDGE0/bridge0 -> refused, XML untouched.
    _if_one='    <lan><descr>LAN</descr><enable/><if>vtnet0</if><spoofmac>02:00:00:00:00:11</spoofmac><ipaddr>192.168.1.10</ipaddr><subnet>24</subnet></lan>
    <opt1><descr>OPT1</descr><enable/><if>vtnet1</if><spoofmac>02:00:00:00:00:22</spoofmac></opt1>
    <opt2><descr>OPT2</descr><enable/><if>vtnet2</if><spoofmac>02:00:00:00:00:33</spoofmac></opt2>
    <opt3><descr>BRIDGE0</descr><enable/><if>bridge0</if></opt3>'
    _ex_one='  <bridges><bridged><members>opt1,opt2</members><descr>pfcontext BRIDGE0 #a1b2c3d4</descr><bridgeif>bridge0</bridgeif><enablestp/><proto>rstp</proto><stp>opt1,opt2</stp></bridged></bridges>'
    sandbox t14b "$_if_one" "$_ex_one" || return 1
    printf 'confirmed|0|a1b2c3d4|bridge0|02:00:00:00:00:22|02:00:00:00:00:33\nconfirmed|0|a1b2c3d4|bridge0|02:00:00:00:00:22|02:00:00:00:00:33\n' > "$BRIDGES_FILE"
    _md5=$(file_md5 "$xml_file")
    write_ctx "NETWORK='YES'
ETH0_MAC='02:00:00:00:00:11'
ETH0_IP='192.168.1.10'
ETH0_MASK='255.255.255.0'
ETH0_TYPE='lan'
ETH1_MAC='02:00:00:00:00:22'
ETH2_MAC='02:00:00:00:00:33'
BRIDGE0='ETH1,ETH2'
BRIDGE0_RSTP='NO'"
    run_ctx || return 1
    if [ "$(file_md5 "$xml_file")" != "$_md5" ] || ! grep -q '\[WARN\].*BRIDGE0' "$LOG"; then
        echo "t14b duplicate ownership records modified XML"; return 1
    fi
}

# ---------------------------------------------------------------- 15
# Blocker 3 regression: failure reading //bridges/bridged (xml sel) leaves saved bridge
# membership unknown -> MUST fail closed (rc!=0, WARN, no IP applied to opt1, XML untouched).
t15() {
    _if='    <lan><descr>LAN</descr><enable/><if>vtnet0</if><spoofmac>02:00:00:00:00:11</spoofmac><ipaddr>192.168.1.10</ipaddr><subnet>24</subnet></lan>
    <opt1><descr>OPT1</descr><enable/><if>vtnet1</if><spoofmac>02:00:00:00:00:22</spoofmac></opt1>
    <opt2><descr>OPT2</descr><enable/><if>vtnet2</if><spoofmac>02:00:00:00:00:33</spoofmac></opt2>'
    _ex='  <bridges><bridged><members>opt1,opt2</members><descr>Admin Bridge</descr><bridgeif>bridge0</bridgeif></bridged></bridges>'
    sandbox t15 "$_if" "$_ex" || return 1
    _md5=$(file_md5 "$xml_file")
    write_ctx "NETWORK='YES'
ETH0_MAC='02:00:00:00:00:11'
ETH0_IP='192.168.1.10'
ETH0_MASK='255.255.255.0'
ETH0_TYPE='lan'
ETH1_MAC='02:00:00:00:00:22'
ETH1_IP='10.9.0.10'
ETH1_MASK='255.255.255.0'"
    _rc=0
    export MOCK_XML_FAIL_MATCH="bridges/bridged"
    run_ctx || _rc=$?
    unset MOCK_XML_FAIL_MATCH
    if [ "$_rc" -eq 0 ] \
        || [ "$(file_md5 "$xml_file")" != "$_md5" ] \
        || [ "$(xsel 'count(//interfaces/opt1/ipaddr)' "$xml_file")" != "0" ] \
        || grep -q '10\.9\.0\.10' "$IFACE_LOG" 2>/dev/null \
        || ! grep -q '\[WARN\].*<bridges>' "$LOG"; then
        echo "t15 bridged read failure did not fail closed (rc=$_rc)"; return 1
    fi
}

# ---------------------------------------------------------------- bridge filtering (contract v1)
BRF_D='pfcontext bridge filtering'
BRF_OWN_ITEMS="net.link.bridge.pfil_bridge=1|$BRF_D
net.link.bridge.pfil_member=0|$BRF_D"
BRF_WRITES='sysctl net.link.bridge.pfil_bridge=1
sysctl net.link.bridge.pfil_member=0'
# Items of /pfsense/sysctl in document order as "tunable=value|descr". Args: $1 - XML file.
brf_items() { "$REAL_XMLSTARLET" sel -t -m '/pfsense/sysctl/item' -v 'tunable' -o '=' -v 'value' -o '|' -v 'descr' -n "$1" 2>/dev/null || true; }
BRF_CTX="NETWORK='YES'
ETH0_MAC='02:00:00:00:00:11'
ETH0_IP='192.168.1.10'
ETH0_MASK='255.255.255.0'
ETH0_TYPE='lan'
ETH1_MAC='02:00:00:00:00:22'
ETH2_MAC='02:00:00:00:00:33'
BRIDGE0='ETH1,ETH2'"
BRF_LAN='    <lan><descr>LAN</descr><enable/><if>vtnet0</if><spoofmac>02:00:00:00:00:11</spoofmac><ipaddr>192.168.1.10</ipaddr><subnet>24</subnet></lan>'
# A log line matching $1 (grep -E) exists and appears at most once per pass ([RUN:id]; a
# re-run inside the same invocation is a pass of its own). Args: $1 - pattern, $2 - log. Returns: 0/1.
brf_once_per_pass() {
    _bop=$(grep -E "$1" "$2" 2>/dev/null | sed -n 's/.*\[RUN:\([^]]*\)\].*/\1/p')
    [ -n "$_bop" ] && [ -z "$(printf '%s\n' "$_bop" | sort | uniq -d)" ]
}
# sysctl section with the given items ("tunable|value|descr" args). Output: XML text.
brf_section() {
    printf '  <sysctl>\n'
    for _bs in "$@"; do
        printf '    <item><tunable>%s</tunable><value>%s</value><descr>%s</descr></item>\n' "${_bs%%|*}" "$(printf '%s' "${_bs#*|}" | cut -d'|' -f1)" "${_bs##*|}"
    done
    printf '  </sysctl>'
}

# ---------------------------------------------------------------- 16
# Bridge filtering in config.xml (contract v1, cases 1-5): foreign bridge or admin item -> one WARN
# and no item; both own present -> UNCHANGED; one present -> the other added; --early writes XML
# only; PF_CONTEXT=NO and NETWORK!=YES add nothing; an upgrade adds the items without any reload;
# a repeat run changes nothing.
t16() {
    _other="net.inet.ip.forwarding|1|admin forwarding"
    # Case 1: no own bridge in the result (BRIDGE0 rejected: the same NIC twice) -> nothing.
    sandbox t16a || return 1
    write_ctx "$(printf '%s\n' "$BRF_CTX" | sed "s/^BRIDGE0=.*/BRIDGE0='ETH1,ETH1'/")"
    run_ctx || return 1
    if [ "$(xsel 'count(//sysctl)' "$xml_file")" != "0" ] || grep -q 'Bridge filtering\|bridge filtering' "$LOG" \
        || [ "$(count_lines "$SYSCTL_LOG")" -ne 0 ]; then
        echo "t16a items without an own bridge"; return 1
    fi
    # Case 2: foreign bridge present -> own bridge created, no item, one WARN naming it.
    sandbox t16b "$BRF_LAN
    <opt8><descr>OPT8</descr><enable/><if>vtnet8</if><spoofmac>02:00:00:00:00:88</spoofmac></opt8>
    <opt9><descr>OPT9</descr><enable/><if>vtnet9</if><spoofmac>02:00:00:00:00:99</spoofmac></opt9>" \
        '  <bridges><bridged><members>opt8,opt9</members><descr>Admin Bridge</descr><bridgeif>bridge0</bridgeif></bridged></bridges>' || return 1
    add_nic "$d/net" vtnet8 "02:00:00:00:00:88"
    add_nic "$d/net" vtnet9 "02:00:00:00:00:99"
    write_ctx "$BRF_CTX"
    run_ctx || return 1
    if [ "$(xsel "count(//bridges/bridged[bridgeif='bridge1'])" "$xml_file")" != "1" ] \
        || [ "$(xsel 'count(//sysctl/item)' "$xml_file")" != "0" ] \
        || ! brf_once_per_pass '\[WARN\].*Bridge filtering not switched to the bridge interface: foreign bridge bridge0 present' "$LOG" \
        || [ "$(count_lines "$SYSCTL_LOG")" -ne 0 ]; then
        echo "t16b foreign bridge"; grep -i "filtering" "$LOG"; cat "$SYSCTL_LOG" 2>/dev/null; return 1
    fi
    # Case 3: an admin item for either tunable -> nothing changed, one WARN naming the tunable.
    for _k in member mixed; do
        case "$_k" in
            member) _sec=$(brf_section "$_other" "net.link.bridge.pfil_member|1|admin") ; _name='pfil_member)' ;;
            mixed) _sec=$(brf_section "net.link.bridge.pfil_bridge|1|$BRF_D" "net.link.bridge.pfil_member|0|mine") ; _name='(net.link.bridge.pfil_member)' ;;
        esac
        sandbox "t16c_$_k" "" "$_sec" || return 1
        _before=$(brf_items "$xml_file")
        write_ctx "$BRF_CTX"
        run_ctx || return 1
        if [ "$(xsel 'count(//bridges/bridged)' "$xml_file")" != "1" ] || [ "$(brf_items "$xml_file")" != "$_before" ] \
            || ! brf_once_per_pass '\[WARN\].*Bridge filtering not switched.*admin kept' "$LOG" \
            || ! grep -qF "$_name" "$LOG" || grep -q 'admin kept (net.link.bridge.pfil_bridge' "$LOG" \
            || [ "$(count_lines "$SYSCTL_LOG")" -ne 0 ]; then
            echo "t16c_$_k admin item"; brf_items "$xml_file"; grep -iE "filtering|WARN" "$LOG"; cat "$SYSCTL_LOG" 2>/dev/null; return 1
        fi
    done
    # Case 4: both own items present (with another admin item) -> unchanged, no duplicate.
    sandbox t16d "" "$(brf_section "$_other" "net.link.bridge.pfil_bridge|1|$BRF_D" "net.link.bridge.pfil_member|0|$BRF_D")" || return 1
    _before=$(brf_items "$xml_file")
    write_ctx "$BRF_CTX"
    run_ctx || return 1
    if [ "$(brf_items "$xml_file")" != "$_before" ] \
        || ! grep -q '\[INFO\].*UNCHANGED.*Bridge filtering on the bridge interface already' "$LOG"; then
        echo "t16d both own present"; return 1
    fi
}

t19() {
    _other="net.inet.ip.forwarding|1|admin forwarding"
    # Case 5: only own pfil_member present -> pfil_bridge added after the existing items.
    sandbox t16e "" "$(brf_section "$_other" "net.link.bridge.pfil_member|0|$BRF_D")" || return 1
    write_ctx "$BRF_CTX"
    run_ctx || return 1
    if [ "$(brf_items "$xml_file")" != "net.inet.ip.forwarding=1|admin forwarding
net.link.bridge.pfil_member=0|$BRF_D
net.link.bridge.pfil_bridge=1|$BRF_D" ] || ! grep -q 'CHANGED.*Staged bridge filtering.*(net.link.bridge.pfil_bridge=1)' "$LOG"; then
        echo "t16e one own item"; brf_items "$xml_file"; return 1
    fi
    # --early: XML items in the same commit as the bridge, no sysctl call.
    sandbox t16f || return 1
    write_ctx "$BRF_CTX"
    run_ctx --early || return 1
    if [ "$(brf_items "$xml_file")" != "$BRF_OWN_ITEMS" ] || [ "$(xsel 'count(//bridges/bridged)' "$xml_file")" != "1" ] \
        || [ "$(count_lines "$SYSCTL_LOG")" -ne 0 ]; then
        echo "t16f early"; return 1
    fi
    # PF_CONTEXT=NO: nothing at all.
    sandbox t16g || return 1
    _md5=$(file_md5 "$xml_file")
    write_ctx "PF_CONTEXT='NO'
$BRF_CTX"
    run_ctx || return 1
    if [ "$(file_md5 "$xml_file")" != "$_md5" ] || [ "$(count_lines "$SYSCTL_LOG")" -ne 0 ]; then
        echo "t16g PF_CONTEXT=NO"; return 1
    fi
    # Upgrade: an own bridge from an older version without the items. NETWORK=NO adds nothing;
    # NETWORK=YES adds both, no interface reload, <interfaces> unchanged; a repeat run is unchanged.
    sandbox t16h || return 1
    write_ctx "$BRF_CTX"
    run_ctx || return 1
    "$REAL_XMLSTARLET" ed -L -d '/pfsense/sysctl' "$xml_file" || return 1
    printf '0\n' > "$d/sysctl/pfil_bridge"; printf '1\n' > "$d/sysctl/pfil_member"
    : > "$SYSCTL_LOG"
    write_ctx "$(printf '%s\n' "$BRF_CTX" | sed "s/^NETWORK=.*/NETWORK='NO'/")"
    run_ctx || return 1
    if [ "$(xsel 'count(//sysctl)' "$xml_file")" != "0" ] || [ "$(count_lines "$SYSCTL_LOG")" -ne 0 ]; then
        echo "t16h NETWORK=NO added items"; return 1
    fi
    _ifs=$("$REAL_XMLSTARLET" sel -t -c '/pfsense/interfaces' "$xml_file")
    _bridges=$("$REAL_XMLSTARLET" sel -t -c '/pfsense/bridges' "$xml_file")
    : > "$PFSSH_LOG"
    write_ctx "$BRF_CTX"
    run_ctx || return 1
    if [ "$(brf_items "$xml_file")" != "$BRF_OWN_ITEMS" ] \
        || [ "$("$REAL_XMLSTARLET" sel -t -c '/pfsense/interfaces' "$xml_file")" != "$_ifs" ] \
        || [ "$("$REAL_XMLSTARLET" sel -t -c '/pfsense/bridges' "$xml_file")" != "$_bridges" ] \
        || grep -qE 'restartallwan|rc\.reload_all' "$PFSSH_LOG" 2>/dev/null \
        || [ "$(cat "$SYSCTL_LOG")" != "$BRF_WRITES" ]; then
        echo "t16h upgrade"; return 1
    fi
    _md5=$(file_md5 "$xml_file")
    : > "$XML_ED_LOG"; : > "$SYSCTL_LOG"
    run_ctx || return 1
    if [ "$(file_md5 "$xml_file")" != "$_md5" ] || [ "$(count_lines "$XML_ED_LOG")" -ne 0 ] \
        || [ "$(count_lines "$SYSCTL_LOG")" -ne 0 ]; then
        echo "t16h repeat"; return 1
    fi
}

# ---------------------------------------------------------------- removal (stage 7, contract v5)
RM_REC='confirmed|0|a1b2c3d4|bridge0|02:00:00:00:00:22|02:00:00:00:00:33'
RM_IF="$BRF_LAN
    <opt1><descr>OPT1</descr><enable/><if>vtnet1</if><spoofmac>02:00:00:00:00:22</spoofmac></opt1>
    <opt2><descr>OPT2</descr><enable/><if>vtnet2</if><spoofmac>02:00:00:00:00:33</spoofmac></opt2>
    <opt3><descr>BRIDGE0</descr><enable/><if>bridge0</if></opt3>"
RM_BR='  <bridges><bridged><members>opt1,opt2</members><descr>pfcontext BRIDGE0 #a1b2c3d4</descr><bridgeif>bridge0</bridgeif><enablestp/><proto>rstp</proto><stp>opt1,opt2</stp></bridged></bridges>'
RM_OTHER='net.inet.ip.forwarding|1|admin forwarding'
RM_CTX="NETWORK='YES'
ETH0_MAC='02:00:00:00:00:11'
ETH0_IP='192.168.1.10'
ETH0_MASK='255.255.255.0'
ETH0_TYPE='lan'
ETH1_MAC='02:00:00:00:00:22'
ETH2_MAC='02:00:00:00:00:33'"
# Sandbox with the own bridge BRIDGE0 (opt1,opt2 -> bridge0, role opt3), its confirmed record and
# the own filtering items next to an admin item. Args: $1 - case, $2 - optional extra XML,
# $3 - optional interfaces XML (default RM_IF).
rm_sandbox() {
    sandbox "$1" "${3:-$RM_IF}" "$RM_BR
$(brf_section "$RM_OTHER" "net.link.bridge.pfil_bridge|1|$BRF_D" "net.link.bridge.pfil_member|0|$BRF_D")${2:+
$2}" || return 1
    printf '%s\n' "$RM_REC" > "$BRIDGES_FILE"
}
# Expect nothing changed: config.xml and the records byte for byte. Args: $1 - name, $2 - xml md5,
# $3 - records md5. Returns: 0/1.
rm_untouched() {
    if [ "$(file_md5 "$xml_file")" != "$2" ] || [ "$(file_md5 "$BRIDGES_FILE")" != "$3" ] \
        || grep -q 'pfctxBridgeDestroy' "$PFSSH_LOG" 2>/dev/null; then
        echo "$1: changed"; return 1
    fi
}

# ---------------------------------------------------------------- 17
# Removal of an own bridge without BRIDGEn in config.xml (contract v5 sections 1-2): bridged,
# optM, the record line and the own filtering items go in one write, member roles and admin
# items stay; BRIDGE0='' / NETWORK!=YES / PF_CONTEXT=NO / an unread context remove nothing;
# foreign, label-only and intent bridges are never removed; references, an optM field of the
# admin, another MAC pair, an address on the live bridge refuse with one WARN; early writes
# XML only (removing line kept); NOT_SAVED puts confirmed back; two own bridges keep the
# filtering; the startup reconciliation of removing lines; a repeat run is unchanged.
t17() {
    rm_sandbox t17a || return 1
    write_ctx "$RM_CTX"
    run_ctx || return 1
    if [ "$(xsel 'count(//bridges/bridged)' "$xml_file")" != "0" ] \
        || [ "$(xsel 'count(//interfaces/opt3)' "$xml_file")" != "0" ] \
        || [ "$(xsel 'count(//interfaces/opt1/enable) + count(//interfaces/opt2/enable)' "$xml_file")" != "2" ] \
        || [ "$(xsel '//interfaces/opt1/if' "$xml_file")|$(xsel '//interfaces/opt2/spoofmac' "$xml_file")" != "vtnet1|02:00:00:00:00:33" ] \
        || [ "$(brf_items "$xml_file")" != "net.inet.ip.forwarding=1|admin forwarding" ] \
        || [ -e "$BRIDGES_FILE" ] \
        || ! grep -q '\[INFO\].*CHANGED.*Removed bridge BRIDGE0 (bridge0) from config.xml' "$LOG" \
        || grep -qE 'restartallwan|rc\.reload_all' "$PFSSH_LOG" 2>/dev/null; then
        echo "t17a removal"; brf_items "$xml_file"; cat "$BRIDGES_FILE" 2>/dev/null; grep -i 'bridge' "$LOG" | tail -5; return 1
    fi
    _md5=$(file_md5 "$xml_file")
    : > "$XML_ED_LOG"; : > "$LOG"
    run_ctx || return 1
    if [ "$(file_md5 "$xml_file")" != "$_md5" ] || [ "$(count_lines "$XML_ED_LOG")" -ne 0 ] || grep -q 'Removed' "$LOG"; then
        echo "t17a repeat"; return 1
    fi
    # BRIDGE0='' is set and invalid: WARN, not removed.
    rm_sandbox t17b || return 1
    _x=$(file_md5 "$xml_file"); _r=$(file_md5 "$BRIDGES_FILE")
    write_ctx "$RM_CTX
BRIDGE0=''"
    run_ctx || return 1
    rm_untouched t17b "$_x" "$_r" || return 1
    grep -q '\[WARN\].*BRIDGE0' "$LOG" || { echo "t17b no WARN"; return 1; }
    # NETWORK!=YES and PF_CONTEXT=NO remove nothing.
    for _k in network pfno; do
        rm_sandbox "t17c_$_k" || return 1
        _x=$(file_md5 "$xml_file"); _r=$(file_md5 "$BRIDGES_FILE")
        case "$_k" in
            network) write_ctx "$(printf '%s\n' "$RM_CTX" | sed "s/^NETWORK=.*/NETWORK='NO'/")" ;;
            pfno) write_ctx "PF_CONTEXT='NO'
$RM_CTX" ;;
        esac
        run_ctx || return 1
        rm_untouched "t17c_$_k" "$_x" "$_r" || return 1
    done
    # The context is not read (CD-ROM missing, context.sh missing, PF_CONTEXT invalid): nothing.
    for _k in nocd noctx badpf; do
        rm_sandbox "t17d_$_k" || return 1
        _x=$(file_md5 "$xml_file"); _r=$(file_md5 "$BRIDGES_FILE")
        write_ctx "$RM_CTX"
        _mf=0
        case "$_k" in
            nocd) _mf=1; rm -f "$d/mnt/context.sh" ;;
            noctx) rm -f "$d/mnt/context.sh" ;;
            badpf) write_ctx "PF_CONTEXT='MAYBE'
$RM_CTX" ;;
        esac
        export MOCK_MOUNT_FAIL=$_mf PFCTX_MAX_RERUNS=0
        run_ctx >/dev/null 2>&1 || true
        unset MOCK_MOUNT_FAIL PFCTX_MAX_RERUNS
        rm_untouched "t17d_$_k" "$_x" "$_r" || return 1
    done
    # Foreign bridge, label without a record, intent record (other MAC pair): never removed.
    for _k in foreign norecord intent; do
        case "$_k" in
            foreign) sandbox "t17e_$_k" "$RM_IF" "$(printf '%s\n' "$RM_BR" | sed 's/pfcontext BRIDGE0 #a1b2c3d4/Admin Bridge/')" || return 1
                printf '%s\n' "$RM_REC" > "$BRIDGES_FILE" ;;
            norecord) rm_sandbox "t17e_$_k" || return 1; printf 'confirmed|1|89abcdef|bridge1|02:00:00:00:00:44|02:00:00:00:00:55\n' > "$BRIDGES_FILE" ;;
            intent) rm_sandbox "t17e_$_k" || return 1; printf 'intent|0|a1b2c3d4|bridge0|02:00:00:00:00:22|02:00:00:00:00:44\n' > "$BRIDGES_FILE" ;;
        esac
        _x=$(file_md5 "$xml_file")
        write_ctx "$RM_CTX"
        run_ctx || return 1
        if [ "$(xsel 'count(//bridges/bridged)' "$xml_file")" != "1" ] || [ "$(xsel 'count(//interfaces/opt3)' "$xml_file")" != "1" ] \
            || grep -q 'Removed bridge' "$LOG"; then
            echo "t17e_$_k removed"; return 1
        fi
    done
}

t20() {
    # References to opt3/bridge0 elsewhere: refused, one WARN with the path, byte for byte.
    for _k in 'filter|<filter><rule><interface>opt3</interface></rule></filter>|filter/rule/interface' \
        'nat|<nat><outbound><rule><interface>opt3</interface></rule></outbound></nat>|nat/outbound/rule/interface' \
        'group|<ifgroups><ifgroupentry><members>lan opt3</members><ifname>G</ifname></ifgroupentry></ifgroups>|ifgroups/ifgroupentry/members' \
        'vlan|<vlans><vlan><if>bridge0</if><tag>5</tag></vlan></vlans>|vlans/vlan/if' \
        'net|<filter><rule><source><network>opt3ip</network></source></rule></filter>|filter/rule/source/network'; do
        _n="${_k%%|*}"; _r2="${_k#*|}"; _xmlx="  ${_r2%%|*}"; _path="${_r2#*|}"
        rm_sandbox "t17f_$_n" "$_xmlx" || return 1
        _x=$(file_md5 "$xml_file"); _r=$(file_md5 "$BRIDGES_FILE")
        write_ctx "$RM_CTX"
        run_ctx || return 1
        rm_untouched "t17f_$_n" "$_x" "$_r" || return 1
        brf_once_per_pass "\[WARN\].*BRIDGE0.*referenced.*$_path" "$LOG" || { echo "t17f_$_n WARN"; grep WARN "$LOG"; return 1; }
    done
    # optM with a field pfcontext does not write (ipaddr, mtu, empty gateway): refused.
    for _k in 'ip|<ipaddr>10.0.0.1</ipaddr><subnet>24</subnet>|ipaddr, subnet' 'mtu|<mtu>9000</mtu>|mtu' 'gw|<gateway/>|gateway'; do
        _n="${_k%%|*}"; _r2="${_k#*|}"; _fld="${_r2%%|*}"; _names="${_r2#*|}"
        rm_sandbox "t17g_$_n" "" "$(printf '%s\n' "$RM_IF" | sed "s|<if>bridge0</if></opt3>|<if>bridge0</if>${_fld}</opt3>|")" || return 1
        _x=$(file_md5 "$xml_file"); _r=$(file_md5 "$BRIDGES_FILE")
        write_ctx "$RM_CTX"
        run_ctx || return 1
        rm_untouched "t17g_$_n" "$_x" "$_r" || return 1
        brf_once_per_pass "\[WARN\].*BRIDGE0.*opt3.*($_names)" "$LOG" || { echo "t17g_$_n WARN"; grep WARN "$LOG"; return 1; }
    done
    # The MAC pair of the record differs (a card was swapped): not removed.
    rm_sandbox t17h || return 1
    printf 'confirmed|0|a1b2c3d4|bridge0|02:00:00:00:00:22|02:00:00:00:00:44\n' > "$BRIDGES_FILE"
    _x=$(file_md5 "$xml_file")
    write_ctx "$RM_CTX"
    run_ctx || return 1
    [ "$(file_md5 "$xml_file")" = "$_x" ] || { echo "t17h pair mismatch removed"; return 1; }
    # An address on the live bridge0: refused.
    rm_sandbox t17i || return 1
    add_live_bridge "$d/net" bridge0 vtnet1 vtnet2
    printf 'IP=10.5.5.5|255.255.255.0\n' >> "$d/net/ifaces/bridge0"
    _x=$(file_md5 "$xml_file"); _r=$(file_md5 "$BRIDGES_FILE")
    write_ctx "$RM_CTX"
    run_ctx || return 1
    rm_untouched t17i "$_x" "$_r" || return 1
    brf_once_per_pass '\[WARN\].*BRIDGE0.*bridge0.*address' "$LOG" || { echo "t17i WARN"; return 1; }
}

t21() {
    # --early: XML only, the record becomes removing; the next normal run drops it (no live bridge).
    rm_sandbox t17j || return 1
    write_ctx "$RM_CTX"
    run_ctx --early || return 1
    if [ "$(xsel 'count(//bridges/bridged)' "$xml_file")" != "0" ] \
        || [ "$(cat "$BRIDGES_FILE" 2>/dev/null)" != "removing|0|a1b2c3d4|bridge0|02:00:00:00:00:22|02:00:00:00:00:33" ] \
        || [ "$(count_lines "$SYSCTL_LOG")" -ne 0 ] || grep -q 'pfctxBridgeDestroy' "$PFSSH_LOG" 2>/dev/null; then
        echo "t17j early"; cat "$BRIDGES_FILE" 2>/dev/null; return 1
    fi
    run_ctx || return 1
    [ ! -e "$BRIDGES_FILE" ] || { echo "t17j removing line not dropped"; return 1; }
    # NOT_SAVED: removing goes back to confirmed, the bridge stays.
    rm_sandbox t17k || return 1
    : > "$d/concurrent.trig"
    write_ctx "$RM_CTX"
    _rc=0
    export MOCK_CONCURRENT_EDIT_XML="$d/concurrent.trig" PFCTX_MAX_RERUNS=0
    run_ctx || _rc=$?
    unset MOCK_CONCURRENT_EDIT_XML PFCTX_MAX_RERUNS
    if [ "$_rc" -eq 0 ] || [ "$(cat "$BRIDGES_FILE")" != "$RM_REC" ] \
        || [ "$(xsel 'count(//bridges/bridged)' "$xml_file")" != "1" ]; then
        echo "t17k NOT_SAVED (rc=$_rc)"; cat "$BRIDGES_FILE"; return 1
    fi
    # Two own bridges: removing BRIDGE1 keeps BRIDGE0 and the filtering items.
    rm_sandbox t17l "  <bridges><bridged><members>opt4,opt5</members><descr>pfcontext BRIDGE1 #b1b2c3d4</descr><bridgeif>bridge1</bridgeif></bridged></bridges>" \
        "$RM_IF
    <opt4><descr>OPT4</descr><enable/><if>vtnet4</if><spoofmac>02:00:00:00:00:44</spoofmac></opt4>
    <opt5><descr>OPT5</descr><enable/><if>vtnet5</if><spoofmac>02:00:00:00:00:55</spoofmac></opt5>
    <opt6><descr>BRIDGE1</descr><enable/><if>bridge1</if></opt6>" || return 1
    "$REAL_XMLSTARLET" ed -L -m '/pfsense/bridges[2]/bridged' '/pfsense/bridges[1]' -d '/pfsense/bridges[2]' "$xml_file" || return 1
    add_nic "$d/net" vtnet4 "02:00:00:00:00:44"
    add_nic "$d/net" vtnet5 "02:00:00:00:00:55"
    printf '%s\nconfirmed|1|b1b2c3d4|bridge1|02:00:00:00:00:44|02:00:00:00:00:55\n' "$RM_REC" > "$BRIDGES_FILE"
    write_ctx "$RM_CTX
ETH4_MAC='02:00:00:00:00:44'
ETH5_MAC='02:00:00:00:00:55'
BRIDGE0='ETH1,ETH2'"
    run_ctx || return 1
    if [ "$(xsel 'count(//bridges/bridged)' "$xml_file")" != "1" ] || [ "$(xsel 'count(//interfaces/opt6)' "$xml_file")" != "0" ] \
        || [ "$(xsel '//bridges/bridged/bridgeif' "$xml_file")" != "bridge0" ] \
        || [ "$(brf_items "$xml_file")" != "net.inet.ip.forwarding=1|admin forwarding
$BRF_OWN_ITEMS" ] || [ "$(cat "$BRIDGES_FILE")" != "$RM_REC" ]; then
        echo "t17l two bridges"; brf_items "$xml_file"; cat "$BRIDGES_FILE"; return 1
    fi
    # Reconciliation: removing + the same full tuple in XML -> confirmed (BRIDGE0 given: kept);
    # removing + the same id with another pair -> stays removing with a WARN;
    # removing + no bridge in XML + no live bridge -> dropped.
    rm_sandbox t17m || return 1
    printf 'removing|0|a1b2c3d4|bridge0|02:00:00:00:00:22|02:00:00:00:00:33\n' > "$BRIDGES_FILE"
    write_ctx "$RM_CTX
BRIDGE0='ETH1,ETH2'"
    run_ctx || return 1
    [ "$(cat "$BRIDGES_FILE")" = "$RM_REC" ] && [ "$(xsel 'count(//bridges/bridged)' "$xml_file")" = "1" ] || { echo "t17m back to confirmed"; cat "$BRIDGES_FILE"; return 1; }
    rm_sandbox t17n || return 1
    printf 'removing|0|a1b2c3d4|bridge0|02:00:00:00:00:22|02:00:00:00:00:44\n' > "$BRIDGES_FILE"
    _x=$(file_md5 "$xml_file")
    write_ctx "$RM_CTX"
    run_ctx || return 1
    if [ "$(cat "$BRIDGES_FILE")" != "removing|0|a1b2c3d4|bridge0|02:00:00:00:00:22|02:00:00:00:00:44" ] \
        || [ "$(file_md5 "$xml_file")" != "$_x" ] || ! grep -q '\[WARN\].*removing.*BRIDGE0' "$LOG"; then
        echo "t17n same id other pair"; cat "$BRIDGES_FILE"; grep WARN "$LOG"; return 1
    fi
    sandbox t17o || return 1
    printf 'removing|0|a1b2c3d4|bridge0|02:00:00:00:00:22|02:00:00:00:00:33\n' > "$BRIDGES_FILE"
    write_ctx "$RM_CTX"
    run_ctx --early || return 1
    [ ! -e "$BRIDGES_FILE" ] || { echo "t17o removing without bridge not dropped"; return 1; }
}

# ---------------------------------------------------------------- 18
# One card of an own bridge swapped (contract v5 section 3): the transit record
# transit|n|<new id>|bridgeif|<old pair> is written with the intent line of the new pair before
# config.xml is written; SAVED -> confirmed new pair + transit; NOT_SAVED -> both gone, old confirmed
# stays. Startup reconciliation: transit + the bridge with the new id and pair + a live bridge ->
# kept; transit + the old bridge (commit not done) -> dropped; no live bridge -> dropped; an
# interruption between the commit and the records -> confirmed new + transit. Both cards swapped and
# an RSTP change write no transit; an RSTP change while a transit is open carries it to the new id;
# another pair change while a transit is open writes none. The saved <stp> list pfcontext wrote may
# name the old card's role; other per-member lists may not.
SW_NEW='02:00:00:00:00:22|02:00:00:00:00:44'
SW_OLD='02:00:00:00:00:22|02:00:00:00:00:33'
sw_sandbox() {
    rm_sandbox "$1" || return 1
    add_nic "$d/net" vtnet3 "02:00:00:00:00:44"
    add_nic "$d/net" vtnet4 "02:00:00:00:00:55"
    add_live_bridge "$d/net" bridge0 vtnet1 vtnet2
}
sw_ctx() {
    write_ctx "$RM_CTX
ETH3_MAC='02:00:00:00:00:44'
ETH4_MAC='02:00:00:00:00:55'
BRIDGE0='$1'"
    [ -z "${2:-}" ] || printf "BRIDGE0_RSTP='%s'\n" "$2" >> "$d/mnt/context.sh"
}
sw_id() { sed -n 's/^confirmed|0|\([0-9a-f]*\)|.*/\1/p' "$BRIDGES_FILE"; }
t18() {
    sw_sandbox t18a || return 1
    sw_ctx 'ETH1,ETH3'
    export MOCK_SNAP_BRIDGES="$d/snap"
    run_ctx --early || { unset MOCK_SNAP_BRIDGES; return 1; }
    unset MOCK_SNAP_BRIDGES
    _id=$(sw_id)
    if [ -z "$_id" ] || [ "$_id" = "a1b2c3d4" ] \
        || [ "$(cat "$BRIDGES_FILE")" != "confirmed|0|$_id|bridge0|$SW_NEW
transit|0|$_id|bridge0|$SW_OLD" ] \
        || [ "$(cat "$d/snap" 2>/dev/null)" != "$RM_REC
intent|0|$_id|bridge0|$SW_NEW
transit|0|$_id|bridge0|$SW_OLD" ] \
        || [ "$(xsel "//bridges/bridged[descr='pfcontext BRIDGE0 #$_id']/members" "$xml_file")" != "opt1,opt4" ] \
        || [ "$(xsel "//bridges/bridged[descr='pfcontext BRIDGE0 #$_id']/stp" "$xml_file")" != "opt1,opt4" ] \
        || [ "$(xsel "//interfaces/opt4/if" "$xml_file")" != "vtnet3" ] \
        || [ "$(xsel "count(//interfaces/opt2[if='vtnet2'])" "$xml_file")" != "1" ]; then
        echo "t18a swap"; cat "$BRIDGES_FILE"; echo ---; cat "$d/snap" 2>/dev/null; grep -E 'WARN|Staged' "$LOG"; return 1
    fi
    # The live bridge is still there: the transit record is kept (nothing else changes).
    _x=$(file_md5 "$xml_file"); _f=$(file_md5 "$BRIDGES_FILE")
    run_ctx --early || return 1
    rm_untouched t18a_keep "$_x" "$_f" || return 1
    # No live bridge (after a reboot before the early run): dropped.
    rm -f "$d/net/ifaces/bridge0"
    run_ctx --early || return 1
    [ "$(cat "$BRIDGES_FILE")" = "confirmed|0|$_id|bridge0|$SW_NEW" ] || { echo "t18a no live bridge"; cat "$BRIDGES_FILE"; return 1; }

    # NOT_SAVED: intent and transit gone, the old confirmed line stays.
    sw_sandbox t18b || return 1
    sw_ctx 'ETH1,ETH3'
    : > "$d/concurrent.trig"
    export MOCK_CONCURRENT_EDIT_XML="$d/concurrent.trig" PFCTX_MAX_RERUNS=0
    run_ctx --early || true
    unset MOCK_CONCURRENT_EDIT_XML PFCTX_MAX_RERUNS
    [ "$(cat "$BRIDGES_FILE")" = "$RM_REC" ] || { echo "t18b NOT_SAVED"; cat "$BRIDGES_FILE"; return 1; }

    # Both cards swapped / RSTP only: no transit.
    for _k in both:ETH3,ETH4: rstp:ETH1,ETH2:NO; do
        _kk="${_k%%:*}"; _r="${_k#*:}"; _b="${_r%%:*}"; _r="${_r#*:}"
        sw_sandbox "t18c_$_kk" || return 1
        sw_ctx "$_b" "$_r"
        run_ctx --early || return 1
        _p="$SW_OLD"; [ "$_kk" = "both" ] && _p='02:00:00:00:00:44|02:00:00:00:00:55'
        if [ "$(count_lines "$BRIDGES_FILE")" -ne 1 ] || ! grep -qx "confirmed|0|[0-9a-f]\{8\}|bridge0|$_p" "$BRIDGES_FILE" \
            || grep -q 'a1b2c3d4' "$BRIDGES_FILE"; then
            echo "t18c_$_kk"; cat "$BRIDGES_FILE"; return 1
        fi
    done
}

t22() {
    # Reconciliation: the commit was not done (old bridge in config.xml) -> intent and transit dropped.
    sw_sandbox t18d || return 1
    printf '%s\nintent|0|0badc0de|bridge0|%s\ntransit|0|0badc0de|bridge0|%s\n' "$RM_REC" "$SW_NEW" "$SW_OLD" > "$BRIDGES_FILE"
    sw_ctx 'ETH1,ETH2'
    run_ctx --early || return 1
    [ "$(cat "$BRIDGES_FILE")" = "$RM_REC" ] || { echo "t18d not committed"; cat "$BRIDGES_FILE"; return 1; }
    # Interrupted between the commit and the records update -> confirmed new + transit.
    sw_sandbox t18e || return 1
    sw_ctx 'ETH1,ETH3'
    run_ctx --early || return 1
    _id=$(sw_id)
    printf '%s\nintent|0|%s|bridge0|%s\ntransit|0|%s|bridge0|%s\n' "$RM_REC" "$_id" "$SW_NEW" "$_id" "$SW_OLD" > "$BRIDGES_FILE"
    run_ctx --early || return 1
    [ "$(cat "$BRIDGES_FILE")" = "confirmed|0|$_id|bridge0|$SW_NEW
transit|0|$_id|bridge0|$SW_OLD" ] || { echo "t18e after commit"; cat "$BRIDGES_FILE"; return 1; }
    # A transit whose old pair is not one card away from the saved pair is dropped.
    printf 'confirmed|0|%s|bridge0|%s\ntransit|0|%s|bridge0|02:00:00:00:00:55|02:00:00:00:00:66\n' "$_id" "$SW_NEW" "$_id" > "$BRIDGES_FILE"
    run_ctx --early || return 1
    [ "$(cat "$BRIDGES_FILE")" = "confirmed|0|$_id|bridge0|$SW_NEW" ] || { echo "t18e bad transit"; cat "$BRIDGES_FILE"; return 1; }
    # A transit line without the record of its bridge (no confirmed or intent line) is dropped.
    printf 'transit|0|%s|bridge0|%s\n' "$_id" "$SW_OLD" > "$BRIDGES_FILE"
    run_ctx --early || true
    ! grep -q '^transit|' "$BRIDGES_FILE" 2>/dev/null || { echo "t18e transit without record"; cat "$BRIDGES_FILE"; return 1; }

    # RSTP change while a transit is open: the transit follows the new id.
    sw_sandbox t18f || return 1
    sw_ctx 'ETH1,ETH3'
    run_ctx --early || return 1
    sw_ctx 'ETH1,ETH3' NO
    run_ctx --early || return 1
    _id=$(sw_id)
    [ "$(cat "$BRIDGES_FILE")" = "confirmed|0|$_id|bridge0|$SW_NEW
transit|0|$_id|bridge0|$SW_OLD" ] || { echo "t18f carry"; cat "$BRIDGES_FILE"; return 1; }
    # Another pair change while a transit is open: no new transit, the old one goes.
    sw_ctx 'ETH1,ETH4'
    run_ctx --early || return 1
    if [ "$(count_lines "$BRIDGES_FILE")" -ne 1 ] || ! grep -qx "confirmed|0|[0-9a-f]\{8\}|bridge0|02:00:00:00:00:22|02:00:00:00:00:55" "$BRIDGES_FILE"; then
        echo "t18f second swap"; cat "$BRIDGES_FILE"; return 1
    fi

    # An admin per-member list (edge) naming the old card's role still refuses the swap.
    sandbox t18g "$RM_IF" "$(printf '%s\n' "$RM_BR" | sed 's|<stp>opt1,opt2</stp>|<stp>opt1,opt2</stp><edge>opt2</edge>|')" || return 1
    printf '%s\n' "$RM_REC" > "$BRIDGES_FILE"
    add_nic "$d/net" vtnet3 "02:00:00:00:00:44"
    sw_ctx 'ETH1,ETH3'
    _x=$(file_md5 "$xml_file"); _f=$(file_md5 "$BRIDGES_FILE")
    run_ctx --early || return 1
    rm_untouched t18g "$_x" "$_f" || return 1
    grep -q "\[WARN\].*BRIDGE0: bridge bridge0 references external role 'opt2'" "$LOG" || { echo "t18g WARN"; return 1; }
}

run_case 1  "Создание BRIDGE0 (RSTP=YES по умолчанию), владение 0644, без reload, sysctl только фильтрация моста, повтор UNCHANGED" t01
run_case 2  "BRIDGEn_RSTP (NO/Yes/неверный->WARN+YES), сохранение optM, правил и прочих полей bridged" t02
run_case 3  "Режим --early, откат intent при NOT_SAVED, сверка intent/confirmed при старте" t03
run_case 4  "Разбор и шлюзы: NETWORK!=YES, BRIDGE11 WARN, синтаксис, ETHx_IP игнор с WARN, отклонённый мост не ломает план" t04
run_case 5  "Запрет LAN/WAN (XML, LAN_IF, WAN/TYPE), дубль карты отклоняет оба BRIDGEn, независимый BRIDGE2 проходит" t05
run_case 6  "Запреты на участнике: disabled, LAGG, VLAN, QinQ, PPP, живой мост вне XML, другой сохранённый мост" t06
run_case 7  "Запреты: адреса/DHCP/IPv6/track6/GW/VIP/DHCP-сервер/RA/маршрут, чужой descr=BRIDGE0, IP на optM, span/edge" t07
run_case 8  "Чужие мосты, коллизия bridgeif (XML/live), чужая метка без записи/с другой парой MAC, снятие метки админом" t08
run_case 9  "Резерв участников сохранённых мостов без BRIDGEn, порядок optN после остальных ролей, повторное использование opt7" t09
run_case 10 "Пропавшая карта своего моста: WARN, без BRIDGEn мост не удаляется (XML/роли не трогаются); карта вернулась - удаляется" t10
run_case 11 "Очистка BRIDGE* и NETWORK в _ctx_exec_rerun перед повторным чтением контекста" t11
run_case 12 "Защита PFCTX_BRIDGES_FILE в _pfctx_ctl_vars и отказ при симлинке без порчи цели" t12
run_case 13 "Блокер 1: выбор роли участника (ручной VLAN, противоречие if/spoofmac, роль без spoofmac -> отказ без правки)" t13
run_case 14 "Блокер 2: неуникальный bridgeif и дубль записи владения -> отказ, чужой bridged не трогается" t14
run_case 16 "Фильтрация на интерфейсе моста в config.xml (часть 1): без своего моста, чужой мост, tunable админа - WARN, обе свои уже есть" t16
run_case 17 "Удаление своего моста без BRIDGEn (часть 1): bridged+optM+запись+свои tunables, повтор; BRIDGE0='', NETWORK, PF_CONTEXT, нечитаемый контекст; чужой/метка/intent" t17
run_case 15 "Блокер 3: ошибка чтения //bridges/bridged -> fail-closed (rc!=0, WARN, opt1 не получает IP)" t15
run_case 18 "Замена одной карты своего моста (часть 1): transit+intent до записи config.xml, SAVED/NOT_SAVED, замена обеих карт и RSTP без transit" t18
run_case 19 "Фильтрация на интерфейсе моста в config.xml (часть 2): одна своя запись, --early, PF_CONTEXT=NO, NETWORK, обновление без reload, повтор" t19
run_case 20 "Удаление своего моста без BRIDGEn (часть 2): ссылки на opt3/bridge0, поля optM, другая пара MAC, адрес на живом bridge0" t20
run_case 21 "Удаление своего моста без BRIDGEn (часть 3): --early, NOT_SAVED, два своих моста, сверка removing при старте" t21
run_case 22 "Замена одной карты своего моста (часть 2): сверка transit при старте, перенос transit на новый id при RSTP, повторная смена пары, список edge" t22
run_cases_wait

host_guard_fp "$TMPDIR_ROOT/host.guard.start" > "$TMPDIR_ROOT/host.guard.after"
if ! cmp -s "$TMPDIR_ROOT/host.guard.before" "$TMPDIR_ROOT/host.guard.after"; then
    _hg_chg=$(diff "$TMPDIR_ROOT/host.guard.before" "$TMPDIR_ROOT/host.guard.after" | sed -n 's/^[<>] //p' | tr '\n' ' ')
    report_case "0" "HOST GUARD: pfSense paths of the host changed" "FAIL" "$_hg_chg"
fi

echo "SUMMARY: PASS=$PASS_COUNT FAIL=$FAIL_COUNT SKIP=$SKIP_COUNT"
[ "$FAIL_COUNT" -eq 0 ]
