#!/bin/sh
# =============================================================================
# Script: test_bridge_live.sh
# Purpose: Isolated regression tests for BRIDGEn bridges part 2 (live creation
#   of absent own bridges on a running VM via pfctxBridgeCreate, never recreating
#   existing live bridges, generation/MAC/foreign-bridge/deferred-reload guards,
#   failure handling without XML rollback, PHP playback unit checks, packaging).
# Inputs:
#   PFCTX_SRC_DIR (optional, defaults to repo root), PHP_BINARY, XMLSTARLET_BINARY,
#   PFCTX_CASE_JOBS (default 4).
# Outputs / Exit codes:
#   PASS/FAIL/SKIP per scenario and SUMMARY line; exits 0 when FAIL=0.
# Dependencies: tests/lib_common.sh, tests/lib_netmock.sh, php, xmlstarlet, md5sum, flock.
# Modified files: only its own mktemp directory (removed on exit).
# Side effects: none outside sandbox; all OS mutators are mocks.
# FreeBSD / pfSense specifics: mocks emulate FreeBSD ifconfig bridge output (member/STP)
#   and pfSense pfSsh.php playback pfctxBridgeCreate / restartallwan.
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
BRIDGE_PHP="$SRC_DIR/etc/phpshellsessions/pfctxBridgeCreate"
BUILD_PKG="$SRC_DIR/build-package.sh"
TEST_PKG="$SRC_DIR/tests/test_packaging.sh"

PASS_COUNT=0
FAIL_COUNT=0
SKIP_COUNT=0

PHP_REAL=$(first_executable "${PHP_BINARY:-php}" php php8.3 /opt/pf/php-tools/extracted/usr/bin/php8.3 || true)
REAL_XMLSTARLET=$(first_executable "${XMLSTARLET_BINARY:-xmlstarlet}" xmlstarlet xml /opt/pf/php-tools/extracted/usr/bin/xmlstarlet || true)
REAL_MD5SUM=$(first_executable md5sum || true)
REAL_FLOCK=$(first_executable flock || true)
if [ -z "$PHP_REAL" ] || [ -z "$REAL_XMLSTARLET" ] || [ -z "$REAL_MD5SUM" ] || [ -z "$REAL_FLOCK" ]; then
    report_case "0" "Dependencies (php, xmlstarlet, md5sum, flock)" "SKIP" "dependency_missing"
    echo "SUMMARY: PASS=$PASS_COUNT FAIL=$FAIL_COUNT SKIP=$SKIP_COUNT"
    exit 0
fi

PFCTX_CASE_JOBS="${PFCTX_CASE_JOBS:-4}"
TMPDIR_ROOT=$(umask 077 && mktemp -d "${TMPDIR:-/tmp}/pfctx_brlive.XXXXXX")
trap 'rm -rf "$TMPDIR_ROOT"' EXIT
MOCK_BIN="$TMPDIR_ROOT/bin"
mkdir -p "$MOCK_BIN"

netmock_install "$MOCK_BIN"

# Extend ifconfig mock:
# - supports MEMBER=dev|flags lines and IP6=... lines on read;
# - supports `ifconfig <dev> up` (updates FLAGS=UP and records order in CALL_ORDER_LOG);
# - rejects `ifconfig <dev> destroy` as forbidden.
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
if [ "\$#" -eq 2 ] && [ "\$2" = "destroy" ]; then
    echo "FORBIDDEN ifconfig \$1 destroy" >> "\${FORBIDDEN_OPS_LOG:-/dev/null}"
    echo "ifconfig \$1 destroy" >> "\${IFACE_LOG:-/dev/null}"
    exit 1
fi
if [ "\$#" -eq 2 ] && [ "\$2" = "up" ] && [ -n "\${MOCK_NET_DIR:-}" ] && [ -f "\$MOCK_NET_DIR/ifaces/\$1" ]; then
    echo "ifconfig \$1 up" >> "\${IFACE_LOG:-/dev/null}"
    echo "ifconfig \$1 up" >> "\${CALL_ORDER_LOG:-/dev/null}"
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
[ "\${1:-}" != "ed" ] || echo "xml \$*" >> "\${XML_ED_LOG:-/dev/null}"
exec "$REAL_XMLSTARLET" "\$@"
EOF
cat > "$MOCK_BIN/php" <<EOF
#!/bin/sh
exec "$PHP_REAL" "\$@"
EOF
cat > "$MOCK_BIN/flock" <<EOF
#!/bin/sh
exec "$REAL_FLOCK" "\$@"
EOF

# pfSsh.php mock supporting playback pfctxBridgeCreate and restartallwan fault injection.
cat > "$MOCK_BIN/pfSsh.php" <<EOF
#!/bin/sh
echo "pfSsh.php \$*" >> "\${PFSSH_LOG:-/dev/null}"
echo "pfSsh.php \$*" >> "\${CALL_ORDER_LOG:-/dev/null}"
if [ "\${1:-}" = "playback" ] && [ "\${2:-}" = "restartallwan" ]; then
    [ "\${MOCK_RELOAD_FAIL:-0}" != "1" ] || exit 1
    exit 0
fi
if [ "\${1:-}" = "playback" ] && [ "\${2:-}" = "pfctxBridgeCreate" ]; then
    echo "BRIDGE_CREATE if=\${PFCTX_BRIDGE_IF:-} n=\${PFCTX_BRIDGE_N:-} id=\${PFCTX_BRIDGE_ID:-}" >> "\${BR_CREATE_LOG:-/dev/null}"
    [ "\${MOCK_BR_CREATE_FAIL:-0}" != "1" ] || { echo "PFCTX_BRIDGE:configure_failed"; exit 1; }
    _bif="\${PFCTX_BRIDGE_IF:-}"
    [ -n "\$_bif" ] || { echo "PFCTX_BRIDGE:bad_request"; exit 1; }
    # Resolve member devices & STP from committed config.xml to emulate interface_bridge_configure().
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
    _cnt=0
    _oifs=\$IFS; IFS=','
    for _r in \$_mroles; do
        IFS=\$_oifs
        _dev=\$("$REAL_XMLSTARLET" sel -t -v "//interfaces/\${_r}/if[1]" "\${MOCK_XML_FILE:-}" 2>/dev/null || true)
        [ -n "\$_dev" ] || { IFS=','; continue; }
        _cnt=\$((_cnt + 1))
        if [ "\${MOCK_BR_CREATE_PARTIAL:-0}" = "1" ] && [ "\$_cnt" -gt 1 ]; then
            IFS=','; continue
        fi
        printf 'MEMBER=%s|%s\n' "\$_dev" "\$_mflags" >> "\$_bf"
        IFS=','
    done
    IFS=\$_oifs
    echo "PFCTX_BRIDGE:ok"
    exit 0
fi
exit 0
EOF

cat > "$MOCK_BIN/rc.reload_all" <<'EOF'
#!/bin/sh
echo "rc.reload_all $*" >> "${PFSSH_LOG:-/dev/null}"
[ "${MOCK_RELOAD_FAIL:-0}" != "1" ] || exit 1
exit 0
EOF
cat > "$MOCK_BIN/dns-reload" <<'EOF'
#!/bin/sh
exit 0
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

# Hookable netstat mock (can inject post-commit XML edit, NIC MAC change, foreign live bridge,
# or leftover apply.pending right after reload-iface.sh when after_reload checkpoint runs).
cat > "$MOCK_BIN/netstat" <<'EOF'
#!/bin/sh
PATH="/usr/bin:/bin"
if [ -n "${MOCK_POST_RELOAD_HOOK:-}" ] && [ -f "$MOCK_POST_RELOAD_HOOK" ] \
    && [ -n "${MOCK_XML_FILE:-}" ] && [ -f "$MOCK_XML_FILE" ] \
    && grep -q '<name>LANGW</name>\|<bridgeif>bridge0</bridgeif>' "$MOCK_XML_FILE" 2>/dev/null; then
    _rem=$(cat "$MOCK_POST_RELOAD_HOOK" 2>/dev/null || echo 1)
    case "$_rem" in ''|*[!0-9]*) _rem=1 ;; esac
    _rem=$((_rem - 1))
    if [ "$_rem" -le 0 ]; then
        rm -f "$MOCK_POST_RELOAD_HOOK"
        case "${MOCK_POST_RELOAD_ACTION:-}" in
            edit_xml)
                printf '\n<!-- post-commit WebGUI edit -->\n' >> "$MOCK_XML_FILE"
                ;;
            swap_mac)
                _tmp="${MOCK_NET_DIR}/ifaces/vtnet1.tmp.$$"
                sed 's/^MAC=.*/MAC=02:00:00:00:ff:ff/' "${MOCK_NET_DIR}/ifaces/vtnet1" > "$_tmp" && mv "$_tmp" "${MOCK_NET_DIR}/ifaces/vtnet1"
                ;;
            foreign_live_br)
                {
                    printf 'MAC=58:9c:fc:10:00:09\nFLAGS=UP\nDESCR=\n'
                    printf 'MEMBER=vtnet1|143<LEARNING,DISCOVER,AUTOEDGE,AUTOPTP>\n'
                } > "${MOCK_NET_DIR}/ifaces/bridge7"
                grep -qx 'bridge7' "${MOCK_NET_DIR}/if_order" 2>/dev/null || printf 'bridge7\n' >> "${MOCK_NET_DIR}/if_order"
                ;;
            stale_pending)
                printf 'pending=1\nreload_all=NO\nreload_iface=YES\n' > "${PFCTX_APPLY_PENDING_FILE}"
                ;;
        esac
    else
        printf '%s\n' "$_rem" > "$MOCK_POST_RELOAD_HOOK"
    fi
fi
echo "Routing tables"
echo "Internet:"
echo "Destination        Gateway            Netif"
if [ -f "${MOCK_ROUTES_FILE:-}" ]; then
    cat "$MOCK_ROUTES_FILE"
fi
exit 0
EOF
chmod +x "$MOCK_BIN/xml" "$MOCK_BIN/php" "$MOCK_BIN/flock" \
    "$MOCK_BIN/pfSsh.php" "$MOCK_BIN/rc.reload_all" "$MOCK_BIN/dns-reload" \
    "$MOCK_BIN/sysctl" "$MOCK_BIN/netstat"

xsel() { "$REAL_XMLSTARLET" sel -t -v "$1" "$2" 2>/dev/null || true; }
file_md5() { "$REAL_MD5SUM" "$1" | awk '{print $1}'; }
count_lines() { [ -f "$1" ] || { echo 0; return; }; wc -l < "$1" | tr -d '[:space:]'; }

write_xml() {
    _wx_out="$1"; _wx_if="${2:-}"; _wx_extra="${3:-}"
    {
        printf '<?xml version="1.0" encoding="utf-8"?>\n<pfsense>\n'
        printf '  <system>\n    <hostname>pfsense-brlive</hostname>\n    <domain>localdomain</domain>\n'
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

add_nic() {
    netmock_add_iface "$1" "$2" "$3" "${4:-UP}" "" "${5:-}" "${6:-}"
}

add_live_bridge() {
    _alb_dir="$1"; _alb_name="$2"; _alb_flags="$3"; shift 3
    netmock_add_iface "$_alb_dir" "$_alb_name" "58:9c:fc:10:00:01" "$_alb_flags" "" "" ""
    for _alb_m in "$@"; do
        printf 'MEMBER=%s\n' "$_alb_m" >> "$_alb_dir/ifaces/$_alb_name"
    done
}

sandbox() {
    d="$TMPDIR_ROOT/$1"
    mkdir -p "$d/backup" "$d/tmp" "$d/mnt" "$d/modules" "$d/events" "$d/net/ifaces" "$d/var_etc" "$d/ssh"
    for _v in PFCTX_EVENT_TYPE PFCTX_RERUN_COUNT PFCTX_LOCK_INHERITED _pfctx_rl_dir _pfctx_rl_pid \
              PFCTX_CLAIMED_EVENTS PFCTX_ERROR_CLASS PFCTX_ERROR_REASON PF_CONTEXT PF_CONTEXT_LOG_LEVEL \
              NETWORK WAN_GATEWAY WAN_IF LAN_IF RC_RELOAD_ALL RC_RELOAD_IFACE \
              MOCK_RELOAD_FAIL MOCK_BR_CREATE_FAIL MOCK_BR_CREATE_PARTIAL \
              MOCK_POST_RELOAD_HOOK MOCK_POST_RELOAD_ACTION; do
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
    printf 'nameserver 1.1.1.1\n' > "$d/resolv.conf"
    printf 'pfsense-brlive\n' > "$d/net/hostname"
    printf '192.168.1.0/24\tlink#1\tvtnet0\n' > "$d/net/routes"
    echo "Enabled" > "$d/pfctl.state"
    netmock_add_iface "$d/net" vtnet0 "02:00:00:00:00:11" UP "LAN" "192.168.1.10" "255.255.255.0"
    add_nic "$d/net" vtnet1 "02:00:00:00:00:22" DOWN
    add_nic "$d/net" vtnet2 "02:00:00:00:00:33" DOWN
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
        AUTHORIZED_KEYS_FILE="$d/authorized_keys" MOCK_XML_FILE="$xml_file" MOCK_NET_DIR="$d/net" \
        MOCK_HOSTNAME_FILE="$d/net/hostname" MOCK_ROUTES_FILE="$d/net/routes" MOCK_PFCTL_STATE_FILE="$d/pfctl.state" \
        IFACE_LOG="$d/iface.log" ROUTE_LOG="$d/route.log" SYSCTL_LOG="$d/sysctl.log" \
        CALL_ORDER_LOG="$d/order.log" BR_CREATE_LOG="$d/br_create.log" \
        HOSTNAME_LOG="$d/hostname.log" PFCTL_LOG="$d/pfctl.log" \
        XML_ED_LOG="$d/xmled.log" PFSSH_LOG="$d/pfssh.log" FORBIDDEN_OPS_LOG="$d/forbidden.log"
    mkdir -p "$d/sysctl"
    unset MOCK_SYSCTL_FAIL 2>/dev/null || true
    export MOCK_SYSCTL_DIR="$d/sysctl"
    netmock_patch_tree "$d" "$SRC_DIR" "$CONTEXT_ONLY" "$MOCK_BIN" "$MOCK_BIN:/usr/bin:/bin" || return 1
}

write_ctx() { printf '%s\n' "$1" > "$d/mnt/context.sh"; }
run_ctx() { sh "$d/ContextOnly" "$@"; }

# ---------------------------------------------------------------- 1
# Live creation of absent own bridge (RSTP=YES & RSTP=NO):
# exact order (members up -> pfctxBridgeCreate), topology verified,
# repeat run is strict UNCHANGED no-op, zero reload/sysctl/route mutations.
t01() {
    sandbox t01a || return 1
    write_ctx "NETWORK='YES'
ETH0_MAC='02:00:00:00:00:11'
ETH0_IP='192.168.1.10'
ETH0_MASK='255.255.255.0'
ETH0_TYPE='lan'
ETH1_MAC='02:00:00:00:00:22'
ETH2_MAC='02:00:00:00:00:33'
BRIDGE0='ETH1,ETH2'"
    run_ctx || return 1

    # Verify exact call sequence: members up BEFORE pfctxBridgeCreate.
    _want_ord="ifconfig vtnet1 up
ifconfig vtnet2 up
pfSsh.php playback pfctxBridgeCreate"
    if [ "$(cat "$CALL_ORDER_LOG" 2>/dev/null)" != "$_want_ord" ] \
        || [ "$(count_lines "$BR_CREATE_LOG")" -ne 1 ] \
        || ! grep -q '^BRIDGE_CREATE if=bridge0 n=0 id=[0-9a-f]\{8\}$' "$BR_CREATE_LOG" \
        || [ ! -f "$d/net/ifaces/bridge0" ] \
        || grep -qE 'restartallwan|rc\.reload_all' "$PFSSH_LOG" 2>/dev/null \
        || [ "$(cat "$SYSCTL_LOG" 2>/dev/null)" != "$BRF_WRITES" ] \
        || [ "$(count_lines "$ROUTE_LOG")" -ne 0 ] \
        || ! grep -q '\[INFO\].*Created live bridge BRIDGE0' "$LOG"; then
        echo "t01a live create failed"; return 1
    fi

    # Repeat run: bridge0 already exists and matches -> 0 ifconfig, 0 pfSsh, UNCHANGED!
    : > "$CALL_ORDER_LOG"
    : > "$BR_CREATE_LOG"
    : > "$XML_ED_LOG"
    run_ctx || return 1
    if [ "$(count_lines "$CALL_ORDER_LOG")" -ne 0 ] \
        || [ "$(count_lines "$BR_CREATE_LOG")" -ne 0 ] \
        || [ "$(count_lines "$XML_ED_LOG")" -ne 0 ]; then
        echo "t01a repeat run touched live bridge"; return 1
    fi

    # (b) RSTP=NO creates live bridge without STP flags and passes topology verification.
    sandbox t01b || return 1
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
    if [ "$(count_lines "$BR_CREATE_LOG")" -ne 1 ] \
        || grep -q 'STP' "$d/net/ifaces/bridge0" \
        || ! grep -q '\[INFO\].*Created live bridge BRIDGE0' "$LOG"; then
        echo "t01b RSTP=NO live create failed"; return 1
    fi
}

# ---------------------------------------------------------------- 2
# Live creation after --early (XML_COMMIT_STATE=UNCHANGED):
# --early writes XML only (0 live calls), then normal run creates absent bridge0 live.
t02() {
    sandbox t02 || return 1
    write_ctx "NETWORK='YES'
ETH0_MAC='02:00:00:00:00:11'
ETH0_IP='192.168.1.10'
ETH0_MASK='255.255.255.0'
ETH0_TYPE='lan'
ETH1_MAC='02:00:00:00:00:22'
ETH2_MAC='02:00:00:00:00:33'
BRIDGE0='ETH1,ETH2'"
    run_ctx --early || return 1
    if [ "$(count_lines "$BR_CREATE_LOG")" -ne 0 ] || [ -f "$d/net/ifaces/bridge0" ]; then
        echo "t02 early touched live bridge"; return 1
    fi
    : > "$XML_ED_LOG"
    run_ctx || return 1
    if [ "$(count_lines "$XML_ED_LOG")" -ne 0 ] \
        || [ "$(count_lines "$BR_CREATE_LOG")" -ne 1 ] \
        || [ ! -f "$d/net/ifaces/bridge0" ]; then
        echo "t02 normal run after early did not create bridge on UNCHANGED"; return 1
    fi
}

# ---------------------------------------------------------------- 3
# Existing live bridgeN differs from config.xml (members, STP, or member DOWN):
# NEVER destroy or recreate; log WARN "after reboot"; exit 0.
t03() {
    _if='    <lan><descr>LAN</descr><enable/><if>vtnet0</if><spoofmac>02:00:00:00:00:11</spoofmac><ipaddr>192.168.1.10</ipaddr><subnet>24</subnet></lan>
    <opt1><descr>OPT1</descr><enable/><if>vtnet1</if><spoofmac>02:00:00:00:00:22</spoofmac></opt1>
    <opt2><descr>OPT2</descr><enable/><if>vtnet2</if><spoofmac>02:00:00:00:00:33</spoofmac></opt2>
    <opt3><descr>BRIDGE0</descr><enable/><if>bridge0</if></opt3>'
    _ex='  <bridges><bridged><members>opt1,opt2</members><descr>pfcontext BRIDGE0 #a1b2c3d4</descr><bridgeif>bridge0</bridgeif><enablestp/><proto>rstp</proto><stp>opt1,opt2</stp></bridged></bridges>'
    _ctx="NETWORK='YES'
ETH0_MAC='02:00:00:00:00:11'
ETH0_IP='192.168.1.10'
ETH0_MASK='255.255.255.0'
ETH0_TYPE='lan'
ETH1_MAC='02:00:00:00:00:22'
ETH2_MAC='02:00:00:00:00:33'
BRIDGE0='ETH1,ETH2'"

    for _k in diff_members diff_stp member_down; do
        sandbox "t03_$_k" "$_if" "$_ex" || return 1
        printf 'confirmed|0|a1b2c3d4|bridge0|02:00:00:00:00:22|02:00:00:00:00:33\n' > "$BRIDGES_FILE"
        sed 's/^FLAGS=.*/FLAGS=UP/' "$d/net/ifaces/vtnet1" > "$d/net/ifaces/vtnet1.t" && mv "$d/net/ifaces/vtnet1.t" "$d/net/ifaces/vtnet1"
        sed 's/^FLAGS=.*/FLAGS=UP/' "$d/net/ifaces/vtnet2" > "$d/net/ifaces/vtnet2.t" && mv "$d/net/ifaces/vtnet2.t" "$d/net/ifaces/vtnet2"
        case "$_k" in
            diff_members)
                add_live_bridge "$d/net" bridge0 UP "vtnet1|1c7<LEARNING,DISCOVER,STP,AUTOEDGE,PTP,AUTOPTP>" ;;
            diff_stp)
                add_live_bridge "$d/net" bridge0 UP \
                    "vtnet1|143<LEARNING,DISCOVER,AUTOEDGE,AUTOPTP>" \
                    "vtnet2|143<LEARNING,DISCOVER,AUTOEDGE,AUTOPTP>" ;;
            member_down)
                sed 's/^FLAGS=.*/FLAGS=DOWN/' "$d/net/ifaces/vtnet2" > "$d/net/ifaces/vtnet2.t" && mv "$d/net/ifaces/vtnet2.t" "$d/net/ifaces/vtnet2"
                add_live_bridge "$d/net" bridge0 UP \
                    "vtnet1|1c7<LEARNING,DISCOVER,STP,AUTOEDGE,PTP,AUTOPTP>" \
                    "vtnet2|1c7<LEARNING,DISCOVER,STP,AUTOEDGE,PTP,AUTOPTP>" ;;
        esac
        write_ctx "$_ctx"
        run_ctx || { echo "t03_$_k rc!=0"; return 1; }
        if [ "$(count_lines "$BR_CREATE_LOG")" -ne 0 ] \
            || [ "$(count_lines "$IFACE_LOG")" -ne 0 ] \
            || [ "$(count_lines "$FORBIDDEN_OPS_LOG")" -ne 0 ] \
            || ! grep -q '\[WARN\].*BRIDGE0.*reboot' "$LOG"; then
            echo "t03_$_k recreated or missed WARN"; return 1
        fi
    done
}

# ---------------------------------------------------------------- 4
# External config.xml generation change after commit -> live bridge creation REFUSED!
t04() {
    sandbox t04 || return 1
    printf '2\n' > "$d/hook.trig"
    write_ctx "NETWORK='YES'
ETH0_MAC='02:00:00:00:00:11'
ETH0_IP='192.168.1.10'
ETH0_MASK='255.255.255.0'
ETH0_TYPE='lan'
ETH1_MAC='02:00:00:00:00:22'
ETH2_MAC='02:00:00:00:00:33'
BRIDGE0='ETH1,ETH2'"
    PFCTX_MAX_RERUNS=0 MOCK_POST_RELOAD_HOOK="$d/hook.trig" MOCK_POST_RELOAD_ACTION="edit_xml" run_ctx || return 1
    if [ "$(count_lines "$BR_CREATE_LOG")" -ne 0 ] \
        || [ "$(count_lines "$IFACE_LOG")" -ne 0 ] \
        || ! grep -q '\[WARN\].*generation' "$LOG"; then
        echo "t04 created bridge after XML generation changed"; return 1
    fi
}

# ---------------------------------------------------------------- 5
# Live member MAC changed OR member joined a foreign live bridge before live apply -> REFUSED!
t05() {
    # (a) Member NIC MAC swapped after commit.
    sandbox t05a || return 1
    printf '2\n' > "$d/hook.trig"
    write_ctx "NETWORK='YES'
ETH0_MAC='02:00:00:00:00:11'
ETH0_IP='192.168.1.10'
ETH0_MASK='255.255.255.0'
ETH0_TYPE='lan'
ETH1_MAC='02:00:00:00:00:22'
ETH2_MAC='02:00:00:00:00:33'
BRIDGE0='ETH1,ETH2'"
    PFCTX_MAX_RERUNS=0 MOCK_POST_RELOAD_HOOK="$d/hook.trig" MOCK_POST_RELOAD_ACTION="swap_mac" run_ctx || return 1
    if [ "$(count_lines "$BR_CREATE_LOG")" -ne 0 ] \
        || [ "$(count_lines "$IFACE_LOG")" -ne 0 ] \
        || ! grep -q '\[WARN\].*BRIDGE0' "$LOG"; then
        echo "t05a created bridge after member MAC changed"; return 1
    fi

    # (b) Member NIC joined foreign live bridge7 after commit.
    sandbox t05b || return 1
    printf '2\n' > "$d/hook.trig"
    write_ctx "NETWORK='YES'
ETH0_MAC='02:00:00:00:00:11'
ETH0_IP='192.168.1.10'
ETH0_MASK='255.255.255.0'
ETH0_TYPE='lan'
ETH1_MAC='02:00:00:00:00:22'
ETH2_MAC='02:00:00:00:00:33'
BRIDGE0='ETH1,ETH2'"
    PFCTX_MAX_RERUNS=0 MOCK_POST_RELOAD_HOOK="$d/hook.trig" MOCK_POST_RELOAD_ACTION="foreign_live_br" run_ctx || return 1
    if [ "$(count_lines "$BR_CREATE_LOG")" -ne 0 ] \
        || [ "$(count_lines "$IFACE_LOG")" -ne 0 ] \
        || ! grep -q '\[WARN\].*bridge7' "$LOG"; then
        echo "t05b created bridge while member in foreign live bridge7"; return 1
    fi
}

# ---------------------------------------------------------------- 6
# Deferred / failed reload blocks live bridge creation (both failed restartallwan
# and leftover PFCTX_APPLY_PENDING_FILE after reload).
t06() {
    # (a) Explicit RC_RELOAD_IFACE=YES fails -> CONTEXT_ERROR=YES -> bridge NOT created live.
    sandbox t06a || return 1
    write_ctx "NETWORK='YES'
ETH0_MAC='02:00:00:00:00:11'
ETH0_IP='192.168.1.10'
ETH0_MASK='255.255.255.0'
ETH0_TYPE='lan'
ETH1_MAC='02:00:00:00:00:22'
ETH2_MAC='02:00:00:00:00:33'
BRIDGE0='ETH1,ETH2'
RC_RELOAD_IFACE='YES'"
    _rc=0
    MOCK_RELOAD_FAIL=1 run_ctx || _rc=$?
    if [ "$_rc" -eq 0 ] || [ "$(count_lines "$BR_CREATE_LOG")" -ne 0 ]; then
        echo "t06a created bridge despite failed reload (rc=$_rc)"; return 1
    fi

    # (b) Leftover PFCTX_APPLY_PENDING_FILE present before live bridge apply -> refused with WARN.
    sandbox t06b || return 1
    printf '2\n' > "$d/hook.trig"
    write_ctx "NETWORK='YES'
ETH0_MAC='02:00:00:00:00:11'
ETH0_IP='192.168.1.10'
ETH0_MASK='255.255.255.0'
ETH0_TYPE='lan'
ETH1_MAC='02:00:00:00:00:22'
ETH2_MAC='02:00:00:00:00:33'
BRIDGE0='ETH1,ETH2'"
    PFCTX_MAX_RERUNS=0 MOCK_POST_RELOAD_HOOK="$d/hook.trig" MOCK_POST_RELOAD_ACTION="stale_pending" run_ctx || return 1
    if [ "$(count_lines "$BR_CREATE_LOG")" -ne 0 ] \
        || ! grep -q '\[WARN\].*pending' "$LOG"; then
        echo "t06b created bridge despite pending reload marker"; return 1
    fi
}

# ---------------------------------------------------------------- 7
# Creation failure: ERROR + TRANSIENT (bridge_create_failed) + rc=1 + NO XML rollback;
# if device appeared incomplete -> WARN "reboot required", and next run does NOT recreate it.
t07() {
    # (a) pfctxBridgeCreate fails cleanly (no bridge0 created).
    sandbox t07a || return 1
    write_ctx "NETWORK='YES'
ETH0_MAC='02:00:00:00:00:11'
ETH0_IP='192.168.1.10'
ETH0_MASK='255.255.255.0'
ETH0_TYPE='lan'
ETH1_MAC='02:00:00:00:00:22'
ETH2_MAC='02:00:00:00:00:33'
BRIDGE0='ETH1,ETH2'"
    _rc=0
    MOCK_BR_CREATE_FAIL=1 run_ctx || _rc=$?
    if [ "$_rc" -eq 0 ] \
        || [ "$(xsel '//bridges/bridged[1]/bridgeif' "$xml_file")" != "bridge0" ] \
        || ! grep -q '^confirmed|0|' "$BRIDGES_FILE" \
        || ! grep -q '\[ERROR\].*BRIDGE0' "$LOG"; then
        echo "t07a failure rolled back XML or missed ERROR (rc=$_rc)"; return 1
    fi

    # (b) pfctxBridgeCreate leaves incomplete bridge0 (only 1 member) -> WARN reboot + ERROR + rc=1;
    #     next run sees bridge0 already exists & differs -> does NOT recreate, WARN reboot, rc=0!
    sandbox t07b || return 1
    write_ctx "NETWORK='YES'
ETH0_MAC='02:00:00:00:00:11'
ETH0_IP='192.168.1.10'
ETH0_MASK='255.255.255.0'
ETH0_TYPE='lan'
ETH1_MAC='02:00:00:00:00:22'
ETH2_MAC='02:00:00:00:00:33'
BRIDGE0='ETH1,ETH2'"
    _rc=0
    MOCK_BR_CREATE_PARTIAL=1 run_ctx || _rc=$?
    if [ "$_rc" -eq 0 ] \
        || [ "$(xsel '//bridges/bridged[1]/bridgeif' "$xml_file")" != "bridge0" ] \
        || ! grep -q '\[WARN\].*BRIDGE0.*reboot' "$LOG" \
        || ! grep -q '\[ERROR\].*BRIDGE0' "$LOG"; then
        echo "t07b partial bridge handling failed (rc=$_rc)"; return 1
    fi
    : > "$BR_CREATE_LOG"
    : > "$LOG"
    run_ctx || return 1
    if [ "$(count_lines "$BR_CREATE_LOG")" -ne 0 ] \
        || ! grep -q '\[WARN\].*BRIDGE0.*reboot' "$LOG"; then
        echo "t07b retry attempted to recreate incomplete bridge0"; return 1
    fi
}

# ---------------------------------------------------------------- 8
# Direct PHP playback unit test of etc/phpshellsessions/pfctxBridgeCreate with pfSense stubs:
# interface_bridge_configure() is VOID (returns null, matching pfSense); verifies:
# - void-return + bridge created with both members -> PFCTX_BRIDGE:ok (exact call order);
# - void-return + bridge NOT created -> PFCTX_BRIDGE:configure_failed (no filter_configure);
# - void-return + missing member -> PFCTX_BRIDGE:configure_failed (no filter_configure);
# - already_exists / not_found / bad_request refusals.
t08() {
    [ -f "$BRIDGE_PHP" ] || { echo "t08 missing $BRIDGE_PHP"; return 1; }
    _d="$TMPDIR_ROOT/t08"
    mkdir -p "$_d/inc"
    cat > "$_d/ifconfig" <<'EOF'
#!/bin/sh
if [ "$#" -eq 1 ]; then
    [ -f "${STUB_STATE_DIR}/created" ] || exit 1
    printf '%s: flags=8843<UP,BROADCAST,RUNNING,SIMPLEX,MULTICAST> metric 0 mtu 1500\n' "$1"
    printf '\tmember: vtnet1 flags=1c7<LEARNING,DISCOVER,STP,AUTOEDGE,PTP,AUTOPTP>\n'
    if [ "${STUB_ONE_MEMBER:-0}" != "1" ]; then
        printf '\tmember: vtnet2 flags=1c7<LEARNING,DISCOVER,STP,AUTOEDGE,PTP,AUTOPTP>\n'
    fi
    exit 0
fi
exit 0
EOF
    chmod +x "$_d/ifconfig"
    cat > "$_d/inc/config.inc" <<'EOF'
<?php
$GLOBALS['__calls'] = [];
function config_read_file($force = false) { $GLOBALS['__calls'][] = 'config_read_file'; }
function config_get_path($path, $default = null) {
    if ($path === 'bridges/bridged') {
        return [
            ['bridgeif' => 'bridge0', 'members' => 'opt1,opt2', 'descr' => 'pfcontext BRIDGE0 #a1b2c3d4', 'enablestp' => '', 'proto' => 'rstp', 'stp' => 'opt1,opt2']
        ];
    }
    if ($path === 'interfaces/opt1/if') return 'vtnet1';
    if ($path === 'interfaces/opt2/if') return 'vtnet2';
    return $default;
}
EOF
    cat > "$_d/inc/functions.inc" <<'EOF'
<?php
function mwexec($cmd) { $GLOBALS['__calls'][] = "mwexec:$cmd"; return 0; }
EOF
    cat > "$_d/inc/interfaces.inc" <<'EOF'
<?php
function does_interface_exist($if) {
    if (getenv('STUB_EXISTS') === '1') return true;
    return file_exists(getenv('STUB_STATE_DIR') . '/created');
}
function interface_bridge_configure($br) {
    $GLOBALS['__calls'][] = 'interface_bridge_configure:' . $br['bridgeif'];
    if (getenv('STUB_CREATE_FAIL') !== '1') {
        file_put_contents(getenv('STUB_STATE_DIR') . '/created', "1\n");
    }
    /* void return (null), matching pfSense interfaces.inc */
}
EOF
    cat > "$_d/inc/filter.inc" <<'EOF'
<?php
function filter_configure() { $GLOBALS['__calls'][] = 'filter_configure'; return 0; }
EOF
    # shellcheck disable=SC2016 # Literal PHP variable name inside single-quoted printf.
    { printf '<?php\nset_include_path(%s . PATH_SEPARATOR . get_include_path());\n' "'$_d/inc'"; cat "$BRIDGE_PHP"; printf '\necho "CALLS=" . implode(",", $GLOBALS["__calls"]) . "\\n";\n'; } > "$_d/run.php"

    # (a) void-return, bridge created with both members -> PFCTX_BRIDGE:ok
    mkdir -p "$_d/s1"
    _out=$(STUB_STATE_DIR="$_d/s1" PFCTX_IFCONFIG_BIN="$_d/ifconfig" PFCTX_BRIDGE_IF=bridge0 PFCTX_BRIDGE_N=0 PFCTX_BRIDGE_ID=a1b2c3d4 "$PHP_REAL" "$_d/run.php" 2>&1) || return 1
    if ! printf '%s\n' "$_out" | grep -qx 'PFCTX_BRIDGE:ok' \
        || ! printf '%s\n' "$_out" | grep -q 'CALLS=config_read_file,interface_bridge_configure:bridge0,mwexec:.*ifconfig.*bridge0.* up,filter_configure'; then
        echo "t08a void-return happy path mismatch: $_out"; return 1
    fi

    # (b) void-return, bridge NOT created -> PFCTX_BRIDGE:configure_failed (no filter_configure)
    mkdir -p "$_d/s2"
    _out_f=$(STUB_STATE_DIR="$_d/s2" STUB_CREATE_FAIL=1 PFCTX_IFCONFIG_BIN="$_d/ifconfig" PFCTX_BRIDGE_IF=bridge0 PFCTX_BRIDGE_N=0 PFCTX_BRIDGE_ID=a1b2c3d4 "$PHP_REAL" "$_d/run.php" 2>&1) || return 1
    if ! printf '%s\n' "$_out_f" | grep -qx 'PFCTX_BRIDGE:configure_failed' \
        || printf '%s\n' "$_out_f" | grep -q 'filter_configure'; then
        echo "t08b void-return missing bridge mismatch: $_out_f"; return 1
    fi

    # (c) void-return, bridge created with only 1 member -> PFCTX_BRIDGE:configure_failed
    mkdir -p "$_d/s3"
    _out_m=$(STUB_STATE_DIR="$_d/s3" STUB_ONE_MEMBER=1 PFCTX_IFCONFIG_BIN="$_d/ifconfig" PFCTX_BRIDGE_IF=bridge0 PFCTX_BRIDGE_N=0 PFCTX_BRIDGE_ID=a1b2c3d4 "$PHP_REAL" "$_d/run.php" 2>&1) || return 1
    if ! printf '%s\n' "$_out_m" | grep -qx 'PFCTX_BRIDGE:configure_failed' \
        || printf '%s\n' "$_out_m" | grep -q 'filter_configure'; then
        echo "t08c void-return incomplete members mismatch: $_out_m"; return 1
    fi

    mkdir -p "$_d/s4"
    _out2=$(STUB_STATE_DIR="$_d/s4" STUB_EXISTS=1 PFCTX_IFCONFIG_BIN="$_d/ifconfig" PFCTX_BRIDGE_IF=bridge0 PFCTX_BRIDGE_N=0 PFCTX_BRIDGE_ID=a1b2c3d4 "$PHP_REAL" "$_d/run.php" 2>&1) || return 1
    if ! printf '%s\n' "$_out2" | grep -qx 'PFCTX_BRIDGE:already_exists' \
        || printf '%s\n' "$_out2" | grep -q 'interface_bridge_configure'; then
        echo "t08 already_exists still called configure: $_out2"; return 1
    fi

    _out3=$(STUB_STATE_DIR="$_d/s4" PFCTX_IFCONFIG_BIN="$_d/ifconfig" PFCTX_BRIDGE_IF=bridge0 PFCTX_BRIDGE_N=0 PFCTX_BRIDGE_ID=deadbeef "$PHP_REAL" "$_d/run.php" 2>&1) || return 1
    if ! printf '%s\n' "$_out3" | grep -qx 'PFCTX_BRIDGE:not_found' \
        || printf '%s\n' "$_out3" | grep -q 'interface_bridge_configure'; then
        echo "t08 wrong id still called configure: $_out3"; return 1
    fi

    _out4=$(STUB_STATE_DIR="$_d/s4" PFCTX_IFCONFIG_BIN="$_d/ifconfig" PFCTX_BRIDGE_IF='bad;if' PFCTX_BRIDGE_N=0 PFCTX_BRIDGE_ID=a1b2c3d4 "$PHP_REAL" "$_d/run.php" 2>&1) || return 1
    if ! printf '%s\n' "$_out4" | grep -qx 'PFCTX_BRIDGE:bad_request' \
        || printf '%s\n' "$_out4" | grep -q 'interface_bridge_configure'; then
        echo "t08 bad_request still called configure: $_out4"; return 1
    fi
}

# ---------------------------------------------------------------- 9
# LAN, live routes and restartallwan/rc.reload_all are completely untouched; the only sysctl
# writes are the own bridge filtering ones during live bridge creation.
t09() {
    sandbox t09 || return 1
    printf 'default\t192.168.1.1\tvtnet0\n192.168.1.0/24\tlink#1\tvtnet0\n' > "$d/net/routes"
    _rmd5=$(file_md5 "$d/net/routes")
    write_ctx "NETWORK='YES'
ETH0_MAC='02:00:00:00:00:11'
ETH0_IP='192.168.1.10'
ETH0_MASK='255.255.255.0'
ETH0_TYPE='lan'
ETH1_MAC='02:00:00:00:00:22'
ETH2_MAC='02:00:00:00:00:33'
BRIDGE0='ETH1,ETH2'"
    run_ctx || return 1
    if [ "$(count_lines "$BR_CREATE_LOG")" -ne 1 ] \
        || [ "$(file_md5 "$d/net/routes")" != "$_rmd5" ] \
        || [ "$(count_lines "$ROUTE_LOG")" -ne 0 ] \
        || [ "$(cat "$SYSCTL_LOG" 2>/dev/null)" != "$BRF_WRITES" ] \
        || [ "$(count_lines "$FORBIDDEN_OPS_LOG")" -ne 0 ] \
        || grep -qE 'restartallwan|rc\.reload_all' "$PFSSH_LOG" 2>/dev/null \
        || [ "$(xsel '//interfaces/lan/ipaddr' "$xml_file")" != "192.168.1.10" ]; then
        echo "t09 LAN/routes/sysctl/reload touched"; return 1
    fi
}

# ---------------------------------------------------------------- 10
# Packaging contract: pfctxBridgeCreate exists, passes php -l, and is registered in
# build-package.sh and tests/test_packaging.sh.
t10() {
    [ -f "$BRIDGE_PHP" ] || { echo "t10 missing $BRIDGE_PHP"; return 1; }
    { printf '<?php\n'; cat "$BRIDGE_PHP"; } > "$TMPDIR_ROOT/t10.php"
    "$PHP_REAL" -l "$TMPDIR_ROOT/t10.php" >/dev/null 2>&1 || { echo "t10 php -l failed"; return 1; }
    grep -q 'etc/phpshellsessions/pfctxBridgeCreate' "$BUILD_PKG" || { echo "t10 missing in build-package.sh"; return 1; }
    grep -q '/etc/phpshellsessions/pfctxBridgeCreate' "$TEST_PKG" || { echo "t10 missing in test_packaging.sh"; return 1; }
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

# ---------------------------------------------------------------- 11
# Bridge filtering live (contract v1): normal run after commit sets only differing values,
# pfil_bridge=1 before pfil_member=0 (never both 0); a sysctl failure is one WARN, config.xml is
# kept and the next run retries; --early, a foreign bridge and an admin item leave live untouched.
t11() {
    sandbox t11a || return 1
    write_ctx "$BRF_CTX"
    run_ctx || return 1
    if [ "$(cat "$SYSCTL_LOG" 2>/dev/null)" != "$BRF_WRITES" ] || [ "$(cat "$d/sysctl/pfil_bridge") $(cat "$d/sysctl/pfil_member")" != "1 0" ] \
        || ! grep -q '\[INFO\].*CHANGED.*Bridge filtering switched to the bridge interface live (net.link.bridge.pfil_bridge=1, net.link.bridge.pfil_member=0)' "$LOG" \
        || [ "$(count_lines "$FORBIDDEN_OPS_LOG")" -ne 0 ]; then
        echo "t11a live set"; return 1
    fi
    : > "$SYSCTL_LOG"; : > "$LOG"
    run_ctx || return 1
    if [ "$(count_lines "$SYSCTL_LOG")" -ne 0 ] || grep -q 'switched to the bridge interface live' "$LOG"; then
        echo "t11a repeat wrote sysctl"; return 1
    fi
    # Only the differing value is written.
    sandbox t11b || return 1
    printf '1\n' > "$d/sysctl/pfil_bridge"
    write_ctx "$BRF_CTX"
    run_ctx || return 1
    [ "$(cat "$SYSCTL_LOG" 2>/dev/null)" = "sysctl net.link.bridge.pfil_member=0" ] || { echo "t11b only member"; return 1; }
    # pfil_bridge fails: pfil_member is not set to 0 (never both 0); one WARN; XML kept; retry works.
    sandbox t11c || return 1
    write_ctx "$BRF_CTX"
    MOCK_SYSCTL_FAIL="pfil_bridge"; export MOCK_SYSCTL_FAIL
    run_ctx || { echo "t11c rc"; return 1; }
    unset MOCK_SYSCTL_FAIL
    if [ "$(sort -u "$SYSCTL_LOG" 2>/dev/null)" != "sysctl net.link.bridge.pfil_bridge=1" ] \
        || [ -f "$d/sysctl/pfil_member" ] \
        || ! brf_once_per_pass '\[WARN\].*Bridge filtering: failed setting net.link.bridge.pfil_bridge=1 live' "$LOG" \
        || [ "$(brf_items "$xml_file")" != "$BRF_OWN_ITEMS" ]; then
        echo "t11c bridge failure"; grep -i "filtering" "$LOG"; cat "$SYSCTL_LOG" 2>/dev/null; ls "$d/sysctl"; return 1
    fi
    : > "$SYSCTL_LOG"
    run_ctx || return 1
    [ "$(cat "$SYSCTL_LOG" 2>/dev/null)" = "$BRF_WRITES" ] || { echo "t11c retry"; return 1; }
    # pfil_member fails: pfil_bridge stays 1, pfil_member stays 1.
    sandbox t11d || return 1
    write_ctx "$BRF_CTX"
    MOCK_SYSCTL_FAIL="pfil_member"; export MOCK_SYSCTL_FAIL
    run_ctx || { echo "t11d rc"; return 1; }
    unset MOCK_SYSCTL_FAIL
    # First pass: pfil_bridge=1 then the failing pfil_member=0; a re-run pass retries only pfil_member.
    if [ "$(head -n 2 "$SYSCTL_LOG" 2>/dev/null)" != "$BRF_WRITES" ] \
        || [ "$(tail -n +3 "$SYSCTL_LOG" | sort -u)" != "$(tail -n +3 "$SYSCTL_LOG" | grep -x 'sysctl net.link.bridge.pfil_member=0' | sort -u)" ] \
        || [ "$(cat "$d/sysctl/pfil_bridge")" != "1" ] \
        || [ -f "$d/sysctl/pfil_member" ] || ! brf_once_per_pass '\[WARN\].*failed setting net.link.bridge.pfil_member=0 live' "$LOG"; then
        echo "t11d member failure"; return 1
    fi
    # --early: XML only; the following normal run (UNCHANGED) sets live.
    sandbox t11e || return 1
    write_ctx "$BRF_CTX"
    run_ctx --early || return 1
    [ "$(count_lines "$SYSCTL_LOG")" -eq 0 ] && [ "$(brf_items "$xml_file")" = "$BRF_OWN_ITEMS" ] || { echo "t11e early"; return 1; }
    run_ctx || return 1
    [ "$(cat "$SYSCTL_LOG" 2>/dev/null)" = "$BRF_WRITES" ] || { echo "t11e normal after early"; return 1; }
    # Admin item (case 3) and foreign bridge (case 2): live untouched.
    sandbox t11f "" "$(brf_section "net.link.bridge.pfil_bridge|0|admin")" || return 1
    write_ctx "$BRF_CTX"
    run_ctx || return 1
    [ "$(count_lines "$SYSCTL_LOG")" -eq 0 ] || { echo "t11f admin item: live touched"; return 1; }
    sandbox t11g "$BRF_LAN
    <opt8><descr>OPT8</descr><enable/><if>vtnet8</if><spoofmac>02:00:00:00:00:88</spoofmac></opt8>
    <opt9><descr>OPT9</descr><enable/><if>vtnet9</if><spoofmac>02:00:00:00:00:99</spoofmac></opt9>" \
        '  <bridges><bridged><members>opt8,opt9</members><descr>Admin Bridge</descr><bridgeif>bridge0</bridgeif></bridged></bridges>' || return 1
    add_nic "$d/net" vtnet8 "02:00:00:00:00:88"
    add_nic "$d/net" vtnet9 "02:00:00:00:00:99"
    write_ctx "$BRF_CTX"
    run_ctx || return 1
    if [ "$(count_lines "$SYSCTL_LOG")" -ne 0 ] || ! grep -q 'foreign bridge bridge0 present' "$LOG"; then
        echo "t11g foreign: live touched"; return 1
    fi
    # NETWORK!=YES: own items in config.xml, live values back to the defaults -> live untouched.
    sandbox t11h || return 1
    write_ctx "$BRF_CTX"
    run_ctx || return 1
    printf '0\n' > "$d/sysctl/pfil_bridge"; printf '1\n' > "$d/sysctl/pfil_member"
    : > "$SYSCTL_LOG"
    write_ctx "$(printf '%s\n' "$BRF_CTX" | sed "s/^NETWORK=.*/NETWORK='NO'/")"
    run_ctx || return 1
    if [ "$(brf_items "$xml_file")" != "$BRF_OWN_ITEMS" ] || [ "$(count_lines "$SYSCTL_LOG")" -ne 0 ]; then
        echo "t11h NETWORK=NO: live touched"; return 1
    fi
}

run_case 1  "Живое создание BRIDGE0 (RSTP=YES и NO): порядок шагов, топология, повтор UNCHANGED, без reload, sysctl только фильтрация моста" t01
run_case 2  "Живое создание после --early при XML_COMMIT_STATE=UNCHANGED" t02
run_case 3  "Существующий живой bridgeN отличается (состав, STP, участник DOWN): не пересоздавать, WARN после перезагрузки" t03
run_case 4  "Смена поколения config.xml после коммита блокирует живое создание" t04
run_case 5  "Подмена MAC участника или чужой живой мост перед созданием блокируют живое создание" t05
run_case 6  "Сбой или отложенный reload (apply.pending) блокируют живое создание" t06
run_case 7  "Сбой создания: TRANSIENT/ERROR без отката XML; неполный bridgeN -> WARN нужна перезагрузка и без пересоздания" t07
run_case 8  "Прямой тест PHP-фрагмента pfctxBridgeCreate: порядок вызовов, already_exists, not_found, bad_request" t08
run_case 9  "LAN, живые маршруты и restartallwan/rc.reload_all не затрагиваются; sysctl только pfil_bridge/pfil_member" t09
run_case 10 "Контракт упаковки: pfctxBridgeCreate проходит php -l и включён в build-package.sh и test_packaging.sh" t10
run_case 11 "Фильтрация на интерфейсе моста вживую: только отличающиеся значения, pfil_bridge раньше pfil_member, сбой sysctl - WARN и повтор, --early/чужой мост/tunable админа/NETWORK!=YES не трогают" t11
run_cases_wait

echo "SUMMARY: PASS=$PASS_COUNT FAIL=$FAIL_COUNT SKIP=$SKIP_COUNT"
[ "$FAIL_COUNT" -eq 0 ]
