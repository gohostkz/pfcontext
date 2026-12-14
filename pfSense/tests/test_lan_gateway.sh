#!/bin/sh
# =============================================================================
# Suite: tests/test_lan_gateway.sh
# Purpose: 0.5.12 LAN gateway without WAN (lan_gw_contract_v3):
#   - no-WAN creation of LANGW (interfaces/lan/gateway, gateway_item, defaultgw4),
#     repeat idempotency, updating existing LANGW address while preserving custom
#     fields and unrelated gateways/links;
#   - empty ETHx_GATEWAY (no-op), ETHERNETx_GATEWAY fallback, WAN_GATEWAY rejection;
#   - validation: invalid IPv4, outside subnet, equal to LAN IP, network/broadcast
#     address, DHCP/unaddressed LAN (one WARN, gateways untouched, run succeeds);
#   - existing LANGW conflicts: wrong interface/ipprotocol, duplicate LANGW, disabled
#     LANGW (WARN, gateways untouched);
#   - live route: add-only when no default exists, never route delete/change when
#     default exists (INFO "after reboot"), routing-table read failure (no add),
#     overlapping subnet / next-hop via wrong NIC (no add), route add failure (WARN),
#     NOT_SAVED (no live add), concurrent XML edit after commit (no live add);
#   - subnet change with unreachable old LANGW: detach interfaces/lan/gateway and
#     set defaultgw4=- while keeping gateway_item LANGW (early, normal, and with
#     reload), plus negative cases (already out of subnet, same subnet, other gw name);
#   - run with reload (including apply.pending): 3 outcomes (existing default -> skip
#     with INFO; no default -> write; old LANGW unreachable -> write);
#   - gateway-only change does NOT trigger interface reload (no restartallwan);
#   - XML read error -> WARN, gateways untouched;
#   - early mode (--early): creates/updates/detaches LANGW without live route changes;
#   - with WAN present (or WAN removed in same run): LAN ETHx_GATEWAY ignored;
#   - pfcontext-golden-image --all removes all three LANGW XML nodes on physical LAN.
# Inputs: PFCTX_SRC_DIR (default: repo root), PHP_BINARY, XMLSTARLET_BINARY,
#   PFCTX_CASE_JOBS, PFCTX_DEBUG.
# Outputs: one row per case + "SUMMARY: PASS=n FAIL=n SKIP=n"; exit 1 on FAIL.
# Dependencies: tests/lib_common.sh, tests/lib_netmock.sh, php, xmlstarlet, md5sum, lockf or flock.
# Modified files: only its own mktemp directory (removed on exit).
# Side effects: none outside sandbox; all OS mutators are mocks.
# FreeBSD / pfSense specifics: netstat/route/ifconfig/pfSsh.php/xml mocks emulate CE 2.9.2.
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
GOLDEN_BIN="$SRC_DIR/usr/local/sbin/pfcontext-golden-image"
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
# The netstat mock (a quoted here-document) holds the config lock with the host's lock tool.
export T_LOCK_BIN T_LOCK_HOLD
for _req in "$CONTEXT_ONLY" "$GOLDEN_BIN" "$FIXTURE_XML"; do
    if [ ! -f "$_req" ]; then
        report_case "0" "Project file $_req" "FAIL" "missing_required_file"
        echo "SUMMARY: PASS=$PASS_COUNT FAIL=1 SKIP=$SKIP_COUNT"
        exit 1
    fi
done

PFCTX_CASE_JOBS="${PFCTX_CASE_JOBS:-4}"
TMPDIR_ROOT=$(umask 077 && mktemp -d "${TMPDIR:-/tmp}/pfctx_langw.XXXXXX")
trap 'rm -rf "$TMPDIR_ROOT"' EXIT
MOCK_BIN="$TMPDIR_ROOT/bin"
mkdir -p "$MOCK_BIN"

netmock_install "$MOCK_BIN"
cat > "$MOCK_BIN/xml" <<EOF
#!/bin/sh
if [ "\${1:-}" = "sel" ] && [ -n "\${MOCK_XML_FAIL_MATCH:-}" ]; then
    case "\$*" in *"\$MOCK_XML_FAIL_MATCH"*) exit 1 ;; esac
fi
if [ "\${1:-}" = "ed" ]; then
    echo "xml \$*" >> "\${XML_ED_LOG:-/dev/null}"
    if [ -n "\${MOCK_CONCURRENT_EDIT_XML:-}" ] && [ -f "\$MOCK_CONCURRENT_EDIT_XML" ] && [ -n "\${MOCK_XML_FILE:-}" ] && [ -f "\$MOCK_XML_FILE" ]; then
        rm -f "\$MOCK_CONCURRENT_EDIT_XML"
        printf '\n<!-- concurrent WebGUI edit -->\n' >> "\$MOCK_XML_FILE"
    fi
fi
exec "$REAL_XMLSTARLET" "\$@"
EOF
cat > "$MOCK_BIN/php" <<EOF
#!/bin/sh
exec "$PHP_REAL" "\$@"
EOF
cat > "$MOCK_BIN/$T_LOCK_TOOL" <<EOF
#!/bin/sh
exec "$T_LOCK_BIN" "\$@"
EOF
cat > "$MOCK_BIN/pfSsh.php" <<'EOF'
#!/bin/sh
echo "pfSsh.php $*" >> "${PFSSH_LOG:-/dev/null}"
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
# Extend netstat/route mocks for fault injection (read failure, missing header, route add failure,
# and tracking route delete/change separately).
cat > "$MOCK_BIN/netstat" <<'EOF'
#!/bin/sh
PATH="${T_SYS_PATH:-/usr/bin:/bin}"
[ "${MOCK_NETSTAT_FAIL:-0}" != "1" ] || exit 1
[ "${MOCK_NETSTAT_EMPTY:-0}" != "1" ] || exit 0
if [ -n "${MOCK_NETSTAT_EDIT_XML:-}" ] && [ -f "$MOCK_NETSTAT_EDIT_XML" ] \
    && [ -n "${MOCK_XML_FILE:-}" ] && [ -f "$MOCK_XML_FILE" ] \
    && grep -q '<name>LANGW</name>' "$MOCK_XML_FILE" 2>/dev/null; then
    _ns_rem=$(cat "$MOCK_NETSTAT_EDIT_XML" 2>/dev/null || echo 1)
    case "$_ns_rem" in ''|*[!0-9]*) _ns_rem=1 ;; esac
    _ns_rem=$((_ns_rem - 1))
    if [ "$_ns_rem" -le 0 ]; then
        rm -f "$MOCK_NETSTAT_EDIT_XML"
        printf '\n<!-- post-commit WebGUI edit -->\n' >> "$MOCK_XML_FILE"
    else
        printf '%s\n' "$_ns_rem" > "$MOCK_NETSTAT_EDIT_XML"
    fi
fi
if [ -n "${MOCK_NETSTAT_HOLD_LOCK:-}" ] && [ -f "$MOCK_NETSTAT_HOLD_LOCK" ] \
    && [ -n "${MOCK_XML_FILE:-}" ] && [ -f "$MOCK_XML_FILE" ] \
    && grep -q '<name>LANGW</name>' "$MOCK_XML_FILE" 2>/dev/null; then
    _ns_hrem=$(cat "$MOCK_NETSTAT_HOLD_LOCK" 2>/dev/null || echo 1)
    case "$_ns_hrem" in ''|*[!0-9]*) _ns_hrem=1 ;; esac
    _ns_hrem=$((_ns_hrem - 1))
    if [ "$_ns_hrem" -le 0 ]; then
        rm -f "$MOCK_NETSTAT_HOLD_LOCK"
        _ns_rdy="${MOCK_NETSTAT_HOLD_LOCK}.ready"
        _ns_pidf="${MOCK_NETSTAT_HOLD_LOCK}.pid"
        # The holder keeps config.lock until the case creates <trigger>.release (600 polls of 0.2 s
        # only bound an orphan); netstat returns only once the lock is held, else it leaves
        # <trigger>.notready for the case to fail on: never a silent run against a free lock.
        # shellcheck disable=SC2086 # T_LOCK_HOLD is an option list (lockf or flock, tests/lib_common.sh).
        "$T_LOCK_BIN" $T_LOCK_HOLD "$PFCTX_CONFIG_LOCK" sh -c 'printf "1\n" > "$1"; _i=0; while [ ! -e "$2" ] && [ "$_i" -lt 600 ]; do sleep 0.2; _i=$((_i + 1)); done' _ "$_ns_rdy" "${MOCK_NETSTAT_HOLD_LOCK}.release" </dev/null >/dev/null 2>&1 &
        printf '%s\n' "$!" > "$_ns_pidf"
        _ns_w=0
        while [ ! -s "$_ns_rdy" ] && [ "$_ns_w" -lt 600 ]; do
            sleep 0.05 2>/dev/null || sleep 1
            _ns_w=$((_ns_w + 1))
        done
        [ -s "$_ns_rdy" ] || : > "${MOCK_NETSTAT_HOLD_LOCK}.notready"
    else
        printf '%s\n' "$_ns_hrem" > "$MOCK_NETSTAT_HOLD_LOCK"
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
cat > "$MOCK_BIN/route" <<'EOF'
#!/bin/sh
PATH="${T_SYS_PATH:-/usr/bin:/bin}"
_rf="${MOCK_ROUTES_FILE:?}"
echo "route $*" >> "${ROUTE_LOG:-/dev/null}"
case "${1:-}" in
    delete|change|flush)
        echo "route $*" >> "${ROUTE_MUT_BAD_LOG:-/dev/null}"
        ;;
esac
if [ "${1:-}" = "flush" ]; then
    echo "FORBIDDEN route flush" >> "${FORBIDDEN_OPS_LOG:-/dev/null}"
    exit 1
fi
if [ "${1:-}" = "add" ] && [ "${2:-}" = "default" ] && [ -n "${3:-}" ]; then
    [ "${MOCK_ROUTE_ADD_FAIL:-0}" != "1" ] || exit 1
    _gw="$3"
    _tmp="${_rf}.tmp.$$"
    {
        printf 'default\t%s\t%s\n' "$_gw" "${MOCK_ROUTE_ADD_IF:-vtnet0}"
        grep -v '^default[[:space:]]' "$_rf" || true
    } > "$_tmp" && mv "$_tmp" "$_rf"
    exit 0
fi
if [ "${1:-}" = "delete" ] && [ "${2:-}" = "default" ]; then
    _tmp="${_rf}.tmp.$$"
    grep -v '^default[[:space:]]' "$_rf" > "$_tmp" || true
    mv "$_tmp" "$_rf"
    exit 0
fi
exit 0
EOF
# Hook mv on config.xml so tests can simulate concurrent edit (NOT_SAVED) or post-commit drift.
cat > "$MOCK_BIN/mv" <<'EOF'
#!/bin/sh
_last=""
for _a in "$@"; do _last="$_a"; done
if [ -n "${MOCK_CONCURRENT_EDIT_XML:-}" ] && [ "$_last" = "${MOCK_XML_FILE:-}" ]; then
    printf '\n<!-- concurrent -->\n' >> "$MOCK_XML_FILE"
    rm -f "$MOCK_CONCURRENT_EDIT_XML" 2>/dev/null || true
fi
exec /bin/mv "$@"
EOF
chmod +x "$MOCK_BIN"/*

file_md5() { "$REAL_MD5SUM" "$1" | awk '{print $1}'; }
xsel() { "$REAL_XMLSTARLET" sel -t -v "$1" "$2" 2>/dev/null || true; }
count_lines() { if [ -f "$1" ]; then wc -l < "$1" | awk '{print $1}'; else echo 0; fi; }

# Build a config.xml with custom <interfaces> and optional <gateways> block.
# Args: $1 - dest file, $2 - interfaces inner XML, $3 - optional gateways block (full <gateways>...</gateways>).
write_xml() {
    _wx_hash=$("$PHP_REAL" -r 'echo password_hash("initial_password", PASSWORD_BCRYPT);') || return 1
    cat > "$1" <<EOF
<?xml version="1.0"?>
<pfsense>
  <system>
    <hostname>pfsense-lan</hostname>
    <domain>localdomain</domain>
    <user>
      <name>admin</name>
      <bcrypt-hash>${_wx_hash}</bcrypt-hash>
    </user>
  </system>
  <interfaces>
${2}
  </interfaces>
${3:-}
  <revision><time>1000</time><description>init</description><username>init</username></revision>
</pfsense>
EOF
}

# Initialize an isolated per-case sandbox for ContextOnly without WAN by default.
# Args: $1 - case name, $2 - optional initial interfaces XML (default: static LAN vtnet0 192.168.1.10/24),
#       $3 - optional initial gateways XML.
sandbox() {
    d="$TMPDIR_ROOT/$1"
    mkdir -p "$d/backup" "$d/tmp" "$d/mnt" "$d/modules" "$d/events" "$d/net/ifaces" "$d/var_etc" "$d/ssh"
    for _v in PFCTX_EVENT_TYPE PFCTX_RERUN_COUNT PFCTX_LOCK_INHERITED _pfctx_rl_dir _pfctx_rl_pid \
              PFCTX_CLAIMED_EVENTS PFCTX_ERROR_CLASS PFCTX_ERROR_REASON PF_CONTEXT PF_CONTEXT_LOG_LEVEL \
              WAN_GATEWAY RC_RELOAD_ALL RC_RELOAD_IFACE \
              MOCK_NETSTAT_FAIL MOCK_NETSTAT_EMPTY MOCK_ROUTE_ADD_FAIL MOCK_ROUTE_ADD_IF \
              MOCK_XML_FAIL_MATCH MOCK_CONCURRENT_EDIT_XML MOCK_NETSTAT_EDIT_XML MOCK_NETSTAT_HOLD_LOCK; do
        unset "$_v" 2>/dev/null || true
    done
    xml_file="$d/config.xml"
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
    printf 'pfsense-lan\n' > "$d/net/hostname"
    printf '192.168.1.0/24\tlink#1\tvtnet0\n' > "$d/net/routes"
    echo "Enabled" > "$d/pfctl.state"
    netmock_add_iface "$d/net" vtnet0 "02:00:00:00:00:11" UP "LAN" "192.168.1.10" "255.255.255.0"
    # shellcheck disable=SC2031 # lib_common.sh isolates PFCTX_LOGLEVEL_FILE per run_case subshell.
    export TMPDIR="$d/tmp" PFCTX_LOG="$LOG" PFCTX_LOGLEVEL_FILE="$d/loglevel" \
        PFCTX_CONFIG_LOCK="$d/config.lock" PFCTX_CONFIG_CACHE="$d/config.cache" \
        PFCTX_RUN_LOCK="$d/pfcontext.lock" PFCTX_EVENT_DIR="$d/events" PFCTX_LOCK_TIMEOUT=5 \
        PFCTX_MODULES_DIR="$d/modules" PFCTX_CONTEXT_BIN="$d/ContextOnly" \
        PFCTX_FIRSTBOOT_FLAG="$d/firstboot" PFCTX_RESIZE_LOCK="$d/resize.lock" PFCTX_PKG_BUSY_FILE="$d/pkg.busy" \
        PFCTX_BOOTING_FILE="$d/booting" PFCTX_VAR_ETC_DIR="$d/var_etc" PFCTX_RESOLV_CONF="$d/resolv.conf" \
        PFCTX_DNS_PENDING_FILE="$d/pfcontext.dns.pending" PFCTX_APPLY_PENDING_FILE="$d/pfcontext.apply.pending" \
        PFCTX_DNS_RELOAD_CMD="$MOCK_BIN/dns-reload" PFCTX_PF_PID_FILE="$d/pfctlcontext.pid" \
        AUTHORIZED_KEYS_FILE="$d/authorized_keys" MOCK_XML_FILE="$xml_file" MOCK_NET_DIR="$d/net" \
        MOCK_HOSTNAME_FILE="$d/net/hostname" MOCK_ROUTES_FILE="$d/net/routes" MOCK_PFCTL_STATE_FILE="$d/pfctl.state" \
        IFACE_LOG="$d/iface.log" ROUTE_LOG="$d/route.log" ROUTE_MUT_BAD_LOG="$d/route_bad.log" \
        HOSTNAME_LOG="$d/hostname.log" PFCTL_LOG="$d/pfctl.log" \
        XML_ED_LOG="$d/xmled.log" PFSSH_LOG="$d/pfssh.log" FORBIDDEN_OPS_LOG="$d/forbidden.log"
    netmock_patch_tree "$d" "$SRC_DIR" "$CONTEXT_ONLY" "$MOCK_BIN" "$MOCK_BIN:$T_SYS_PATH" || return 1
}

write_ctx() {
    printf '%s\n' "$1" > "$d/mnt/context.sh"
}

run_ctx() { sh "$d/ContextOnly" "$@"; }

# Verify LANGW XML triplet matches $1.
assert_langw_xml() {
    [ "$(xsel "count(//gateways/gateway_item[name='LANGW'])" "$xml_file")" = "1" ] \
        && [ "$(xsel "//gateways/gateway_item[name='LANGW']/interface" "$xml_file")" = "lan" ] \
        && [ "$(xsel "//gateways/gateway_item[name='LANGW']/ipprotocol" "$xml_file")" = "inet" ] \
        && [ "$(xsel "//gateways/gateway_item[name='LANGW']/gateway" "$xml_file")" = "$1" ] \
        && [ "$(xsel "//interfaces/lan/gateway" "$xml_file")" = "LANGW" ] \
        && [ "$(xsel "//gateways/defaultgw4" "$xml_file")" = "LANGW" ]
}

# ---------------------------------------------------------------- 1
# No WAN: create LANGW, add default when absent, NO reload triggered, NO delete/change,
# repeat run is strict UNCHANGED (zero XML rewrites, zero route calls).
t01() {
    sandbox t01 || return 1
    write_ctx "ETH0_MAC='02:00:00:00:00:11'
ETH0_IP='192.168.1.10'
ETH0_MASK='255.255.255.0'
ETH0_TYPE='lan'
ETH0_GATEWAY='192.168.1.1'"
    run_ctx || return 1
    if ! assert_langw_xml "192.168.1.1" \
        || [ "$(count_lines "$PFSSH_LOG")" -ne 0 ] \
        || [ "$(count_lines "$ROUTE_MUT_BAD_LOG")" -ne 0 ] \
        || ! grep -qx 'route add default 192.168.1.1' "$ROUTE_LOG" \
        || ! grep -q '^default	192\.168\.1\.1	' "$d/net/routes"; then
        echo "t01 first run failed"; return 1
    fi

    # Repeat run: identical XML md5, no reload, no route calls at all.
    _md5=$(file_md5 "$xml_file")
    : > "$ROUTE_LOG"
    : > "$PFSSH_LOG"
    run_ctx || return 1
    if [ "$(file_md5 "$xml_file")" != "$_md5" ] \
        || [ "$(count_lines "$ROUTE_LOG")" -ne 0 ] \
        || [ "$(count_lines "$PFSSH_LOG")" -ne 0 ]; then
        echo "t01 repeat not idempotent"; return 1
    fi

    # Preserved LAN role without IP/MASK in context + ETHERNET0_GATEWAY fallback.
    sandbox t01b || return 1
    write_ctx "ETHERNET0_MAC='02:00:00:00:00:11'
ETHERNET0_GATEWAY='192.168.1.254'"
    run_ctx || return 1
    if ! assert_langw_xml "192.168.1.254" \
        || [ "$(count_lines "$PFSSH_LOG")" -ne 0 ] \
        || [ "$(count_lines "$ROUTE_MUT_BAD_LOG")" -ne 0 ] \
        || ! grep -qx 'route add default 192.168.1.254' "$ROUTE_LOG"; then
        echo "t01b preserved LAN + ETHERNET0_GATEWAY failed"; return 1
    fi

    # Stale runtime "description: WAN" on preserved LAN NIC in no-WAN mode must NOT populate WAN_GATEWAY.
    sandbox t01c || return 1
    netmock_add_iface "$d/net" vtnet0 "02:00:00:00:00:11" UP "WAN" "192.168.1.10" "255.255.255.0"
    write_ctx "ETH0_MAC='02:00:00:00:00:11'
ETH0_GATEWAY='192.168.1.1'"
    run_ctx || return 1
    if ! assert_langw_xml "192.168.1.1" \
        || [ "$(count_lines "$PFSSH_LOG")" -ne 0 ] \
        || [ "$(count_lines "$ROUTE_MUT_BAD_LOG")" -ne 0 ] \
        || ! grep -qx 'route add default 192.168.1.1' "$ROUTE_LOG"; then
        echo "t01c stale WAN description blocked LANGW"; return 1
    fi
}

# ---------------------------------------------------------------- 2
# Update existing LANGW address: preserves custom fields (descr, weight, monitor, interval)
# and unrelated gateway_item / other interface links; overrides another defaultgw4;
# when live default already exists, does NOT delete/change route (logs INFO after reboot),
# and does NOT trigger reload.
t02() {
    _ifaces='    <lan>
      <descr>LAN</descr><enable/><if>vtnet0</if><spoofmac>02:00:00:00:00:11</spoofmac>
      <ipaddr>192.168.1.10</ipaddr><subnet>24</subnet><gateway>LANGW</gateway>
    </lan>
    <opt1>
      <descr>OPT1</descr><enable/><if>vtnet1</if><spoofmac>02:00:00:00:00:22</spoofmac>
      <ipaddr>10.10.0.10</ipaddr><subnet>24</subnet><gateway>OTHERGW</gateway>
    </opt1>'
    _gws='  <gateways>
    <gateway_item>
      <interface>lan</interface><gateway>192.168.1.1</gateway><name>LANGW</name>
      <weight>5</weight><ipprotocol>inet</ipprotocol><descr>Custom LAN GW</descr>
      <monitor>8.8.8.8</monitor><interval>500</interval>
    </gateway_item>
    <gateway_item>
      <interface>opt1</interface><gateway>10.10.0.1</gateway><name>OTHERGW</name>
      <weight>1</weight><ipprotocol>inet</ipprotocol><descr>Keep me</descr>
    </gateway_item>
    <defaultgw4>OTHERGW</defaultgw4>
  </gateways>'
    sandbox t02 "$_ifaces" "$_gws" || return 1
    netmock_add_iface "$d/net" vtnet1 "02:00:00:00:00:22" UP "OPT1" "10.10.0.10" "255.255.255.0"
    printf 'default\t192.168.1.1\tvtnet0\n192.168.1.0/24\tlink#1\tvtnet0\n10.10.0.0/24\tlink#2\tvtnet1\n' > "$d/net/routes"
    write_ctx "ETH0_MAC='02:00:00:00:00:11'
ETH0_IP='192.168.1.10'
ETH0_MASK='255.255.255.0'
ETH0_TYPE='lan'
ETH0_GATEWAY='192.168.1.2'
ETH1_MAC='02:00:00:00:00:22'
ETH1_IP='10.10.0.10'
ETH1_MASK='255.255.255.0'
ETH1_TYPE='opt1'"
    run_ctx || return 1
    if ! assert_langw_xml "192.168.1.2" \
        || [ "$(xsel "//gateways/gateway_item[name='LANGW']/descr" "$xml_file")" != "Custom LAN GW" ] \
        || [ "$(xsel "//gateways/gateway_item[name='LANGW']/weight" "$xml_file")" != "5" ] \
        || [ "$(xsel "//gateways/gateway_item[name='LANGW']/monitor" "$xml_file")" != "8.8.8.8" ] \
        || [ "$(xsel "//gateways/gateway_item[name='LANGW']/interval" "$xml_file")" != "500" ] \
        || [ "$(xsel "//gateways/gateway_item[name='OTHERGW']/gateway" "$xml_file")" != "10.10.0.1" ] \
        || [ "$(xsel "//interfaces/opt1/gateway" "$xml_file")" != "OTHERGW" ] \
        || [ "$(count_lines "$PFSSH_LOG")" -ne 0 ] \
        || [ "$(count_lines "$ROUTE_LOG")" -ne 0 ] \
        || [ "$(count_lines "$ROUTE_MUT_BAD_LOG")" -ne 0 ] \
        || ! grep -q '^default	192\.168\.1\.1	vtnet0$' "$d/net/routes" \
        || ! grep -q '\[INFO\].*reboot' "$LOG"; then
        echo "t02 failed"; return 1
    fi
}

# ---------------------------------------------------------------- 3
# Empty ETHx_GATEWAY: no-op; invalid IPv4 / outside subnet / LAN IP / network / broadcast / DHCP LAN:
# one WARN, gateways untouched, run still succeeds (rc=0); WAN_GATEWAY non-empty still fails (rc=1).
t03() {
    # (a) Empty ETHx_GATEWAY: existing LANGW untouched.
    _gws='  <gateways>
    <gateway_item><interface>lan</interface><gateway>192.168.1.1</gateway><name>LANGW</name><ipprotocol>inet</ipprotocol></gateway_item>
    <defaultgw4>LANGW</defaultgw4>
  </gateways>'
    sandbox t03a "" "$_gws" || return 1
    _if='    <lan><descr>LAN</descr><enable/><if>vtnet0</if><spoofmac>02:00:00:00:00:11</spoofmac><ipaddr>192.168.1.10</ipaddr><subnet>24</subnet><gateway>LANGW</gateway></lan>'
    write_xml "$xml_file" "$_if" "$_gws"
    _md5=$(file_md5 "$xml_file")
    write_ctx "ETH0_MAC='02:00:00:00:00:11'
ETH0_IP='192.168.1.10'
ETH0_MASK='255.255.255.0'
ETH0_TYPE='lan'"
    run_ctx || return 1
    if [ "$(file_md5 "$xml_file")" != "$_md5" ] || [ "$(count_lines "$ROUTE_LOG")" -ne 0 ]; then
        echo "t03a empty gw touched XML/routes"; return 1
    fi

    # (b) Invalid gateway values -> one WARN, gateways untouched, rc=0 (both normal and --early).
    _n=0
    for _bad in "not-an-ip" "10.0.0.1" "192.168.1.10" "192.168.1.0" "192.168.1.255"; do
        _n=$((_n + 1))
        sandbox "t03b_$_n" || return 1
        _md5=$(file_md5 "$xml_file")
        write_ctx "ETH0_MAC='02:00:00:00:00:11'
ETH0_IP='192.168.1.10'
ETH0_MASK='255.255.255.0'
ETH0_TYPE='lan'
ETH0_GATEWAY='${_bad}'"
        run_ctx || { echo "t03b_$_n normal failed rc"; return 1; }
        if [ "$(file_md5 "$xml_file")" != "$_md5" ] \
            || [ "$(count_lines "$ROUTE_LOG")" -ne 0 ] \
            || [ "$(grep -c '\[WARN\].*LAN gateway' "$LOG")" -ne 1 ]; then
            echo "t03b_$_n ($_bad) normal mismatch"; return 1
        fi
        : > "$LOG"
        run_ctx --early || { echo "t03b_$_n early failed rc"; return 1; }
        if [ "$(file_md5 "$xml_file")" != "$_md5" ] \
            || [ "$(grep -c '\[WARN\].*LAN gateway' "$LOG")" -ne 1 ]; then
            echo "t03b_$_n ($_bad) early mismatch"; return 1
        fi
    done

    # (c) DHCP LAN (no IP/MASK in context) -> one WARN, gateways untouched, rc=0.
    _dhcp_if='    <lan><descr>LAN</descr><enable/><if>vtnet0</if><spoofmac>02:00:00:00:00:11</spoofmac><ipaddr>dhcp</ipaddr></lan>'
    sandbox t03c "$_dhcp_if" || return 1
    _md5=$(file_md5 "$xml_file")
    write_ctx "ETH0_MAC='02:00:00:00:00:11'
ETH0_GATEWAY='192.168.1.1'"
    run_ctx || return 1
    if [ "$(file_md5 "$xml_file")" != "$_md5" ] \
        || [ "$(grep -c '\[WARN\].*LAN gateway' "$LOG")" -ne 1 ]; then
        echo "t03c dhcp LAN failed"; return 1
    fi

    # (d) WAN_GATEWAY non-empty without WAN -> existing failure (rc=1) and LAN gateway not written.
    sandbox t03d || return 1
    _md5=$(file_md5 "$xml_file")
    write_ctx "WAN_GATEWAY='198.51.100.1'
ETH0_MAC='02:00:00:00:00:11'
ETH0_IP='192.168.1.10'
ETH0_MASK='255.255.255.0'
ETH0_TYPE='lan'
ETH0_GATEWAY='192.168.1.1'"
    _rc=0
    run_ctx || _rc=$?
    if [ "$_rc" -ne 1 ] || [ "$(file_md5 "$xml_file")" != "$_md5" ]; then
        echo "t03d WAN_GATEWAY without WAN rc=$_rc"; return 1
    fi
}

# ---------------------------------------------------------------- 4
# Conflicting existing LANGW (wrong interface, wrong ipprotocol, duplicate, disabled):
# WARN, gateways untouched, rest of run succeeds (rc=0).
t04() {
    for _k in wrong_if wrong_proto dup disabled; do
        case "$_k" in
            wrong_if)
                _gws='  <gateways><gateway_item><interface>opt1</interface><gateway>192.168.1.9</gateway><name>LANGW</name><ipprotocol>inet</ipprotocol></gateway_item></gateways>' ;;
            wrong_proto)
                _gws='  <gateways><gateway_item><interface>lan</interface><gateway>fe80::1</gateway><name>LANGW</name><ipprotocol>inet6</ipprotocol></gateway_item></gateways>' ;;
            dup)
                _gws='  <gateways>
    <gateway_item><interface>lan</interface><gateway>192.168.1.1</gateway><name>LANGW</name><ipprotocol>inet</ipprotocol></gateway_item>
    <gateway_item><interface>lan</interface><gateway>192.168.1.2</gateway><name>LANGW</name><ipprotocol>inet</ipprotocol></gateway_item>
  </gateways>' ;;
            disabled)
                _gws='  <gateways><gateway_item><interface>lan</interface><gateway>192.168.1.1</gateway><name>LANGW</name><ipprotocol>inet</ipprotocol><disabled/></gateway_item></gateways>' ;;
        esac
        sandbox "t04_$_k" "" "$_gws" || return 1
        _if='    <lan><descr>LAN</descr><enable/><if>vtnet0</if><spoofmac>02:00:00:00:00:11</spoofmac><ipaddr>192.168.1.10</ipaddr><subnet>24</subnet></lan>'
        write_xml "$xml_file" "$_if" "$_gws"
        _md5=$(file_md5 "$xml_file")
        write_ctx "ETH0_MAC='02:00:00:00:00:11'
ETH0_IP='192.168.1.10'
ETH0_MASK='255.255.255.0'
ETH0_TYPE='lan'
ETH0_GATEWAY='192.168.1.1'"
        run_ctx || { echo "t04_$_k failed rc"; return 1; }
        if [ "$(file_md5 "$xml_file")" != "$_md5" ] \
            || [ "$(count_lines "$ROUTE_LOG")" -ne 0 ] \
            || ! grep -q '\[WARN\].*LANGW' "$LOG"; then
            echo "t04_$_k modified XML/routes or missing WARN"; return 1
        fi
    done
}

# ---------------------------------------------------------------- 5
# Unreachable old LANGW on subnet change without valid replacement gateway:
# - detaches interfaces/lan/gateway (if LANGW) and sets defaultgw4=- (if LANGW), keeps gateway_item LANGW, 1 WARN;
# - works in early, normal, and run with reload;
# - negative cases: LANGW already outside old subnet, subnet unchanged, gateway named differently -> untouched.
t05() {
    _mk_if_gw() {
        _i='    <lan><descr>LAN</descr><enable/><if>vtnet0</if><spoofmac>02:00:00:00:00:11</spoofmac><ipaddr>192.168.1.10</ipaddr><subnet>24</subnet><gateway>'"$1"'</gateway></lan>'
        _g='  <gateways><gateway_item><interface>lan</interface><gateway>'"$2"'</gateway><name>'"$1"'</name><ipprotocol>inet</ipprotocol></gateway_item><defaultgw4>'"$3"'</defaultgw4></gateways>'
    }

    # (a) Normal run (with reload because IP changed!) + empty ETH0_GATEWAY -> detach LANGW.
    _mk_if_gw LANGW 192.168.1.1 LANGW
    sandbox t05a "$_i" "$_g" || return 1
    write_ctx "ETH0_MAC='02:00:00:00:00:11'
ETH0_IP='192.168.2.10'
ETH0_MASK='255.255.255.0'
ETH0_TYPE='lan'"
    run_ctx || return 1
    if [ "$(xsel '//interfaces/lan/ipaddr' "$xml_file")" != "192.168.2.10" ] \
        || [ "$(xsel 'count(//interfaces/lan/gateway)' "$xml_file")" != "0" ] \
        || [ "$(xsel '//gateways/defaultgw4' "$xml_file")" != "-" ] \
        || [ "$(xsel "//gateways/gateway_item[name='LANGW']/gateway" "$xml_file")" != "192.168.1.1" ] \
        || [ "$(count_lines "$ROUTE_MUT_BAD_LOG")" -ne 0 ] \
        || ! grep -q '\[WARN\].*LANGW' "$LOG"; then
        echo "t05a normal detach failed"; return 1
    fi

    # (b) Early mode + invalid ETH0_GATEWAY on new subnet -> also detaches LANGW with a single WARN.
    _mk_if_gw LANGW 192.168.1.1 LANGW
    sandbox t05b "$_i" "$_g" || return 1
    write_ctx "ETH0_MAC='02:00:00:00:00:11'
ETH0_IP='192.168.2.10'
ETH0_MASK='255.255.255.0'
ETH0_TYPE='lan'
ETH0_GATEWAY='10.99.99.1'"
    run_ctx --early || return 1
    if [ "$(xsel '//interfaces/lan/ipaddr' "$xml_file")" != "192.168.2.10" ] \
        || [ "$(xsel 'count(//interfaces/lan/gateway)' "$xml_file")" != "0" ] \
        || [ "$(xsel '//gateways/defaultgw4' "$xml_file")" != "-" ] \
        || [ "$(xsel "//gateways/gateway_item[name='LANGW']/gateway" "$xml_file")" != "192.168.1.1" ] \
        || [ "$(count_lines "$ROUTE_LOG")" -ne 0 ] \
        || [ "$(grep -cE '\[WARN\].*(LAN gateway|LANGW)' "$LOG")" -ne 1 ]; then
        echo "t05b early detach failed"; return 1
    fi

    # (c) Negative 1: LANGW was ALREADY outside old subnet -> do NOT detach!
    _mk_if_gw LANGW 10.0.0.1 LANGW
    sandbox t05c "$_i" "$_g" || return 1
    write_ctx "ETH0_MAC='02:00:00:00:00:11'
ETH0_IP='192.168.2.10'
ETH0_MASK='255.255.255.0'
ETH0_TYPE='lan'"
    run_ctx || return 1
    if [ "$(xsel '//interfaces/lan/gateway' "$xml_file")" != "LANGW" ] \
        || [ "$(xsel '//gateways/defaultgw4' "$xml_file")" != "LANGW" ]; then
        echo "t05c detached pre-existing out-of-subnet LANGW"; return 1
    fi

    # (d) Negative 2: subnet unchanged (192.168.1.10 -> 192.168.1.20) -> do NOT detach!
    _mk_if_gw LANGW 192.168.1.1 LANGW
    sandbox t05d "$_i" "$_g" || return 1
    write_ctx "ETH0_MAC='02:00:00:00:00:11'
ETH0_IP='192.168.1.20'
ETH0_MASK='255.255.255.0'
ETH0_TYPE='lan'"
    run_ctx || return 1
    if [ "$(xsel '//interfaces/lan/gateway' "$xml_file")" != "LANGW" ] \
        || [ "$(xsel '//gateways/defaultgw4' "$xml_file")" != "LANGW" ]; then
        echo "t05d detached LANGW on same subnet"; return 1
    fi

    # (e) Negative 3: gateway named differently (MYGW) -> do NOT detach!
    _mk_if_gw MYGW 192.168.1.1 MYGW
    sandbox t05e "$_i" "$_g" || return 1
    write_ctx "ETH0_MAC='02:00:00:00:00:11'
ETH0_IP='192.168.2.10'
ETH0_MASK='255.255.255.0'
ETH0_TYPE='lan'"
    run_ctx || return 1
    if [ "$(xsel '//interfaces/lan/gateway' "$xml_file")" != "MYGW" ] \
        || [ "$(xsel '//gateways/defaultgw4' "$xml_file")" != "MYGW" ]; then
        echo "t05e detached non-LANGW gateway"; return 1
    fi
}

# ---------------------------------------------------------------- 6
# Normal run with reload (including apply.pending): 3 outcomes for new LAN gateway:
#   (a) existing live default & old LANGW still reachable (or absent) -> NOT written (INFO "boot");
#   (b) NO live default -> written & added;
#   (c) existing live default, but old LANGW became unreachable on subnet change -> written!
t06() {
    # (a1) Explicit RC_RELOAD_IFACE=YES with existing live default -> LANGW NOT written!
    sandbox t06a1 || return 1
    printf 'default\t192.168.1.254\tvtnet0\n192.168.1.0/24\tlink#1\tvtnet0\n' > "$d/net/routes"
    write_ctx "ETH0_MAC='02:00:00:00:00:11'
ETH0_IP='192.168.1.10'
ETH0_MASK='255.255.255.0'
ETH0_TYPE='lan'
ETH0_GATEWAY='192.168.1.1'
RC_RELOAD_IFACE='YES'"
    run_ctx || return 1
    if [ "$(xsel "count(//gateways/gateway_item[name='LANGW'])" "$xml_file")" != "0" ] \
        || [ "$(xsel 'count(//interfaces/lan/gateway)' "$xml_file")" != "0" ] \
        || [ "$(count_lines "$ROUTE_MUT_BAD_LOG")" -ne 0 ] \
        || ! grep -q 'restartallwan' "$PFSSH_LOG" \
        || ! grep -q '\[INFO\].*LANGW' "$LOG"; then
        echo "t06a1 wrote LANGW during reload with existing default"; return 1
    fi

    # (a2) Pending reload via PFCTX_APPLY_PENDING_FILE with existing live default -> LANGW NOT written!
    sandbox t06a2 || return 1
    printf 'default\t192.168.1.254\tvtnet0\n192.168.1.0/24\tlink#1\tvtnet0\n' > "$d/net/routes"
    printf 'pending=1\nreload_all=NO\nreload_iface=YES\nconfig_hash=%s\nrun_id=1.1\ncreated_at=1\n' "$(file_md5 "$xml_file")" > "$d/pfcontext.apply.pending"
    write_ctx "ETH0_MAC='02:00:00:00:00:11'
ETH0_IP='192.168.1.10'
ETH0_MASK='255.255.255.0'
ETH0_TYPE='lan'
ETH0_GATEWAY='192.168.1.1'"
    run_ctx || return 1
    if [ "$(xsel "count(//gateways/gateway_item[name='LANGW'])" "$xml_file")" != "0" ] \
        || ! grep -q 'restartallwan' "$PFSSH_LOG"; then
        echo "t06a2 wrote LANGW during pending reload"; return 1
    fi

    # (b) Reload needed (RC_RELOAD_IFACE=YES) & NO live default -> LANGW IS written & added!
    sandbox t06b || return 1
    write_ctx "ETH0_MAC='02:00:00:00:00:11'
ETH0_IP='192.168.1.10'
ETH0_MASK='255.255.255.0'
ETH0_TYPE='lan'
ETH0_GATEWAY='192.168.1.1'
RC_RELOAD_IFACE='YES'"
    run_ctx || return 1
    if ! assert_langw_xml "192.168.1.1" \
        || ! grep -q 'restartallwan' "$PFSSH_LOG" \
        || ! grep -qx 'route add default 192.168.1.1' "$ROUTE_LOG" \
        || [ "$(count_lines "$ROUTE_MUT_BAD_LOG")" -ne 0 ]; then
        echo "t06b reload without default failed"; return 1
    fi

    # (c) Reload needed (subnet change) & existing default on another NIC, old LANGW becomes unreachable -> new LANGW IS written!
    _if='    <lan><descr>LAN</descr><enable/><if>vtnet0</if><spoofmac>02:00:00:00:00:11</spoofmac><ipaddr>192.168.1.10</ipaddr><subnet>24</subnet><gateway>LANGW</gateway></lan>'
    _gw='  <gateways><gateway_item><interface>lan</interface><gateway>192.168.1.1</gateway><name>LANGW</name><ipprotocol>inet</ipprotocol></gateway_item><defaultgw4>LANGW</defaultgw4></gateways>'
    sandbox t06c "$_if" "$_gw" || return 1
    # Existing default via another NIC (so route guard on vtnet0 does not block subnet change).
    printf 'default\t10.9.9.1\tvtnet9\n192.168.1.0/24\tlink#1\tvtnet0\n' > "$d/net/routes"
    write_ctx "ETH0_MAC='02:00:00:00:00:11'
ETH0_IP='192.168.2.10'
ETH0_MASK='255.255.255.0'
ETH0_TYPE='lan'
ETH0_GATEWAY='192.168.2.1'"
    run_ctx || return 1
    if ! assert_langw_xml "192.168.2.1" \
        || [ "$(count_lines "$ROUTE_MUT_BAD_LOG")" -ne 0 ] \
        || ! grep -q '^default	10\.9\.9\.1	vtnet9$' "$d/net/routes"; then
        echo "t06c reload with unreachable old LANGW failed"; return 1
    fi
}

# ---------------------------------------------------------------- 7
# Live route guards:
#   - netstat failure / empty output without header -> do NOT add default;
#   - next hop routes via another NIC (overlapping/more-specific subnet) -> do NOT add;
#   - route add failure -> WARN, run still succeeds (rc=0);
#   - NOT_SAVED -> zero live route additions;
#   - XML read error -> WARN, gateways untouched, run still succeeds.
t07() {
    # (a) netstat read failure -> XML saved, NO route add!
    sandbox t07a || return 1
    write_ctx "ETH0_MAC='02:00:00:00:00:11'
ETH0_IP='192.168.1.10'
ETH0_MASK='255.255.255.0'
ETH0_TYPE='lan'
ETH0_GATEWAY='192.168.1.1'"
    ( export MOCK_NETSTAT_FAIL=1; run_ctx ) || return 1
    if ! assert_langw_xml "192.168.1.1" || [ "$(count_lines "$ROUTE_LOG")" -ne 0 ] \
        || ! grep -q '\[WARN\].*routing table' "$LOG"; then
        echo "t07a netstat fail added route"; return 1
    fi

    # (b) Empty netstat stdout (missing Destination header) -> NO route add!
    sandbox t07b || return 1
    write_ctx "ETH0_MAC='02:00:00:00:00:11'
ETH0_IP='192.168.1.10'
ETH0_MASK='255.255.255.0'
ETH0_TYPE='lan'
ETH0_GATEWAY='192.168.1.1'"
    ( export MOCK_NETSTAT_EMPTY=1; run_ctx ) || return 1
    if ! assert_langw_xml "192.168.1.1" || [ "$(count_lines "$ROUTE_LOG")" -ne 0 ]; then
        echo "t07b empty netstat added route"; return 1
    fi

    # (c) Overlapping more-specific subnet on another NIC (vtnet1) catches next hop -> NO route add!
    sandbox t07c || return 1
    printf '192.168.1.0/24\tlink#1\tvtnet0\n192.168.1.0/25\tlink#2\tvtnet1\n' > "$d/net/routes"
    write_ctx "ETH0_MAC='02:00:00:00:00:11'
ETH0_IP='192.168.1.10'
ETH0_MASK='255.255.255.0'
ETH0_TYPE='lan'
ETH0_GATEWAY='192.168.1.1'"
    run_ctx || return 1
    if ! assert_langw_xml "192.168.1.1" || [ "$(count_lines "$ROUTE_LOG")" -ne 0 ] \
        || ! grep -q '\[WARN\].*vtnet0' "$LOG"; then
        echo "t07c overlapping subnet added route"; return 1
    fi

    # (d) route add default fails -> WARN, rc=0!
    sandbox t07d || return 1
    write_ctx "ETH0_MAC='02:00:00:00:00:11'
ETH0_IP='192.168.1.10'
ETH0_MASK='255.255.255.0'
ETH0_TYPE='lan'
ETH0_GATEWAY='192.168.1.1'"
    ( export MOCK_ROUTE_ADD_FAIL=1; run_ctx ) || return 1
    if ! assert_langw_xml "192.168.1.1" \
        || ! grep -q '\[WARN\].*Failed adding default route' "$LOG"; then
        echo "t07d route add fail"; return 1
    fi

    # (e) NOT_SAVED (concurrent XML modification before commit) -> NO live route add!
    sandbox t07e || return 1
    : > "$d/concurrent.trig"
    write_ctx "ETH0_MAC='02:00:00:00:00:11'
ETH0_IP='192.168.1.10'
ETH0_MASK='255.255.255.0'
ETH0_TYPE='lan'
ETH0_GATEWAY='192.168.1.1'"
    _rc=0
    ( export MOCK_CONCURRENT_EDIT_XML="$d/concurrent.trig"; run_ctx ) || _rc=$?
    if [ "$_rc" -eq 0 ] || [ "$(count_lines "$ROUTE_LOG")" -ne 0 ] \
        || ! grep -q 'concurrent WebGUI edit' "$xml_file" \
        || [ "$(xsel "count(//gateways/gateway_item[name='LANGW'])" "$xml_file")" != "0" ]; then
        echo "t07e NOT_SAVED touched live route or overwrote XML (rc=$_rc)"; return 1
    fi

    # (f) XML read error inside LAN gateway block -> WARN, gateways untouched, rc=0!
    sandbox t07f || return 1
    _md5=$(file_md5 "$xml_file")
    write_ctx "ETH0_MAC='02:00:00:00:00:11'
ETH0_IP='192.168.1.10'
ETH0_MASK='255.255.255.0'
ETH0_TYPE='lan'
ETH0_GATEWAY='192.168.1.1'"
    ( export MOCK_XML_FAIL_MATCH="LANGW"; run_ctx ) || return 1
    if [ "$(file_md5 "$xml_file")" != "$_md5" ] \
        || [ "$(count_lines "$ROUTE_LOG")" -ne 0 ] \
        || ! grep -q '\[WARN\].*LANGW' "$LOG"; then
        echo "t07f XML read error"; return 1
    fi

    # (g) External config.xml edit during _ctx_lan_read_routes (3rd post-commit netstat, after after_xml_sync & after_reload)
    # -> re-check hash right before route add, skip add and log WARN!
    sandbox t07g || return 1
    printf '3\n' > "$d/postcommit.trig"
    write_ctx "ETH0_MAC='02:00:00:00:00:11'
ETH0_IP='192.168.1.10'
ETH0_MASK='255.255.255.0'
ETH0_TYPE='lan'
ETH0_GATEWAY='192.168.1.1'"
    ( export MOCK_NETSTAT_EDIT_XML="$d/postcommit.trig"; run_ctx ) || return 1
    if [ "$(count_lines "$ROUTE_LOG")" -ne 0 ] \
        || ! grep -q 'post-commit WebGUI edit' "$xml_file" \
        || ! grep -q '\[WARN\].*config\.xml changed before live default route add' "$LOG"; then
        echo "t07g post-commit XML edit still added route"; return 1
    fi

    # (h) Another writer holds config.lock during post-commit live route add -> route add skipped, 1 WARN, rc=0!
    sandbox t07h || return 1
    printf '3\n' > "$d/holdlock.trig"
    write_ctx "ETH0_MAC='02:00:00:00:00:11'
ETH0_IP='192.168.1.10'
ETH0_MASK='255.255.255.0'
ETH0_TYPE='lan'
ETH0_GATEWAY='192.168.1.1'"
    _rc=0
    ( export PFCTX_LOCK_TIMEOUT=1 MOCK_NETSTAT_HOLD_LOCK="$d/holdlock.trig"; run_ctx ) || _rc=$?
    _hpid=$(cat "$d/holdlock.trig.pid" 2>/dev/null || true)
    _held=1
    [ -n "$_hpid" ] && kill -0 "$_hpid" 2>/dev/null && _held=0
    : > "$d/holdlock.trig.release"
    [ -n "$_hpid" ] && { wait_for_pid_exit "$_hpid" || kill "$_hpid" 2>/dev/null || true; }
    if [ -e "$d/holdlock.trig.notready" ] || [ "$_held" -ne 0 ]; then
        echo "t07h config.lock holder not ready before netstat returned, or ended before the run did"; return 1
    fi
    if [ "$_rc" -ne 0 ] || ! assert_langw_xml "192.168.1.1" \
        || [ "$(count_lines "$ROUTE_LOG")" -ne 0 ] \
        || [ "$(grep -c '\[WARN\].*config\.lock' "$LOG")" -ne 1 ]; then
        echo "t07h busy config.lock did not skip route add (rc=$_rc)"; return 1
    fi
}

# ---------------------------------------------------------------- 8
# Early mode (--early): creates LANGW in config.xml without touching live routes;
# also works on a fresh template without existing LAN in config.xml.
t08() {
    sandbox t08 "" "" || return 1
    write_ctx "ETH0_MAC='02:00:00:00:00:11'
ETH0_IP='192.168.1.10'
ETH0_MASK='255.255.255.0'
ETH0_TYPE='lan'
ETH0_GATEWAY='192.168.1.1'"
    run_ctx --early || return 1
    if ! assert_langw_xml "192.168.1.1" \
        || [ "$(xsel '//interfaces/lan/ipaddr' "$xml_file")" != "192.168.1.10" ] \
        || [ "$(count_lines "$ROUTE_LOG")" -ne 0 ] \
        || [ "$(count_lines "$IFACE_LOG")" -ne 0 ]; then
        echo "t08 early fresh LAN failed"; return 1
    fi
}

# ---------------------------------------------------------------- 9
# With WAN present (either in config.xml, assigned by plan, or removed in the same run):
# LAN ETHx_GATEWAY is ignored; WANGW behavior unchanged.
t09() {
    # (a) WAN + LAN both in context -> WAN gets WANGW, LAN ETH1_GATEWAY ignored (no LANGW).
    sandbox t09a "" "" || return 1
    netmock_add_iface "$d/net" vtnet1 "02:00:00:00:00:22" UP "LAN" "192.168.1.10" "255.255.255.0"
    write_ctx "ETH0_MAC='02:00:00:00:00:11'
ETH0_IP='198.51.100.10'
ETH0_MASK='255.255.255.0'
ETH0_TYPE='wan'
ETH0_GATEWAY='198.51.100.1'
ETH1_MAC='02:00:00:00:00:22'
ETH1_IP='192.168.1.10'
ETH1_MASK='255.255.255.0'
ETH1_TYPE='lan'
ETH1_GATEWAY='192.168.1.1'"
    run_ctx || return 1
    if [ "$(xsel "count(//gateways/gateway_item[name='LANGW'])" "$xml_file")" != "0" ] \
        || [ "$(xsel 'count(//interfaces/lan/gateway)' "$xml_file")" != "0" ] \
        || [ "$(xsel '//gateways/defaultgw4' "$xml_file")" != "WANGW" ]; then
        echo "t09a WAN present created LANGW"; return 1
    fi

    # (b) WAN existed in original config.xml and is removed in THIS run -> no-WAN mode starts NEXT run only.
    _both='    <wan><descr>WAN</descr><enable/><if>vtnet1</if><spoofmac>02:00:00:00:00:22</spoofmac><ipaddr>198.51.100.10</ipaddr><subnet>24</subnet></wan>
    <lan><descr>LAN</descr><enable/><if>vtnet0</if><spoofmac>02:00:00:00:00:11</spoofmac><ipaddr>192.168.1.10</ipaddr><subnet>24</subnet></lan>'
    sandbox t09b "$_both" || return 1
    write_ctx "ETH0_MAC='02:00:00:00:00:11'
ETH0_IP='192.168.1.10'
ETH0_MASK='255.255.255.0'
ETH0_TYPE='lan'
ETH0_GATEWAY='192.168.1.1'"
    run_ctx || return 1
    if [ "$(xsel "count(//gateways/gateway_item[name='LANGW'])" "$xml_file")" != "0" ]; then
        echo "t09b created LANGW on the same run WAN was removed"; return 1
    fi
    # Next run (now original config.xml has no WAN) -> LANGW IS created!
    run_ctx || return 1
    if ! assert_langw_xml "192.168.1.1"; then
        echo "t09b next run after WAN removal did not create LANGW"; return 1
    fi
}

# ---------------------------------------------------------------- 10
# pfcontext-golden-image --all removes all three LANGW XML nodes on a physical LAN
# (interfaces/lan/gateway, gateways/gateway_item[name='LANGW'], gateways/defaultgw4).
t10() {
    S="$TMPDIR_ROOT/t10_gi"
    mkdir -p "$S/conf/backup" "$S/state" "$S/run" "$S/ev" "$S/ssh" "$S/root/.ssh" "$S/log" "$S/bin" "$S/tmp"
    cat > "$S/conf/config.xml" <<EOF
<?xml version="1.0"?>
<pfsense>
  <system>
    <hostname>tmpl</hostname><domain>localdomain</domain>
    <webgui><ssl-certref>cert1</ssl-certref></webgui>
    <user><name>admin</name><bcrypt-hash>$("$PHP_REAL" -r 'echo password_hash("p", PASSWORD_BCRYPT);')</bcrypt-hash></user>
  </system>
  <cert><refid>cert1</refid><descr>GUI default (1)</descr><crt>Q0VSVA==</crt><prv>UFJW</prv></cert>
  <interfaces>
    <lan><descr>LAN</descr><enable/><if>vtnet0</if><spoofmac>02:00:00:00:00:11</spoofmac><ipaddr>192.168.1.10</ipaddr><subnet>24</subnet><gateway>LANGW</gateway></lan>
  </interfaces>
  <gateways>
    <gateway_item><interface>lan</interface><gateway>192.168.1.1</gateway><name>LANGW</name><ipprotocol>inet</ipprotocol></gateway_item>
    <defaultgw4>LANGW</defaultgw4>
  </gateways>
</pfsense>
EOF
    printf 'Q0VSVA==' | sha256sum | awk '{print $1}' > "$S/state/webgui.cert.installed"
    printf 'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAITestKey\n' > "$S/ssh/ssh_host_ed25519_key.pub"
    printf 'ed25519 %s\n' "$(sha256sum < "$S/ssh/ssh_host_ed25519_key.pub" | awk '{print $1}')" > "$S/state/sshkeys.installed"
    : > "$S/run/hold"
    : > "$S/log/context.log"
    : > "$S/cp"
    cat > "$S/bin/xml" <<EOF
#!/bin/sh
exec "$REAL_XMLSTARLET" "\$@"
EOF
    cat > "$S/bin/php" <<EOF
#!/bin/sh
exec "$PHP_REAL" "\$@"
EOF
    cat > "$S/bin/pkg" <<'EOF'
#!/bin/sh
exit 0
EOF
    cat > "$S/bin/pfSsh.php" <<'EOF'
#!/bin/sh
exit 0
EOF
    cat > "$S/bin/shutdown" <<'EOF'
#!/bin/sh
exit 0
EOF
    chmod +x "$S/bin"/*
    t_lock_tool_install "$S/bin" || return 1
    t_hash_tools_install "$S/bin" || return 1
    PATH="$S/bin:$T_SYS_PATH" TMPDIR="$S/tmp" \
        PFCTX_MODULES_DIR="$SRC_DIR/etc/context.d/modules" \
        PFCTX_STATE_DIR="$S/state" PFCTX_XML_FILE="$S/conf/config.xml" \
        PFCTX_RUN_LOCK="$S/run/pf.lock" PFCTX_RESIZE_LOCK="$S/run/rz.lock" \
        PFCTX_CONFIG_LOCK="$S/run/cfg.lock" PFCTX_CONFIG_CACHE="$S/run/cfg.cache" \
        PFCTX_EVENT_DIR="$S/ev" PFCTX_FIRSTBOOT_FLAG="$S/state/firstboot" \
        PFCTX_LOGLEVEL_FILE="$S/state/loglevel" \
        PFCTX_PKG_BUSY_FILE="$S/run/pkg.busy" PFCTX_CERT_HOLD="$S/run/hold" \
        PFCTX_CERT_STATE="$S/state/webgui.cert.installed" PFCTX_SSHKEY_STATE="$S/state/sshkeys.installed" \
        PFCTX_SSH_DIR="$S/ssh" PFCTX_APPLY_PENDING_FILE="$S/run/apply.pending" \
        PFCTX_DNS_PENDING_FILE="$S/run/dns.pending" PFCTX_CHANGEPASS="$S/cp" PFCTX_ROOT_HOME="$S/root" \
        PFCTX_LOG="$S/log/context.log" PFCTX_LOG_DIR="$S/log" \
        PFCTX_GI_ALLOW_NONROOT=1 \
        sh "$GOLDEN_BIN" --all --keep-admin-password --yes > "$S/out" 2>&1 || { echo "t10 gi failed"; return 1; }
    if [ "$(xsel 'count(//interfaces/lan/gateway)' "$S/conf/config.xml")" != "0" ] \
        || [ "$(xsel 'count(//gateways/gateway_item)' "$S/conf/config.xml")" != "0" ] \
        || [ "$(xsel 'count(//gateways/defaultgw4)' "$S/conf/config.xml")" != "0" ]; then
        echo "t10 golden-image left LANGW nodes behind"; return 1
    fi
}

run_case 1 "Без WAN: создание LANGW, add default при отсутствии, без reload/delete, повтор UNCHANGED, ETHERNETx" t01
run_case 2 "Без WAN: обновление адреса LANGW с сохранением полей/чужих узлов; при живом default — без delete/reload" t02
run_case 3 "Без WAN: пусто (no-op), неверный/вне подсети/LAN IP/сеть/broadcast/DHCP (1 WARN, rc=0), WAN_GATEWAY отказ" t03
run_case 4 "Без WAN: чужой/inet6/дубль/disabled LANGW — WARN, шлюзы не трогаются" t04
run_case 5 "Без WAN: смена подсети с отсоединением недостижимого LANGW (normal/reload/early) и 3 негативных случая" t05
run_case 6 "Без WAN: прогон с reload (вкл. pending) — 3 исхода (есть default / нет default / старый LANGW недостижим)" t06
run_case 7 "Без WAN: ошибки чтения таблицы, пустой netstat, пересечение подсетей, отказ add, NOT_SAVED, сбой XML" t07
run_case 8 "Без WAN: early (--early) создаёт LANGW без живых изменений маршрутов" t08
run_case 9 "С WAN (или при удалении WAN в этом же прогоне): LAN ETHx_GATEWAY игнорируется" t09
run_case 10 "pfcontext-golden-image --all убирает все три узла LANGW на физической LAN" t10

run_cases_wait

echo "SUMMARY: PASS=$PASS_COUNT FAIL=$FAIL_COUNT SKIP=$SKIP_COUNT"
[ "$FAIL_COUNT" -eq 0 ]
