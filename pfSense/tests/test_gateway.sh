#!/bin/sh
set -eu

SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
# shellcheck source=tests/lib_common.sh
. "$SCRIPT_DIR/lib_common.sh"
REPO_DIR=$(CDPATH= cd -- "$SCRIPT_DIR/.." && pwd)

CONTEXT_ONLY="$REPO_DIR/etc/context.d/ContextOnly"
PFCTL_MOD="$REPO_DIR/etc/context.d/modules/pfctl.sh"
SYNC_CONF="$REPO_DIR/etc/context.d/modules/sync-conf.sh"
RELOAD_IFACE="$REPO_DIR/etc/context.d/modules/reload-iface.sh"
FIXTURE_XML="$SCRIPT_DIR/fixtures/config.xml"
PFCTX_MODULES_DIR="${PFCTX_MODULES_DIR:-$REPO_DIR/etc/context.d/modules}"
export PFCTX_MODULES_DIR

PASS_COUNT=0
FAIL_COUNT=0
SKIP_COUNT=0



if ! command -v python3 >/dev/null 2>&1; then
    report_case "0" "Проверка зависимостей (python3)" "SKIP" "python3 not found"
    echo "SUMMARY: PASS=$PASS_COUNT FAIL=$FAIL_COUNT SKIP=$SKIP_COUNT"
    exit 0
fi

REAL_XMLSTARLET=$(resolve_xmlstarlet_binary || true)
if [ "${REQUIRE_REAL_XMLSTARLET:-0}" = "1" ] && [ -z "$REAL_XMLSTARLET" ]; then
    report_case "0" "Проверка зависимостей (real xmlstarlet)" "SKIP" "xmlstarlet binary not found (REQUIRE_REAL_XMLSTARLET=1)"
    echo "SUMMARY: PASS=$PASS_COUNT FAIL=$FAIL_COUNT SKIP=$SKIP_COUNT"
    exit 0
fi

for req in "$CONTEXT_ONLY" "$PFCTL_MOD" "$SYNC_CONF" "$RELOAD_IFACE" "$FIXTURE_XML"; do
    if [ ! -f "$req" ]; then
        report_case "0" "Проверка файлов проекта ($req)" "FAIL" "missing_required_file"
        echo "SUMMARY: PASS=$PASS_COUNT FAIL=$FAIL_COUNT SKIP=$SKIP_COUNT"
        exit 1
    fi
done

TMPDIR_ROOT=$(mktemp -d "${TMPDIR:-/tmp}/pfctx_gw.XXXXXX")
trap 'rm -rf "$TMPDIR_ROOT"' EXIT

MOCK_BIN="$TMPDIR_ROOT/bin"
mkdir -p "$MOCK_BIN"

cat > "$MOCK_BIN/xml" <<'EOF'
#!/usr/bin/env python3
import os
import subprocess
import sys

args = sys.argv[1:]
real_bin = os.environ.get('REAL_XMLSTARLET_BIN', '')
real_mode = os.environ.get('MOCK_REAL_XML') == '1'

if not real_mode and args:
    subcmd = args[0]
    target_file = args[-1]
    if subcmd == 'sel':
        fail_sel = os.environ.get('MOCK_FAIL_XML_SEL_FILE', '')
        if fail_sel and os.path.abspath(target_file) == os.path.abspath(fail_sel):
            sys.stderr.write('Simulated xml sel failure\n')
            sys.exit(1)
    elif subcmd == 'ed':
        fail_ed = os.environ.get('MOCK_FAIL_XML_ED_FILE', '')
        noop_ed = os.environ.get('MOCK_NOOP_XML_ED_FILE', '')
        if fail_ed and os.path.abspath(target_file) == os.path.abspath(fail_ed):
            sys.stderr.write('Simulated xml ed failure\n')
            sys.exit(1)
        if noop_ed and os.path.abspath(target_file) == os.path.abspath(noop_ed):
            sys.exit(0)

if real_bin:
    res = subprocess.run([real_bin] + args)
    sys.exit(res.returncode)

sys.stderr.write('xmlstarlet binary not configured\n')
sys.exit(1)
EOF
chmod +x "$MOCK_BIN/xml"

cat > "$MOCK_BIN/ifconfig" <<'EOF'
#!/bin/sh
if [ "${1:-}" = "-l" ]; then
    printf '%s\n' "${MOCK_IFACES_LIST:-vtnet0 vtnet1}"
    exit 0
fi
if [ "${1:-}" = "vtnet0" ]; then
    echo "vtnet0: flags=8843<UP,BROADCAST,RUNNING> metric 0 mtu 1500"
    echo "        description: ${MOCK_VTNET0_DESCR:-WAN}"
    echo "        ether ${MOCK_VTNET0_MAC:-52:54:00:aa:bb:01}"
    exit 0
fi
if [ "${1:-}" = "vtnet1" ]; then
    echo "vtnet1: flags=8843<UP,BROADCAST,RUNNING> metric 0 mtu 1500"
    echo "        description: LAN"
    echo "        ether 52:54:00:aa:bb:02"
    exit 0
fi
exit 1
EOF
chmod +x "$MOCK_BIN/ifconfig"

cat > "$MOCK_BIN/netstat" <<'EOF'
#!/bin/sh
if [ "${MOCK_IPV6_ONLY:-0}" = "1" ]; then
    printf 'Internet:\nDestination Gateway\nInternet6:\ndefault fe80::1%%vtnet0 UGS vtnet0\n'
    exit 0
fi
if [ "${MOCK_NETSTAT_FORMAT:-freebsd}" = "linux" ]; then
    echo "Kernel IP routing table"
    echo "Destination     Gateway         Genmask         Flags   MSS Window  irtt Iface"
    if [ -n "${MOCK_CURRENT_GW:-}" ]; then
        echo "0.0.0.0         ${MOCK_CURRENT_GW}        0.0.0.0         UG        0 0          0 vtnet0"
    fi
else
    echo "Routing tables"
    echo "Internet:"
    echo "Destination        Gateway            Flags     Netif Expire"
    if [ -n "${MOCK_CURRENT_GW:-}" ]; then
        echo "default            ${MOCK_CURRENT_GW}        UGS      vtnet0"
    fi
fi
exit 0
EOF
chmod +x "$MOCK_BIN/netstat"

cat > "$MOCK_BIN/route" <<'EOF'
#!/bin/sh
if [ -n "${ROUTE_LOG:-}" ]; then
    echo "$*" >> "$ROUTE_LOG"
fi
if [ "${1:-}" = "delete" ] && [ "${2:-}" = "default" ]; then
    if [ "${MOCK_ROUTE_DEL_FAIL:-0}" = "1" ]; then
        echo "route: delete default failed" >&2
        exit 1
    fi
    if [ -n "${ACTIVE_GW_FILE:-}" ]; then
        : > "$ACTIVE_GW_FILE"
    fi
    exit 0
fi
if [ "${1:-}" = "add" ] && [ "${2:-}" = "default" ]; then
    gw="${3:-}"
    if [ "${MOCK_ROUTE_ADD_FAIL:-0}" = "1" ] && [ "$gw" = "${MOCK_FAIL_ADD_TARGET:-$gw}" ]; then
        echo "route: add default $gw failed" >&2
        exit 1
    fi
    if [ -n "${ACTIVE_GW_FILE:-}" ]; then
        printf '%s' "$gw" > "$ACTIVE_GW_FILE"
    fi
    exit 0
fi
exit 1
EOF
chmod +x "$MOCK_BIN/route"

cat > "$MOCK_BIN/pfSsh.php" <<'EOF'
#!/bin/sh
if [ "${1:-}" = "playback" ] && [ "${2:-}" = "restartallwan" ]; then
    if [ -n "${RESTART_COUNT_FILE:-}" ]; then
        cnt=0
        [ -f "$RESTART_COUNT_FILE" ] && cnt=$(cat "$RESTART_COUNT_FILE")
        echo $((cnt + 1)) > "$RESTART_COUNT_FILE"
    fi
fi
exit 0
EOF
chmod +x "$MOCK_BIN/pfSsh.php"

export REAL_XMLSTARLET_BIN="$REAL_XMLSTARLET"
export PATH="$MOCK_BIN:$PATH"

GW_BLOCK="$TMPDIR_ROOT/gw_block.sh"
sed -n '/^# --- Gateway and default route configuration ---$/,/^# --- ADDITIONAL MODULES/p' "$CONTEXT_ONLY" | sed '$d' > "$GW_BLOCK"
TAIL_BLOCK="$TMPDIR_ROOT/tail_block.sh"
sed -n '/^# Remove the PID file after successful completion of operations/,$p' "$CONTEXT_ONLY" > "$TAIL_BLOCK"

xml_val() {
    MOCK_REAL_XML=1 "$MOCK_BIN/xml" sel -t -v "$1" "$2" 2>/dev/null || true
}

build_gw_xml() {
    target="$1"
    with_wan="$2"
    python3 - "$FIXTURE_XML" "$target" "$with_wan" <<'PYEOF'
import sys, xml.etree.ElementTree as ET
src, dst, with_wan = sys.argv[1:4]
tree = ET.parse(src)
root = tree.getroot()
ifaces = root.find('interfaces')
for ch in list(ifaces):
    ifaces.remove(ch)
if with_wan == 'yes':
    wan = ET.SubElement(ifaces, 'wan')
    ET.SubElement(wan, 'descr').text = 'WAN'
    ET.SubElement(wan, 'if').text = 'vtnet0'
    ET.SubElement(wan, 'ipaddr').text = '10.0.0.2'
    ET.SubElement(wan, 'subnet').text = '24'
    ET.SubElement(wan, 'blockpriv')
    ET.SubElement(wan, 'blockbogons')
lan = ET.SubElement(ifaces, 'lan')
ET.SubElement(lan, 'descr').text = 'LAN'
ET.SubElement(lan, 'if').text = 'vtnet1'
ET.SubElement(lan, 'ipaddr').text = '192.168.1.1'
ET.SubElement(lan, 'subnet').text = '24'
tree.write(dst, encoding='utf-8', xml_declaration=True)
PYEOF
}

reset_gw_env() {
    export MOCK_FAIL_XML_SEL_FILE=""
    export MOCK_FAIL_XML_ED_FILE=""
    export MOCK_NOOP_XML_ED_FILE=""
    export MOCK_IFACES_LIST="vtnet0 vtnet1"
    export MOCK_VTNET0_DESCR="WAN"
    export MOCK_VTNET0_MAC="52:54:00:aa:bb:01"
    export MOCK_NETSTAT_FORMAT="freebsd"
    export MOCK_CURRENT_GW=""
    export MOCK_ROUTE_DEL_FAIL=0
    export MOCK_ROUTE_ADD_FAIL=0
    export MOCK_FAIL_ADD_TARGET=""
    export ROUTE_LOG=""
    export ACTIVE_GW_FILE=""
    export RESTART_COUNT_FILE=""
    PASSWORD_SYNC_FAILED="NO"
    XML_SYNC_FAILED="NO"
    CONTEXT_ERROR="NO"
    RC_RELOAD_ALL="NO"
    RC_RELOAD_IFACE="NO"
    PFCTL=""
    WAN_GATEWAY=""
    unset ETH0_MAC ETH0_GATEWAY ETHERNET1_MAC ETHERNET1_GATEWAY 2>/dev/null || true
    export PASSWORD_SYNC_FAILED XML_SYNC_FAILED CONTEXT_ERROR RC_RELOAD_ALL RC_RELOAD_IFACE
}

run_gw_pipeline() {
    tail_rc=0
    . "$REPO_DIR/etc/context.d/modules/lock.sh"
    . "$REPO_DIR/etc/context.d/modules/net-state.sh"
    . "$GW_BLOCK"
    . "$PFCTL_MOD"
    . "$SYNC_CONF"
    . "$RELOAD_IFACE"
    ( . "$TAIL_BLOCK" ) || tail_rc=$?
}

# 1: Create gateways section, WANGW, defaultgw4, and wan/gateway from scratch
(
    d="$TMPDIR_ROOT/g1"; mkdir -p "$d"
    xml_file="$d/config.xml"; backup_xml_file="$d/backup.xml"; LOG="$d/ctx.log"; PID="$d/net.pid"
    : > "$LOG"; echo add > "$PID"
    build_gw_xml "$xml_file" "yes"
    cp "$xml_file" "$backup_xml_file"
    reset_gw_env
    export ROUTE_LOG="$d/route.log" ACTIVE_GW_FILE="$d/active.gw" RESTART_COUNT_FILE="$d/r.cnt"
    : > "$ROUTE_LOG"; echo 0 > "$RESTART_COUNT_FILE"
    WAN_GATEWAY="10.0.0.1"
    run_gw_pipeline
    [ "$tail_rc" -eq 0 ] \
        && [ "$(cat "$ACTIVE_GW_FILE")" = "10.0.0.1" ] \
        && [ "$(xml_val "count(//gateways/gateway_item[name='WANGW'])" "$xml_file")" = "1" ] \
        && [ "$(xml_val "//gateways/gateway_item[name='WANGW']/gateway" "$xml_file")" = "10.0.0.1" ] \
        && [ "$(xml_val "//gateways/gateway_item[name='WANGW']/ipprotocol" "$xml_file")" = "inet" ] \
        && [ "$(xml_val "count(//gateways/defaultgw4)" "$xml_file")" = "1" ] \
        && [ "$(xml_val "//gateways/defaultgw4" "$xml_file")" = "WANGW" ] \
        && [ "$(xml_val "count(//interfaces/wan/gateway)" "$xml_file")" = "1" ] \
        && [ "$(xml_val "//interfaces/wan/gateway" "$xml_file")" = "WANGW" ] \
        && [ ! -f "$PID" ]
) && report_case "1" "Создание секции gateways, WANGW и defaultgw4 с нуля" "PASS" "created_pfsense_compliant" || report_case "1" "Создание секции gateways, WANGW и defaultgw4 с нуля" "FAIL" "creation_failed"

# 2: Update existing WAN_GATEWAY to new IPv4 without duplicates
(
    d="$TMPDIR_ROOT/g2"; mkdir -p "$d"
    xml_file="$d/config.xml"; backup_xml_file="$d/backup.xml"; LOG="$d/ctx.log"; PID="$d/net.pid"
    : > "$LOG"; echo add > "$PID"
    build_gw_xml "$xml_file" "yes"
    cp "$xml_file" "$backup_xml_file"
    reset_gw_env
    export ROUTE_LOG="$d/route.log" ACTIVE_GW_FILE="$d/active.gw" RESTART_COUNT_FILE="$d/r.cnt"
    : > "$ROUTE_LOG"; echo 0 > "$RESTART_COUNT_FILE"
    WAN_GATEWAY="10.0.0.1"
    run_gw_pipeline

    : > "$ROUTE_LOG"
    backup_xml_file="$d/backup2.xml"
    cp "$xml_file" "$backup_xml_file"
    export MOCK_CURRENT_GW="10.0.0.1"
    WAN_GATEWAY="10.0.0.254"
    run_gw_pipeline
    [ "$tail_rc" -eq 0 ] \
        && [ "$(cat "$ACTIVE_GW_FILE")" = "10.0.0.254" ] \
        && grep -q '^delete default 10\.0\.0\.1$' "$ROUTE_LOG" \
        && grep -q '^add default 10.0.0.254$' "$ROUTE_LOG" \
        && [ "$(xml_val "count(//gateways/gateway_item[name='WANGW'])" "$xml_file")" = "1" ] \
        && [ "$(xml_val "//gateways/gateway_item[name='WANGW']/gateway" "$xml_file")" = "10.0.0.254" ] \
        && [ "$(xml_val "count(//gateways/defaultgw4)" "$xml_file")" = "1" ] \
        && [ "$(xml_val "count(//interfaces/wan/gateway)" "$xml_file")" = "1" ]
) && report_case "2" "Изменение существующего WAN_GATEWAY на новый адрес" "PASS" "updated_route_and_xml_no_dups" || report_case "2" "Изменение существующего WAN_GATEWAY на новый адрес" "FAIL" "update_failed"

# 3: Idempotent re-application of identical WAN_GATEWAY
(
    d="$TMPDIR_ROOT/g3"; mkdir -p "$d"
    xml_file="$d/config.xml"; backup_xml_file="$d/backup.xml"; LOG="$d/ctx.log"; PID="$d/net.pid"
    : > "$LOG"; echo add > "$PID"
    build_gw_xml "$xml_file" "yes"
    cp "$xml_file" "$backup_xml_file"
    reset_gw_env
    export ROUTE_LOG="$d/route.log" ACTIVE_GW_FILE="$d/active.gw" RESTART_COUNT_FILE="$d/r.cnt"
    : > "$ROUTE_LOG"; echo 0 > "$RESTART_COUNT_FILE"
    WAN_GATEWAY="10.0.0.1"
    run_gw_pipeline
    r1=$(cat "$RESTART_COUNT_FILE")

    : > "$ROUTE_LOG"
    backup_xml_file="$d/backup2.xml"
    cp "$xml_file" "$backup_xml_file"
    RC_RELOAD_IFACE="NO"
    export MOCK_CURRENT_GW="10.0.0.1"
    # Even if xml ed is set to fail on noop, idempotency should not invoke xml ed
    export MOCK_FAIL_XML_ED_FILE="$backup_xml_file"
    run_gw_pipeline
    r2=$(cat "$RESTART_COUNT_FILE")
    [ "$tail_rc" -eq 0 ] && [ ! -s "$ROUTE_LOG" ] && [ "${RC_RELOAD_IFACE}" = "NO" ] \
        && [ "$r1" -eq 1 ] && [ "$r2" -eq 1 ] && [ ! -f "$backup_xml_file" ]
) && report_case "3" "Повторное применение идентичного WAN_GATEWAY (идемпотентность)" "PASS" "no_route_no_xml_ed_no_reload" || report_case "3" "Повторное применение идентичного WAN_GATEWAY (идемпотентность)" "FAIL" "not_idempotent"

# 4: Sync XML when runtime route already matches WAN_GATEWAY
(
    d="$TMPDIR_ROOT/g4"; mkdir -p "$d"
    xml_file="$d/config.xml"; backup_xml_file="$d/backup.xml"; LOG="$d/ctx.log"; PID="$d/net.pid"
    : > "$LOG"; echo add > "$PID"
    build_gw_xml "$xml_file" "yes"
    cp "$xml_file" "$backup_xml_file"
    reset_gw_env
    export ROUTE_LOG="$d/route.log" RESTART_COUNT_FILE="$d/r.cnt"
    : > "$ROUTE_LOG"; echo 0 > "$RESTART_COUNT_FILE"
    export MOCK_CURRENT_GW="10.0.0.1"
    WAN_GATEWAY="10.0.0.1"
    run_gw_pipeline
    [ "$tail_rc" -eq 0 ] && [ ! -s "$ROUTE_LOG" ] \
        && [ "$(xml_val "//gateways/gateway_item[name='WANGW']/gateway" "$xml_file")" = "10.0.0.1" ] \
        && [ "$(xml_val "//gateways/defaultgw4" "$xml_file")" = "WANGW" ] \
        && [ "$(xml_val "//interfaces/wan/gateway" "$xml_file")" = "WANGW" ]
) && report_case "4" "Синхронизация XML при уже совпадающем runtime-маршруте" "PASS" "xml_repaired_without_route_churn" || report_case "4" "Синхронизация XML при уже совпадающем runtime-маршруте" "FAIL" "xml_not_synced"

# 5: Deduplicate WANGW, defaultgw4, and interfaces/wan/gateway while preserving OTHERGW
(
    d="$TMPDIR_ROOT/g5"; mkdir -p "$d"
    xml_file="$d/config.xml"; backup_xml_file="$d/backup.xml"; LOG="$d/ctx.log"; PID="$d/net.pid"
    : > "$LOG"; echo add > "$PID"
    build_gw_xml "$xml_file" "yes"
    python3 - "$xml_file" <<'PYEOF'
import sys, xml.etree.ElementTree as ET
t = ET.parse(sys.argv[1]); r = t.getroot()
gws = ET.SubElement(r, 'gateways')
for gw in ('10.0.0.9', '10.0.0.8'):
    gi = ET.SubElement(gws, 'gateway_item')
    ET.SubElement(gi, 'name').text = 'WANGW'
    ET.SubElement(gi, 'gateway').text = gw
other = ET.SubElement(gws, 'gateway_item')
ET.SubElement(other, 'name').text = 'OTHERGW'
ET.SubElement(other, 'gateway').text = '172.16.0.1'
ET.SubElement(gws, 'defaultgw4').text = 'OLDGW'
ET.SubElement(gws, 'defaultgw4').text = 'WANGW'
wan = r.find('./interfaces/wan')
ET.SubElement(wan, 'gateway').text = 'OLDGW'
ET.SubElement(wan, 'gateway').text = 'WANGW'
t.write(sys.argv[1], encoding='utf-8', xml_declaration=True)
PYEOF
    cp "$xml_file" "$backup_xml_file"
    reset_gw_env
    export ROUTE_LOG="$d/route.log" ACTIVE_GW_FILE="$d/active.gw" RESTART_COUNT_FILE="$d/r.cnt"
    : > "$ROUTE_LOG"; echo 0 > "$RESTART_COUNT_FILE"
    WAN_GATEWAY="10.0.0.50"
    run_gw_pipeline
    [ "$tail_rc" -eq 0 ] \
        && [ "$(xml_val "count(//gateways/gateway_item[name='WANGW'])" "$xml_file")" = "1" ] \
        && [ "$(xml_val "count(//gateways/gateway_item[name='OTHERGW'])" "$xml_file")" = "1" ] \
        && [ "$(xml_val "count(//gateways/defaultgw4)" "$xml_file")" = "1" ] \
        && [ "$(xml_val "count(//interfaces/wan/gateway)" "$xml_file")" = "1" ] \
        && [ "$(xml_val "//gateways/gateway_item[name='WANGW']/gateway" "$xml_file")" = "10.0.0.50" ]
) && report_case "5" "Устранение дубликатов XML-элементов шлюзов с сохранением OTHERGW" "PASS" "deduped_othergw_preserved" || report_case "5" "Устранение дубликатов XML-элементов шлюзов с сохранением OTHERGW" "FAIL" "dedup_failed"

# 6: Missing and empty WAN_GATEWAY
(
    d="$TMPDIR_ROOT/g6"; mkdir -p "$d"
    xml_file="$d/config.xml"; backup_xml_file="$d/backup.xml"; LOG="$d/ctx.log"; PID="$d/net.pid"
    : > "$LOG"; echo add > "$PID"
    build_gw_xml "$xml_file" "yes"
    cp "$xml_file" "$backup_xml_file"
    reset_gw_env
    export ROUTE_LOG="$d/route.log" RESTART_COUNT_FILE="$d/r.cnt"
    : > "$ROUTE_LOG"; echo 0 > "$RESTART_COUNT_FILE"
    unset WAN_GATEWAY
    run_gw_pipeline
    [ "$tail_rc" -eq 0 ] && [ ! -s "$ROUTE_LOG" ] && [ "$(xml_val "count(//gateways)" "$xml_file")" = "0" ]

    backup_xml_file="$d/backup2.xml"
    cp "$xml_file" "$backup_xml_file"
    WAN_GATEWAY=""
    run_gw_pipeline
    [ "$tail_rc" -eq 0 ] && [ ! -s "$ROUTE_LOG" ] && [ "$(xml_val "count(//gateways)" "$xml_file")" = "0" ]
) && report_case "6" "Отсутствующий и пустой WAN_GATEWAY" "PASS" "skipped_cleanly" || report_case "6" "Отсутствующий и пустой WAN_GATEWAY" "FAIL" "unexpected_change"

# 7: Invalid WAN_GATEWAY values rejected before route and XML edits
(
    for bad_gw in "999.1.1.1" "10.0.0.1/24" "not_an_ip" "0.0.0.0" "01.02.03.04" "fe80::1"; do
        d="$TMPDIR_ROOT/g7_$(printf '%s' "$bad_gw" | tr '/:' '__')"; mkdir -p "$d"
        xml_file="$d/config.xml"; backup_xml_file="$d/backup.xml"; LOG="$d/ctx.log"; PID="$d/net.pid"
        : > "$LOG"; echo add > "$PID"
        build_gw_xml "$xml_file" "yes"
        cp "$xml_file" "$backup_xml_file"
        xml_before=$(cat "$xml_file")
        reset_gw_env
        export ROUTE_LOG="$d/route.log" RESTART_COUNT_FILE="$d/r.cnt"
        : > "$ROUTE_LOG"; echo 0 > "$RESTART_COUNT_FILE"
        WAN_GATEWAY="$bad_gw"
        run_gw_pipeline
        [ "$tail_rc" -eq 1 ] && [ "${XML_SYNC_FAILED}" = "YES" ] && [ "${CONTEXT_ERROR}" = "YES" ] \
            && [ ! -s "$ROUTE_LOG" ] && [ "$xml_before" = "$(cat "$xml_file")" ] && [ "$(cat "$RESTART_COUNT_FILE")" -eq 0 ] || exit 1
    done
) && report_case "7" "Некорректные значения WAN_GATEWAY" "PASS" "all_6_invalid_rejected_rc=1" || report_case "7" "Некорректные значения WAN_GATEWAY" "FAIL" "invalid_gw_accepted"

# 8: Detect WAN_GATEWAY via ETHx and ETHERNETx by WAN MAC, and keep direct WAN_GATEWAY when ETHx_GATEWAY empty
(
    d="$TMPDIR_ROOT/g8"; mkdir -p "$d"
    xml_file="$d/config.xml"; backup_xml_file="$d/backup.xml"; LOG="$d/ctx.log"; PID="$d/net.pid"
    : > "$LOG"; echo add > "$PID"
    build_gw_xml "$xml_file" "yes"
    cp "$xml_file" "$backup_xml_file"
    reset_gw_env
    export ROUTE_LOG="$d/route.log" ACTIVE_GW_FILE="$d/active.gw" RESTART_COUNT_FILE="$d/r.cnt"
    : > "$ROUTE_LOG"; echo 0 > "$RESTART_COUNT_FILE"
    ETHERNET1_MAC="52:54:00:AA:BB:01"
    ETHERNET1_GATEWAY="10.0.10.1"
    run_gw_pipeline
    [ "$tail_rc" -eq 0 ] && [ "$(cat "$ACTIVE_GW_FILE")" = "10.0.10.1" ] \
        && [ "$(xml_val "//gateways/gateway_item[name='WANGW']/gateway" "$xml_file")" = "10.0.10.1" ]

    # Direct WAN_GATEWAY preserved when ETH0_GATEWAY is empty
    reset_gw_env
    export ROUTE_LOG="$d/route2.log" ACTIVE_GW_FILE="$d/active2.gw" RESTART_COUNT_FILE="$d/r.cnt"
    : > "$ROUTE_LOG"
    backup_xml_file="$d/backup2.xml"
    cp "$xml_file" "$backup_xml_file"
    ETH0_MAC="52:54:00:aa:bb:01"
    ETH0_GATEWAY=""
    WAN_GATEWAY="10.0.20.1"
    export MOCK_CURRENT_GW="10.0.10.1"
    run_gw_pipeline
    [ "$tail_rc" -eq 0 ] && [ "$(cat "$ACTIVE_GW_FILE")" = "10.0.20.1" ] \
        && [ "$(xml_val "//gateways/gateway_item[name='WANGW']/gateway" "$xml_file")" = "10.0.20.1" ]
) && report_case "8" "Определение WAN_GATEWAY через ETHx/ETHERNETx и приоритет при пустом ETHx_GATEWAY" "PASS" "mac_lookup_and_fallback_ok" || report_case "8" "Определение WAN_GATEWAY через ETHx/ETHERNETx и приоритет при пустом ETHx_GATEWAY" "FAIL" "mac_lookup_failed"

# 9: FreeBSD 'default' and Linux '0.0.0.0' netstat -rn detection
(
    for fmt in freebsd linux; do
        d="$TMPDIR_ROOT/g9_$fmt"; mkdir -p "$d"
        xml_file="$d/config.xml"; backup_xml_file="$d/backup.xml"; LOG="$d/ctx.log"; PID="$d/net.pid"
        : > "$LOG"; echo add > "$PID"
        build_gw_xml "$xml_file" "yes"
        cp "$xml_file" "$backup_xml_file"
        reset_gw_env
        export ROUTE_LOG="$d/route.log" RESTART_COUNT_FILE="$d/r.cnt" MOCK_NETSTAT_FORMAT="$fmt" MOCK_CURRENT_GW="10.0.30.1"
        : > "$ROUTE_LOG"; echo 0 > "$RESTART_COUNT_FILE"
        WAN_GATEWAY="10.0.30.1"
        run_gw_pipeline
        [ "$tail_rc" -eq 0 ] && [ ! -s "$ROUTE_LOG" ] && grep -q "matches desired: 10.0.30.1" "$LOG" || exit 1
    done
) && report_case "9" "Распознавание формата netstat -rn (FreeBSD default и Linux 0.0.0.0)" "PASS" "both_formats_matched" || report_case "9" "Распознавание формата netstat -rn (FreeBSD default и Linux 0.0.0.0)" "FAIL" "netstat_parse_failed"

# 10: route delete default failure
(
    d="$TMPDIR_ROOT/g10"; mkdir -p "$d"
    xml_file="$d/config.xml"; backup_xml_file="$d/backup.xml"; LOG="$d/ctx.log"; PID="$d/net.pid"
    : > "$LOG"; echo add > "$PID"
    build_gw_xml "$xml_file" "yes"
    cp "$xml_file" "$backup_xml_file"
    xml_before=$(cat "$xml_file")
    reset_gw_env
    export ROUTE_LOG="$d/route.log" ACTIVE_GW_FILE="$d/active.gw" RESTART_COUNT_FILE="$d/r.cnt"
    echo "10.0.0.1" > "$ACTIVE_GW_FILE"; : > "$ROUTE_LOG"; echo 0 > "$RESTART_COUNT_FILE"
    export MOCK_CURRENT_GW="10.0.0.1" MOCK_ROUTE_DEL_FAIL=1
    WAN_GATEWAY="10.0.0.2"
    run_gw_pipeline
    [ "$tail_rc" -eq 1 ] && [ "${XML_SYNC_FAILED}" = "YES" ] && [ "${CONTEXT_ERROR}" = "YES" ] \
        && [ "$(cat "$ACTIVE_GW_FILE")" = "10.0.0.1" ] \
        && [ "$xml_before" = "$(cat "$xml_file")" ] \
        && [ "$(cat "$RESTART_COUNT_FILE")" -eq 0 ] \
        && grep -q "ERROR: route delete default failed" "$LOG"
) && report_case "10" "Ошибка route delete default" "PASS" "aborted_xml_untouched_rc=1" || report_case "10" "Ошибка route delete default" "FAIL" "route_del_error_unhandled"

# 11: route add default failure restores previous gateway
(
    d="$TMPDIR_ROOT/g11"; mkdir -p "$d"
    xml_file="$d/config.xml"; backup_xml_file="$d/backup.xml"; LOG="$d/ctx.log"; PID="$d/net.pid"
    : > "$LOG"; echo add > "$PID"
    build_gw_xml "$xml_file" "yes"
    cp "$xml_file" "$backup_xml_file"
    xml_before=$(cat "$xml_file")
    reset_gw_env
    export ROUTE_LOG="$d/route.log" ACTIVE_GW_FILE="$d/active.gw" RESTART_COUNT_FILE="$d/r.cnt"
    echo "10.0.0.1" > "$ACTIVE_GW_FILE"; : > "$ROUTE_LOG"; echo 0 > "$RESTART_COUNT_FILE"
    export MOCK_CURRENT_GW="10.0.0.1" MOCK_ROUTE_ADD_FAIL=1 MOCK_FAIL_ADD_TARGET="10.0.0.2"
    WAN_GATEWAY="10.0.0.2"
    run_gw_pipeline
    [ "$tail_rc" -eq 1 ] && [ "${XML_SYNC_FAILED}" = "YES" ] && [ "${CONTEXT_ERROR}" = "YES" ] \
        && [ "$(cat "$ACTIVE_GW_FILE")" = "10.0.0.1" ] \
        && [ "$xml_before" = "$(cat "$xml_file")" ] \
        && [ "$(cat "$RESTART_COUNT_FILE")" -eq 0 ] \
        && grep -q "Restored previous default route 10.0.0.1" "$LOG"
) && report_case "11" "Ошибка route add default с восстановлением прежнего шлюза" "PASS" "rolled_back_to_10.0.0.1_rc=1" || report_case "11" "Ошибка route add default с восстановлением прежнего шлюза" "FAIL" "rollback_failed"

# 12: WAN missing in XML when WAN_GATEWAY set
(
    d="$TMPDIR_ROOT/g12"; mkdir -p "$d"
    xml_file="$d/config.xml"; backup_xml_file="$d/backup.xml"; LOG="$d/ctx.log"; PID="$d/net.pid"
    : > "$LOG"; echo add > "$PID"
    build_gw_xml "$xml_file" "no"
    cp "$xml_file" "$backup_xml_file"
    xml_before=$(cat "$xml_file")
    reset_gw_env
    export ROUTE_LOG="$d/route.log" RESTART_COUNT_FILE="$d/r.cnt"
    : > "$ROUTE_LOG"; echo 0 > "$RESTART_COUNT_FILE"
    WAN_GATEWAY="10.0.0.1"
    run_gw_pipeline
    [ "$tail_rc" -eq 1 ] && [ "${XML_SYNC_FAILED}" = "YES" ] && [ "${CONTEXT_ERROR}" = "YES" ] \
        && [ ! -s "$ROUTE_LOG" ] && [ "$xml_before" = "$(cat "$xml_file")" ] \
        && grep -q "target interface wan missing or ambiguous" "$LOG"
) && report_case "12" "Отсутствие интерфейса wan в XML при заданном WAN_GATEWAY" "PASS" "rejected_no_route_no_xml_rc=1" || report_case "12" "Отсутствие интерфейса wan в XML при заданном WAN_GATEWAY" "FAIL" "missing_wan_unhandled"

# 13: XML write error / no-op xml ed in gateway block
(
    d="$TMPDIR_ROOT/g13"; mkdir -p "$d"
    xml_file="$d/config.xml"; backup_xml_file="$d/backup.xml"; LOG="$d/ctx.log"; PID="$d/net.pid"
    : > "$LOG"; echo add > "$PID"
    build_gw_xml "$xml_file" "yes"
    cp "$xml_file" "$backup_xml_file"
    xml_before=$(cat "$xml_file")
    reset_gw_env
    export ROUTE_LOG="$d/route.log" ACTIVE_GW_FILE="$d/active.gw" RESTART_COUNT_FILE="$d/r.cnt"
    : > "$ROUTE_LOG"; echo 0 > "$RESTART_COUNT_FILE"
    export MOCK_NOOP_XML_ED_FILE="$backup_xml_file"
    WAN_GATEWAY="10.0.0.1"
    run_gw_pipeline
    [ "$tail_rc" -eq 1 ] && [ "${XML_SYNC_FAILED}" = "YES" ] && [ "${CONTEXT_ERROR}" = "YES" ] \
        && [ "$xml_before" = "$(cat "$xml_file")" ] \
        && [ "$(cat "$RESTART_COUNT_FILE")" -eq 0 ] \
        && grep -q "post-write verification failed for gateway WANGW" "$LOG"
) && report_case "13" "Ошибка записи XML / no-op xml ed в блоке шлюзов" "PASS" "post_verify_caught_noop_rc=1" || report_case "13" "Ошибка записи XML / no-op xml ed в блоке шлюзов" "FAIL" "gateway_noop_missed"

# 14: sync-conf.sh diff exit code distinction (0=match, 1=diff, 2=error)
(
    d="$TMPDIR_ROOT/g14"; mkdir -p "$d"
    xml_file="$d/config.xml"; backup_xml_file="$d/backup.xml"; LOG="$d/ctx.log"; PID="$d/net.pid"
    build_gw_xml "$xml_file" "yes"
    cp "$xml_file" "$backup_xml_file"

    # rc=0: match -> backup removed
    : > "$LOG"
    reset_env_flags() {
        PASSWORD_SYNC_FAILED="NO"; XML_SYNC_FAILED="NO"; CONTEXT_ERROR="NO"
        RC_RELOAD_ALL="NO"; RC_RELOAD_IFACE="NO"
        export PASSWORD_SYNC_FAILED XML_SYNC_FAILED CONTEXT_ERROR RC_RELOAD_ALL RC_RELOAD_IFACE
    }
    reset_env_flags
    . "$SYNC_CONF"
    [ ! -f "$backup_xml_file" ] && grep -q "No changes in config.xml" "$LOG"

    # rc=1: diff -> copied to config.xml
    : > "$LOG"
    cp "$xml_file" "$backup_xml_file"
    sed 's|<hostname>pfsense-test</hostname>|<hostname>diff-ok</hostname>|' "$backup_xml_file" > "$backup_xml_file.tmp" && mv "$backup_xml_file.tmp" "$backup_xml_file"
    reset_env_flags
    . "$SYNC_CONF"
    grep -q '<hostname>diff-ok</hostname>' "$xml_file" && grep -q "config.xml updated" "$LOG"

    # rc=2: diff error (e.g. diff wrapper exits 2) -> sync aborted, XML_SYNC_FAILED=YES, RC_RELOAD_IFACE=NO
    : > "$LOG"
    cp "$xml_file" "$backup_xml_file"
    sed 's|<hostname>diff-ok</hostname>|<hostname>must-not-apply</hostname>|' "$backup_xml_file" > "$backup_xml_file.tmp" && mv "$backup_xml_file.tmp" "$backup_xml_file"
    fake_diff_dir="$d/fakediff"; mkdir -p "$fake_diff_dir"
    cat > "$fake_diff_dir/diff" <<'DEOF'
#!/bin/sh
exit 2
DEOF
    chmod +x "$fake_diff_dir/diff"
    reset_env_flags
    RC_RELOAD_IFACE="YES"
    PATH="$fake_diff_dir:$PATH" . "$SYNC_CONF"
    [ "${XML_SYNC_FAILED}" = "YES" ] && [ "${CONTEXT_ERROR}" = "YES" ] \
        && [ "${RC_RELOAD_IFACE}" = "NO" ] && [ "${RC_RELOAD_ALL}" = "NO" ] \
        && ! grep -q '<hostname>must-not-apply</hostname>' "$xml_file" \
        && grep -q "ERROR: diff failed" "$LOG"
) && report_case "14" "Различение кодов завершения diff в sync-conf.sh (0 / 1 / >=2)" "PASS" "diff_0_1_2_handled_correctly" || report_case "14" "Различение кодов завершения diff в sync-conf.sh (0 / 1 / >=2)" "FAIL" "diff_rc_mishandled"

# 15: D-13: Preserve custom gateway fields (<monitor>, <weight>, <descr>, <monitor_disable>) on WANGW update,
# ignore IPv6 default route in pfctx_net_get_default_gw, and respect <disabled/> in pfctx_net_reconcile_gateway
(
    d="$TMPDIR_ROOT/g15"; mkdir -p "$d"
    xml_file="$d/config.xml"; backup_xml_file="$d/backup.xml"; LOG="$d/ctx.log"; PID="$d/net.pid"
    build_gw_xml "$xml_file" "yes"
    python3 - "$xml_file" <<'PYEOF'
import sys, xml.etree.ElementTree as ET
tree = ET.parse(sys.argv[1]); root = tree.getroot()
gws = ET.SubElement(root, 'gateways')
gi = ET.SubElement(gws, 'gateway_item')
ET.SubElement(gi, 'interface').text = 'wan'
ET.SubElement(gi, 'gateway').text = '10.0.0.1'
ET.SubElement(gi, 'name').text = 'WANGW'
ET.SubElement(gi, 'weight').text = '5'
ET.SubElement(gi, 'ipprotocol').text = 'inet'
ET.SubElement(gi, 'descr').text = 'Custom WAN GW'
ET.SubElement(gi, 'monitor').text = '8.8.8.8'
ET.SubElement(gi, 'monitor_disable').text = '1'
ET.SubElement(gi, 'nonlocalgateway').text = ''
ET.SubElement(gws, 'defaultgw4').text = 'WANGW'
tree.write(sys.argv[1], encoding='utf-8', xml_declaration=True)
PYEOF
    cp "$xml_file" "$backup_xml_file"
    : > "$LOG"
    ROUTE_LOG="$d/route.log"; : > "$ROUTE_LOG"
    export MOCK_CURRENT_GW="10.0.0.1" ROUTE_LOG
    WAN_GATEWAY="10.0.0.254"
    XML_SYNC_FAILED="NO"; CONTEXT_ERROR="NO"
    . "$GW_BLOCK"
    . "$SYNC_CONF"
    [ "${XML_SYNC_FAILED}" = "NO" ] \
        && [ "$(xml_val "//gateways/gateway_item[name='WANGW']/gateway" "$xml_file")" = "10.0.0.254" ] \
        && [ "$(xml_val "//gateways/gateway_item[name='WANGW']/monitor" "$xml_file")" = "8.8.8.8" ] \
        && [ "$(xml_val "//gateways/gateway_item[name='WANGW']/weight" "$xml_file")" = "5" ] \
        && [ "$(xml_val "//gateways/gateway_item[name='WANGW']/descr" "$xml_file")" = "Custom WAN GW" ] \
        && [ "$(xml_val "//gateways/gateway_item[name='WANGW']/monitor_disable" "$xml_file")" = "1" ] \
        && [ "$(xml_val "count(//gateways/gateway_item[name='WANGW']/nonlocalgateway)" "$xml_file")" = "1" ] || exit 1

    # Verify pfctx_net_get_default_gw ignores IPv6 Internet6 default route
    fake_ns_dir="$d/nsbin"; mkdir -p "$fake_ns_dir"
    cat > "$fake_ns_dir/netstat" <<'NEOF'
#!/bin/sh
echo "Routing tables"
echo "Internet:"
echo "Destination        Gateway            Flags     Netif"
echo "10.0.0.0/24        link#1             U         vtnet0"
echo "Internet6:"
echo "Destination        Gateway            Flags     Netif"
echo "default            fe80::1%vtnet0     UG        vtnet0"
NEOF
    chmod +x "$fake_ns_dir/netstat"
    gw_v4=$(PATH="$fake_ns_dir:$PATH" sh -c ". '$PFCTX_MODULES_DIR/lock.sh'; . '$PFCTX_MODULES_DIR/net-state.sh'; pfctx_net_get_default_gw")
    [ -z "$gw_v4" ] || exit 1

    # Verify pfctx_net_reconcile_gateway skips when WANGW has <disabled/>
    "$REAL_XMLSTARLET" ed -L -s "//gateways/gateway_item[name='WANGW']" -t elem -n "disabled" -v "" "$xml_file"
    : > "$ROUTE_LOG"
    PATH="$fake_ns_dir:$PATH" ROUTE_LOG="$ROUTE_LOG" sh -c ". '$PFCTX_MODULES_DIR/lock.sh'; . '$PFCTX_MODULES_DIR/net-state.sh'; pfctx_net_reconcile_gateway '$xml_file' '' '' 0" || exit 1
    [ ! -s "$ROUTE_LOG" ]
) && report_case "15" "D-13: сохранение monitor/weight/descr/опций WANGW, фильтрация IPv6 и учёт disabled" "PASS" "wangw_fields_preserved_ipv6_filtered" || report_case "15" "D-13: сохранение monitor/weight/descr/опций WANGW, фильтрация IPv6 и учёт disabled" "FAIL" "d13_gateway_failed"

# Exercise the actual ContextOnly gateway block, not just its shared helper.
(
    d="$TMPDIR_ROOT/g16"; mkdir -p "$d"
    xml_file="$d/config.xml"; backup_xml_file="$d/backup.xml"; LOG="$d/ctx.log"; PID="$d/net.pid"
    : > "$LOG"; echo add > "$PID"
    build_gw_xml "$xml_file" "yes"; cp "$xml_file" "$backup_xml_file"
    reset_gw_env
    export MOCK_IPV6_ONLY=1 ROUTE_LOG="$d/route.log" ACTIVE_GW_FILE="$d/active.gw"
    : > "$ROUTE_LOG"
    WAN_GATEWAY="10.0.0.1"
    . "$REPO_DIR/etc/context.d/modules/lock.sh"
    . "$REPO_DIR/etc/context.d/modules/net-state.sh"
    . "$GW_BLOCK"
    [ "${CONTEXT_ERROR:-NO}" = "NO" ] && ! grep -q '^delete default' "$ROUTE_LOG" \
        && grep -q '^add default 10.0.0.1$' "$ROUTE_LOG"
) && report_case "16" "D-13: блок ContextOnly не удаляет IPv6 default вместо IPv4" "PASS" "ipv6_ignored" || report_case "16" "D-13: блок ContextOnly не удаляет IPv6 default вместо IPv4" "FAIL" "ipv6_misidentified"

# Virtual and cloned interfaces are never taken for physical NICs; real NIC names stay physical.
(
    . "$REPO_DIR/etc/context.d/modules/lock.sh"
    . "$REPO_DIR/etc/context.d/modules/net-state.sh"
    for n in lo0 pflog0 pfsync0 enc0 bridge0 vlan0 vlan0.100 gif0 gre0 lagg0 tap0 tun0 ovpns1 wg0 ipsec1 \
             ng0 ppp0 pppoe0 l2tp0 pptp0 vxlan0 epair0a epair12b stf0 wlan0 ath0_wlan0; do
        pfctx_net_is_virtual_iface "$n" || { echo "not virtual: $n" >&2; exit 1; }
    done
    for n in em0 igb1 vtnet0 re0 ix0 bge0 vmx0 ixl0 mlxen0 hn0 xn0 nge0 stge0 ste0 ep0 vx0 ""; do
        ! pfctx_net_is_virtual_iface "$n" || { echo "virtual: $n" >&2; exit 1; }
    done
) && report_case "17" "Виртуальные и клонируемые интерфейсы (ng, ppp, pppoe, l2tp, pptp, vxlan, epair, stf, *_wlan) не считаются физическими NIC" "PASS" "virtual_iface_list" || report_case "17" "Виртуальные и клонируемые интерфейсы (ng, ppp, pppoe, l2tp, pptp, vxlan, epair, stf, *_wlan) не считаются физическими NIC" "FAIL" "virtual_iface_missed"

# A non-numeric interface index is ignored and never reaches eval.
(
    d="$TMPDIR_ROOT/g18"; mkdir -p "$d"
    . "$REPO_DIR/etc/context.d/modules/lock.sh"
    . "$REPO_DIR/etc/context.d/modules/net-state.sh"
    LOG="$d/ctx.log"; : > "$LOG"
    ETH0_DNS="9.9.9.9"; export ETH0_DNS
    # A valid index still works, and a bad token next to it is skipped, not executed.
    pfctx_dns_collect "0" >/dev/null 2>&1 && [ "$PFCTX_DNS_LIST" = "9.9.9.9" ] || exit 1
    pfctx_dns_collect "0 1;touch $d/pwned;" >/dev/null 2>&1 && [ "$PFCTX_DNS_LIST" = "9.9.9.9" ] || exit 1
    pfctx_dns_collect 'x$(touch '"$d"'/pwned2)' >/dev/null 2>&1 || true
    [ ! -e "$d/pwned" ] && [ ! -e "$d/pwned2" ]
) && report_case "18" "Нечисловой индекс интерфейса не доходит до eval в pfctx_dns_collect" "PASS" "dns_index_numeric_only" || report_case "18" "Нечисловой индекс интерфейса не доходит до eval в pfctx_dns_collect" "FAIL" "dns_index_injection"

echo "SUMMARY: PASS=$PASS_COUNT FAIL=$FAIL_COUNT SKIP=$SKIP_COUNT"
[ "$FAIL_COUNT" -eq 0 ]
