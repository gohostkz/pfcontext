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




REAL_XMLSTARLET=$(resolve_xmlstarlet_binary || true)
if [ -z "$REAL_XMLSTARLET" ]; then
    report_case "0" "Проверка зависимостей (real xmlstarlet)" "SKIP" "xmlstarlet binary not found"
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
export PFCTX_LOGLEVEL_FILE="$TMPDIR_ROOT/loglevel"
export PFCTX_LOG="$TMPDIR_ROOT/ctx.log"
export PFCTX_RESOLV_CONF="$TMPDIR_ROOT/resolv.conf"
export PFCTX_PF_PID_FILE="$TMPDIR_ROOT/pfctlcontext.pid"
export PFCTX_CONFIG_XML="$TMPDIR_ROOT/config.xml"
export PFCTX_BACKUP_DIR="$TMPDIR_ROOT/backup"
export PFCTX_CONTEXT_BIN="$TMPDIR_ROOT/ContextOnly"
export PFCTX_RESIZE_BIN="$TMPDIR_ROOT/ResizeZfs"
export PFCTX_FIRSTBOOT_FLAG="$TMPDIR_ROOT/firstboot"

MOCK_BIN="$TMPDIR_ROOT/bin"
HASH_BIN="$TMPDIR_ROOT/hashbin"
mkdir -p "$MOCK_BIN" "$HASH_BIN" "$TMPDIR_ROOT/backup"

cat > "$MOCK_BIN/xml" <<EOF
#!/bin/sh
# xml (xmlstarlet) wrapper with fault injection; MOCK_REAL_XML=1 disables the faults. The target file is
# the last argument. sel: MOCK_FAIL_XML_SEL_FILE fails, MOCK_XML_SEL_TRUNC_MATCH prints
# MOCK_XML_SEL_TRUNC_OUT (tests/lib_xmlmock.sh). ed: MOCK_FAIL_XML_ED_FILE fails, MOCK_NOOP_XML_ED_FILE
# succeeds without a change.
if [ "\${MOCK_REAL_XML:-}" != "1" ] && [ "\$#" -gt 0 ]; then
    for _xt in "\$@"; do :; done
    case "\$1" in
        sel)
            if [ -n "\${MOCK_FAIL_XML_SEL_FILE:-}" ] && [ "\$_xt" = "\$MOCK_FAIL_XML_SEL_FILE" ]; then
                echo "Simulated xml sel failure" >&2; exit 1
            fi
            if [ -n "\${MOCK_XML_SEL_TRUNC_MATCH:-}" ]; then
                for _xa in "\$@"; do
                    case "\$_xa" in
                        *"\$MOCK_XML_SEL_TRUNC_MATCH"*) . "$SCRIPT_DIR/lib_xmlmock.sh"; xmlmock_trunc_out "\$@"; exit 0 ;;
                    esac
                done
            fi
            ;;
        ed)
            if [ -n "\${MOCK_FAIL_XML_ED_FILE:-}" ] && [ "\$_xt" = "\$MOCK_FAIL_XML_ED_FILE" ]; then
                echo "Simulated xml ed failure" >&2; exit 1
            fi
            if [ -n "\${MOCK_NOOP_XML_ED_FILE:-}" ] && [ "\$_xt" = "\$MOCK_NOOP_XML_ED_FILE" ]; then exit 0; fi
            ;;
    esac
fi
exec "$REAL_XMLSTARLET" "\$@"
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

cat > "$MOCK_BIN/pfctl" <<'EOF'
#!/bin/sh
[ "${1:-}" = "-s" ] && [ "${2:-}" = "info" ] && echo "Status: Enabled"
exit 0
EOF
cat > "$MOCK_BIN/rc.reload_all" <<'EOF'
#!/bin/sh
[ -n "${RELOAD_ALL_LOG:-}" ] && printf '%s\n' "rc.reload_all $*" >> "$RELOAD_ALL_LOG"
exit 0
EOF
chmod +x "$MOCK_BIN/pfctl" "$MOCK_BIN/rc.reload_all"
t_lock_tool_install "$MOCK_BIN" || exit 1
t_hash_tools_install "$HASH_BIN" || exit 1

export REAL_XMLSTARLET_BIN="$REAL_XMLSTARLET"
export PATH="$MOCK_BIN:$HASH_BIN:$T_SYS_PATH"

RELOAD_IFACE_SANDBOX="$TMPDIR_ROOT/reload-iface.sh"
sed -e "s|/etc/rc.reload_all|$MOCK_BIN/rc.reload_all|g" \
    -e "s|/etc/resolv.conf|$TMPDIR_ROOT/resolv.conf|g" \
    -e "s|/var/run/pfctlcontext.pid|$TMPDIR_ROOT/pfctlcontext.pid|g" \
    -e "s|/var/log/context.log|$TMPDIR_ROOT/ctx.log|g" \
    "$RELOAD_IFACE" > "$RELOAD_IFACE_SANDBOX"
RELOAD_IFACE="$RELOAD_IFACE_SANDBOX"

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
    set -- -d "/pfsense/interfaces/*"
    if [ "$with_wan" = "yes" ]; then
        set -- "$@" -s /pfsense/interfaces -t elem -n wan -v "" \
            -s /pfsense/interfaces/wan -t elem -n descr -v WAN -s /pfsense/interfaces/wan -t elem -n if -v vtnet0 \
            -s /pfsense/interfaces/wan -t elem -n ipaddr -v 10.0.0.2 -s /pfsense/interfaces/wan -t elem -n subnet -v 24 \
            -s /pfsense/interfaces/wan -t elem -n blockpriv -v "" -s /pfsense/interfaces/wan -t elem -n blockbogons -v ""
    fi
    "$REAL_XMLSTARLET" ed "$@" -s /pfsense/interfaces -t elem -n lan -v "" \
        -s /pfsense/interfaces/lan -t elem -n descr -v LAN -s /pfsense/interfaces/lan -t elem -n if -v vtnet1 \
        -s /pfsense/interfaces/lan -t elem -n ipaddr -v 192.168.1.1 -s /pfsense/interfaces/lan -t elem -n subnet -v 24 \
        "$FIXTURE_XML" > "$target"
}

reset_gw_env() {
    export MOCK_FAIL_XML_SEL_FILE=""
    export MOCK_XML_SEL_TRUNC_MATCH=""
    export MOCK_XML_SEL_TRUNC_OUT=""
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
    export RELOAD_ALL_LOG=""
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
    export PFCTX_LOG="$LOG" PFCTX_RESOLV_CONF="$d/resolv.conf" PFCTX_PF_PID_FILE="$d/pfctlcontext.pid"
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
    "$REAL_XMLSTARLET" ed -L -s /pfsense -t elem -n gateways -v "" \
        -s /pfsense/gateways -t elem -n gateway_item -v "" -s "/pfsense/gateways/gateway_item[last()]" -t elem -n name -v WANGW -s "/pfsense/gateways/gateway_item[last()]" -t elem -n gateway -v 10.0.0.9 \
        -s /pfsense/gateways -t elem -n gateway_item -v "" -s "/pfsense/gateways/gateway_item[last()]" -t elem -n name -v WANGW -s "/pfsense/gateways/gateway_item[last()]" -t elem -n gateway -v 10.0.0.8 \
        -s /pfsense/gateways -t elem -n gateway_item -v "" -s "/pfsense/gateways/gateway_item[last()]" -t elem -n name -v OTHERGW -s "/pfsense/gateways/gateway_item[last()]" -t elem -n gateway -v 172.16.0.1 \
        -s /pfsense/gateways -t elem -n defaultgw4 -v OLDGW -s /pfsense/gateways -t elem -n defaultgw4 -v WANGW \
        -s /pfsense/interfaces/wan -t elem -n gateway -v OLDGW -s /pfsense/interfaces/wan -t elem -n gateway -v WANGW \
        "$xml_file" || exit 1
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
    "$REAL_XMLSTARLET" ed -L -s /pfsense -t elem -n gateways -v "" -s /pfsense/gateways -t elem -n gateway_item -v "" \
        -s /pfsense/gateways/gateway_item -t elem -n interface -v wan -s /pfsense/gateways/gateway_item -t elem -n gateway -v 10.0.0.1 \
        -s /pfsense/gateways/gateway_item -t elem -n name -v WANGW -s /pfsense/gateways/gateway_item -t elem -n weight -v 5 \
        -s /pfsense/gateways/gateway_item -t elem -n ipprotocol -v inet -s /pfsense/gateways/gateway_item -t elem -n descr -v "Custom WAN GW" \
        -s /pfsense/gateways/gateway_item -t elem -n monitor -v 8.8.8.8 -s /pfsense/gateways/gateway_item -t elem -n monitor_disable -v 1 \
        -s /pfsense/gateways/gateway_item -t elem -n nonlocalgateway -v "" -s /pfsense/gateways -t elem -n defaultgw4 -v WANGW \
        "$xml_file" || exit 1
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

# O1: one helper resolves ETHx_/ETHERNETx_ variables (digits-only index, optional trim), and the gateway
# block loads it on its own when only lock.sh is present.
# Drop every ETH<digits>_*/ETHERNET<digits>_* name, including ones inherited from the environment.
g19_clear_eth() {
    for _g19_v in $(set | sed -n -e 's/^\(ETH[0-9][0-9]*_[A-Za-z0-9_]*\)=.*/\1/p' -e 's/^\(ETHERNET[0-9][0-9]*_[A-Za-z0-9_]*\)=.*/\1/p'); do
        unset "$_g19_v"
    done
}

# Run the gateway block with only lock.sh loaded. Args: $1 - work dir name, $2 - MAC variable, $3 - GATEWAY
# variable, $4 - expected source in the log (ETH0, ETHERNET1, ...).
# shellcheck disable=SC1090,SC2030,SC2031 # sources are resolved at run time, like run_gw_pipeline
g19_standalone_gw() {
    (
        d="$TMPDIR_ROOT/$1"; mkdir -p "$d"
        xml_file="$d/config.xml"; backup_xml_file="$d/backup.xml"; LOG="$d/ctx.log"; PID="$d/net.pid"
        : > "$LOG"; echo add > "$PID"
        build_gw_xml "$xml_file" "yes"
        cp "$xml_file" "$backup_xml_file"
        reset_gw_env
        g19_clear_eth
        export ROUTE_LOG="$d/route.log" ACTIVE_GW_FILE="$d/active.gw" RESTART_COUNT_FILE="$d/r.cnt"
        : > "$ROUTE_LOG"; echo 0 > "$RESTART_COUNT_FILE"
        eval "export $2=52:54:00:AA:BB:01 $3=10.0.10.1"
        tail_rc=0
        . "$REPO_DIR/etc/context.d/modules/lock.sh"
        ! command -v pfctx_ctx_get >/dev/null 2>&1 || exit 1
        . "$GW_BLOCK"
        command -v pfctx_ctx_get >/dev/null 2>&1 || exit 1
        . "$PFCTL_MOD"
        . "$SYNC_CONF"
        . "$RELOAD_IFACE"
        ( . "$TAIL_BLOCK" ) || tail_rc=$?
        [ "$tail_rc" -eq 0 ] && [ "$(cat "$ACTIVE_GW_FILE")" = "10.0.10.1" ] \
            && grep -q "Detected WAN_GATEWAY=10.0.10.1 from $4\$" "$LOG"
    )
}

(
    d="$TMPDIR_ROOT/g19"; mkdir -p "$d"
    . "$REPO_DIR/etc/context.d/modules/lock.sh"
    ! command -v pfctx_ctx_get >/dev/null 2>&1 || exit 1
    . "$REPO_DIR/etc/context.d/modules/net-state.sh"
    g19_clear_eth
    ETH0_DNS="  "; ETHERNET0_DNS=" 1.1.1.1 "; ETH1_MAC="aa"; ETHERNET1_MAC="bb"; ETHERNET2_MAC="cc"
    export ETH0_DNS ETHERNET0_DNS ETH1_MAC ETHERNET1_MAC ETHERNET2_MAC
    pfctx_ctx_get 0 DNS trim && [ "$PFCTX_CTX_VAL" = "1.1.1.1" ] && [ "$PFCTX_CTX_SRC" = "ETHERNET" ] || exit 1
    pfctx_ctx_get 0 DNS && [ "$PFCTX_CTX_VAL" = "  " ] && [ "$PFCTX_CTX_SRC" = "ETH" ] || exit 1
    pfctx_ctx_get 1 MAC && [ "$PFCTX_CTX_VAL" = "aa" ] && [ "$PFCTX_CTX_SRC" = "ETH" ] || exit 1
    pfctx_ctx_get 2 MAC && [ "$PFCTX_CTX_VAL" = "cc" ] && [ "$PFCTX_CTX_SRC" = "ETHERNET" ] || exit 1
    pfctx_ctx_get 3 MAC && [ -z "$PFCTX_CTX_VAL" ] && [ "$PFCTX_CTX_SRC" = "ETHERNET" ] || exit 1
    # Invalid index/suffix must reset BOTH PFCTX_CTX_VAL and PFCTX_CTX_SRC after a successful call
    # and must never execute ; or $() payloads in eval.
    pfctx_ctx_get 1 MAC && [ "$PFCTX_CTX_VAL" = "aa" ] && [ "$PFCTX_CTX_SRC" = "ETH" ] || exit 1
    pfctx_ctx_get "1;touch $d/pwned" MAC && [ -z "$PFCTX_CTX_VAL" ] && [ -z "$PFCTX_CTX_SRC" ] || exit 1
    pfctx_ctx_get 1 MAC && [ "$PFCTX_CTX_VAL" = "aa" ] && [ "$PFCTX_CTX_SRC" = "ETH" ] || exit 1
    # shellcheck disable=SC2016 # Literal $() payload must not be expanded before reaching pfctx_ctx_get
    pfctx_ctx_get '1$(touch '"$d"'/pwned3)' MAC && [ -z "$PFCTX_CTX_VAL" ] && [ -z "$PFCTX_CTX_SRC" ] || exit 1
    pfctx_ctx_get 1 MAC && [ "$PFCTX_CTX_VAL" = "aa" ] && [ "$PFCTX_CTX_SRC" = "ETH" ] || exit 1
    pfctx_ctx_get 1 'MAC;touch '"$d"'/pwned2' && [ -z "$PFCTX_CTX_VAL" ] && [ -z "$PFCTX_CTX_SRC" ] || exit 1
    pfctx_ctx_get 1 MAC && [ "$PFCTX_CTX_VAL" = "aa" ] && [ "$PFCTX_CTX_SRC" = "ETH" ] || exit 1
    # shellcheck disable=SC2016 # Literal $() payload must not be expanded before reaching pfctx_ctx_get
    pfctx_ctx_get 1 'MAC$(touch '"$d"'/pwned4)' && [ -z "$PFCTX_CTX_VAL" ] && [ -z "$PFCTX_CTX_SRC" ] || exit 1
    pfctx_ctx_get 1 MAC && [ "$PFCTX_CTX_VAL" = "aa" ] && [ "$PFCTX_CTX_SRC" = "ETH" ] || exit 1
    pfctx_ctx_get "" MAC && [ -z "$PFCTX_CTX_VAL" ] && [ -z "$PFCTX_CTX_SRC" ] || exit 1
    pfctx_ctx_get 1 MAC && [ "$PFCTX_CTX_VAL" = "aa" ] && [ "$PFCTX_CTX_SRC" = "ETH" ] || exit 1
    pfctx_ctx_get 1 "" && [ -z "$PFCTX_CTX_VAL" ] && [ -z "$PFCTX_CTX_SRC" ] || exit 1
    [ ! -e "$d/pwned" ] && [ ! -e "$d/pwned2" ] && [ ! -e "$d/pwned3" ] && [ ! -e "$d/pwned4" ] || exit 1
) \
    && g19_standalone_gw g19b ETHERNET1_MAC ETHERNET1_GATEWAY ETHERNET1 \
    && g19_standalone_gw g19c ETH0_MAC ETHERNET0_GATEWAY ETH0 \
    && report_case "19" "O1: pfctx_ctx_get (цифровой индекс, trim) и автономный блок шлюза: источник в логе берётся по MAC" "PASS" "ctx_get_and_standalone_gw" \
    || report_case "19" "O1: pfctx_ctx_get (цифровой индекс, trim) и автономный блок шлюза: источник в логе берётся по MAC" "FAIL" "ctx_get_or_standalone_gw_failed"

# Standalone GW_BLOCK loader must reject a net-state.sh that defines pfctx_net_valid_ipv4 without pfctx_ctx_get.
(
    d="$TMPDIR_ROOT/g20"; mkdir -p "$d/mods"
    xml_file="$d/config.xml"; backup_xml_file="$d/backup.xml"; LOG="$d/ctx.log"; PID="$d/net.pid"
    : > "$LOG"; echo add > "$PID"
    build_gw_xml "$xml_file" "yes"
    cp "$xml_file" "$backup_xml_file"
    reset_gw_env
    g19_clear_eth
    # shellcheck disable=SC2030,SC2031 # Exports are intentionally scoped to this isolated test subshell
    export ROUTE_LOG="$d/route.log" ACTIVE_GW_FILE="$d/active.gw" RESTART_COUNT_FILE="$d/r.cnt"
    : > "$ROUTE_LOG"; echo 0 > "$RESTART_COUNT_FILE"
    # shellcheck disable=SC2030,SC2031 # Exports are intentionally scoped to this isolated test subshell
    export ETH0_MAC="52:54:00:AA:BB:01" ETH0_GATEWAY="10.0.10.1"
    cp "$REPO_DIR/etc/context.d/modules/lock.sh" "$d/mods/lock.sh"
    cat > "$d/mods/net-state.sh" <<'EOF'
# Stub older net-state.sh lacking pfctx_ctx_get.
pfctx_net_valid_ipv4() { return 0; }
EOF
    export PFCTX_MODULES_DIR="$d/mods"
    cd "$d" || exit 1
    # (a) Neither helper loaded yet; loader sources stub net-state.sh and must refuse it.
    # shellcheck source=/dev/null
    . "$d/mods/lock.sh"
    ! command -v pfctx_ctx_get >/dev/null 2>&1 || exit 1
    rc_a=0
    # shellcheck source=/dev/null
    ( . "$GW_BLOCK" ) 2>"$d/err_a" || rc_a=$?
    [ "$rc_a" -eq 1 ] && grep -q 'pfctx_ctx_get' "$d/err_a" && ! grep -q 'Found WAN interface' "$LOG" && [ ! -s "$ROUTE_LOG" ] || exit 1
    # (b) pfctx_net_valid_ipv4 already present in shell without pfctx_ctx_get; loader must still refuse.
    # shellcheck disable=SC2329 # Checked via command -v inside sourced GW_BLOCK
    pfctx_net_valid_ipv4() { return 0; }
    rc_b=0
    # shellcheck source=/dev/null
    ( . "$GW_BLOCK" ) 2>"$d/err_b" || rc_b=$?
    [ "$rc_b" -eq 1 ] && grep -q 'pfctx_ctx_get' "$d/err_b" && ! grep -q 'Found WAN interface' "$LOG" && [ ! -s "$ROUTE_LOG" ] || exit 1
    # (c) net-state.sh with all helpers but without the PFCTX_FS delimiter (stale module) must be refused too.
    cat > "$d/mods/net-state.sh" <<'EOF'
# Stub net-state.sh with helpers but no PFCTX_FS.
pfctx_net_valid_ipv4() { return 0; }
pfctx_ctx_get() { PFCTX_CTX_VAL=""; PFCTX_CTX_SRC=""; return 0; }
pfctx_ctx_eth_indices() { return 0; }
EOF
    # shellcheck disable=SC2329 # Checked via command -v inside sourced GW_BLOCK
    pfctx_ctx_get() { PFCTX_CTX_VAL=""; PFCTX_CTX_SRC=""; return 0; }
    # shellcheck disable=SC2329 # Checked via command -v inside sourced GW_BLOCK
    pfctx_ctx_eth_indices() { return 0; }
    [ -z "${PFCTX_FS:-}" ] || exit 1
    rc_c=0
    # shellcheck source=/dev/null
    ( . "$GW_BLOCK" ) 2>"$d/err_c" || rc_c=$?
    [ "$rc_c" -eq 1 ] && grep -q 'PFCTX_FS' "$d/err_c" && ! grep -q 'Found WAN interface' "$LOG" && [ ! -s "$ROUTE_LOG" ]
) && report_case "20" "O1: автономный загрузчик GW_BLOCK отклоняет net-state.sh без pfctx_ctx_get" "PASS" "loader_requires_ctx_get" || report_case "20" "O1: автономный загрузчик GW_BLOCK отклоняет net-state.sh без pfctx_ctx_get" "FAIL" "stale_net_state_accepted"

# O2 TDD (H2): in-place update of existing WANGW preserves custom weight/descr, deduplicates child tags,
# cleans stale WANGW ref on lan, stays idempotent on rerun, and fails closed on MOCK_NOOP_XML_ED_FILE.
(
    d="$TMPDIR_ROOT/g21a"; mkdir -p "$d"
    xml_file="$d/config.xml"; backup_xml_file="$d/backup.xml"; LOG="$d/ctx.log"; PID="$d/net.pid"
    : > "$LOG"; echo add > "$PID"
    build_gw_xml "$xml_file" "yes"
    # Seed existing WANGW with custom weight=5, custom descr, duplicate ipprotocol, missing defaultgw4, and stale lan/gateway=WANGW.
    MOCK_REAL_XML=1 "$MOCK_BIN/xml" ed -L \
        -s "//pfsense" -t elem -n "gateways" -v "" \
        -s "//gateways" -t elem -n "gateway_item" -v "" \
        -s "//gateways/gateway_item[last()]" -t elem -n "interface" -v "wan" \
        -s "//gateways/gateway_item[last()]" -t elem -n "gateway" -v "10.0.10.1" \
        -s "//gateways/gateway_item[last()]" -t elem -n "name" -v "WANGW" \
        -s "//gateways/gateway_item[last()]" -t elem -n "weight" -v "5" \
        -s "//gateways/gateway_item[last()]" -t elem -n "ipprotocol" -v "inet6" \
        -s "//gateways/gateway_item[last()]" -t elem -n "ipprotocol" -v "inet" \
        -s "//gateways/gateway_item[last()]" -t elem -n "descr" -v "Custom Upstream GW" \
        -s "//gateways" -t elem -n "defaultgw4" -v "WANGW" \
        -s "//interfaces/wan" -t elem -n "gateway" -v "WANGW" \
        -s "//interfaces/lan" -t elem -n "gateway" -v "WANGW" \
        "$xml_file" || exit 1
    cp "$xml_file" "$backup_xml_file"
    reset_gw_env
    # shellcheck disable=SC2030,SC2031 # Exports are intentionally scoped to this isolated test subshell
    export ROUTE_LOG="$d/route.log" ACTIVE_GW_FILE="$d/active.gw" RESTART_COUNT_FILE="$d/r.cnt"
    : > "$ROUTE_LOG"; echo 0 > "$RESTART_COUNT_FILE"
    WAN_GATEWAY="10.0.20.1"
    run_gw_pipeline
    [ "$tail_rc" -eq 0 ] \
        && [ "$(xml_val "//gateways/gateway_item[name='WANGW']/gateway" "$xml_file")" = "10.0.20.1" ] \
        && [ "$(xml_val "count(//gateways/gateway_item[name='WANGW']/ipprotocol)" "$xml_file")" -eq 1 ] \
        && [ "$(xml_val "//gateways/gateway_item[name='WANGW']/ipprotocol" "$xml_file")" = "inet" ] \
        && [ "$(xml_val "count(//gateways/gateway_item[name='WANGW']/defaultgw4)" "$xml_file")" -eq 1 ] \
        && [ "$(xml_val "//gateways/gateway_item[name='WANGW']/defaultgw4" "$xml_file")" = "yes" ] \
        && [ "$(xml_val "//gateways/gateway_item[name='WANGW']/weight" "$xml_file")" = "5" ] \
        && [ "$(xml_val "//gateways/gateway_item[name='WANGW']/descr" "$xml_file")" = "Custom Upstream GW" ] \
        && [ "$(xml_val "count(//interfaces/lan/gateway)" "$xml_file")" -eq 0 ] \
        && [ "$(xml_val "//gateways/defaultgw4" "$xml_file")" = "WANGW" ] \
        && [ "$(xml_val "//interfaces/wan/gateway" "$xml_file")" = "WANGW" ] || exit 1
    # Idempotent rerun must keep XML unchanged and perform 0 restarts.
    cp "$xml_file" "$backup_xml_file"
    : > "$LOG"
    reset_gw_env
    # shellcheck disable=SC2030,SC2031 # Exports are intentionally scoped to this isolated test subshell
    export ROUTE_LOG="$d/route.log" ACTIVE_GW_FILE="$d/active.gw" RESTART_COUNT_FILE="$d/r.cnt"
    : > "$ROUTE_LOG"; echo 0 > "$RESTART_COUNT_FILE"
    WAN_GATEWAY="10.0.20.1"
    run_gw_pipeline
    [ "$tail_rc" -eq 0 ] && [ "$(cat "$RESTART_COUNT_FILE")" -eq 0 ] \
        && grep -q "already matches 10.0.20.1" "$LOG" || exit 1

    # (b) MOCK_NOOP_XML_ED_FILE on existing WANGW update must be caught by batched post-verify.
    d="$TMPDIR_ROOT/g21b"; mkdir -p "$d"
    xml_file="$d/config.xml"; backup_xml_file="$d/backup.xml"; LOG="$d/ctx.log"; PID="$d/net.pid"
    : > "$LOG"; echo add > "$PID"
    build_gw_xml "$xml_file" "yes"
    MOCK_REAL_XML=1 "$MOCK_BIN/xml" ed -L \
        -s "//pfsense" -t elem -n "gateways" -v "" \
        -s "//gateways" -t elem -n "gateway_item" -v "" \
        -s "//gateways/gateway_item[last()]" -t elem -n "interface" -v "wan" \
        -s "//gateways/gateway_item[last()]" -t elem -n "gateway" -v "10.0.10.1" \
        -s "//gateways/gateway_item[last()]" -t elem -n "name" -v "WANGW" \
        -s "//gateways/gateway_item[last()]" -t elem -n "weight" -v "1" \
        -s "//gateways/gateway_item[last()]" -t elem -n "ipprotocol" -v "inet" \
        -s "//gateways/gateway_item[last()]" -t elem -n "descr" -v "Default IPv4 Gateway" \
        -s "//gateways/gateway_item[last()]" -t elem -n "defaultgw4" -v "yes" \
        -s "//gateways" -t elem -n "defaultgw4" -v "WANGW" \
        -s "//interfaces/wan" -t elem -n "gateway" -v "WANGW" \
        "$xml_file" || exit 1
    cp "$xml_file" "$backup_xml_file"
    reset_gw_env
    # shellcheck disable=SC2030,SC2031 # Exports are intentionally scoped to this isolated test subshell
    export ROUTE_LOG="$d/route.log" ACTIVE_GW_FILE="$d/active.gw" RESTART_COUNT_FILE="$d/r.cnt" MOCK_NOOP_XML_ED_FILE="$backup_xml_file"
    : > "$ROUTE_LOG"; echo 0 > "$RESTART_COUNT_FILE"
    WAN_GATEWAY="10.0.20.1"
    run_gw_pipeline
    [ "$tail_rc" -eq 1 ] && [ "${XML_SYNC_FAILED}" = "YES" ] && [ "${CONTEXT_ERROR}" = "YES" ] \
        && [ "$(cat "$RESTART_COUNT_FILE")" -eq 0 ] \
        && [ "$(xml_val "//gateways/gateway_item[name='WANGW']/gateway" "$xml_file")" = "10.0.10.1" ] \
        && grep -q "post-write verification failed for gateway WANGW" "$LOG" || exit 1

    # (c) Truncated H2 xml sel output with only 11 counts + FS END (missing 5 value fields) must fail closed.
    d="$TMPDIR_ROOT/g21c"; mkdir -p "$d"
    xml_file="$d/config.xml"; backup_xml_file="$d/backup.xml"; LOG="$d/ctx.log"; PID="$d/net.pid"
    : > "$LOG"; echo add > "$PID"
    build_gw_xml "$xml_file" "yes"
    MOCK_REAL_XML=1 "$MOCK_BIN/xml" ed -L \
        -s "//pfsense" -t elem -n "gateways" -v "" \
        -s "//gateways" -t elem -n "gateway_item" -v "" \
        -s "//gateways/gateway_item[last()]" -t elem -n "interface" -v "wan" \
        -s "//gateways/gateway_item[last()]" -t elem -n "gateway" -v "10.0.10.1" \
        -s "//gateways/gateway_item[last()]" -t elem -n "name" -v "WANGW" \
        -s "//gateways/gateway_item[last()]" -t elem -n "weight" -v "1" \
        -s "//gateways/gateway_item[last()]" -t elem -n "ipprotocol" -v "inet" \
        -s "//gateways/gateway_item[last()]" -t elem -n "descr" -v "Default IPv4 Gateway" \
        -s "//gateways/gateway_item[last()]" -t elem -n "defaultgw4" -v "yes" \
        -s "//gateways" -t elem -n "defaultgw4" -v "WANGW" \
        -s "//interfaces/wan" -t elem -n "gateway" -v "WANGW" \
        "$xml_file" || exit 1
    cp "$xml_file" "$backup_xml_file"
    reset_gw_env
    # shellcheck disable=SC2030,SC2031 # Exports are intentionally scoped to this isolated test subshell
    export ROUTE_LOG="$d/route.log" ACTIVE_GW_FILE="$d/active.gw" RESTART_COUNT_FILE="$d/r.cnt"
    # shellcheck disable=SC2030,SC2031 # Exports are intentionally scoped to this isolated test subshell
    export MOCK_XML_SEL_TRUNC_MATCH="count(//pfsense/gateways)"
    # shellcheck disable=SC2030,SC2031 # Exports are intentionally scoped to this isolated test subshell
    export MOCK_XML_SEL_TRUNC_OUT="1{FS}1{FS}1{FS}1{FS}0{FS}1{FS}1{FS}1{FS}1{FS}1{FS}1{FS}END"
    : > "$ROUTE_LOG"; echo 0 > "$RESTART_COUNT_FILE"
    WAN_GATEWAY="10.0.20.1"
    run_gw_pipeline
    [ "$tail_rc" -eq 1 ] && [ "${XML_SYNC_FAILED}" = "YES" ] && [ "${CONTEXT_ERROR}" = "YES" ] \
        && [ "$(cat "$RESTART_COUNT_FILE")" -eq 0 ] \
        && [ "$(xml_val "//gateways/gateway_item[name='WANGW']/gateway" "$xml_file")" = "10.0.10.1" ] \
        && grep -q "failed reading gateway counts" "$LOG" || exit 1

    # (d) Former delimiter text in <gateway> ("10.0.10.1@PFCTX_F") is ordinary text now: no field shift,
    # value differs from WAN_GATEWAY and is replaced in place.
    d="$TMPDIR_ROOT/g21d"; mkdir -p "$d"
    xml_file="$d/config.xml"; backup_xml_file="$d/backup.xml"; LOG="$d/ctx.log"; PID="$d/net.pid"
    : > "$LOG"; echo add > "$PID"
    build_gw_xml "$xml_file" "yes"
    MOCK_REAL_XML=1 "$MOCK_BIN/xml" ed -L \
        -s "//pfsense" -t elem -n "gateways" -v "" \
        -s "//gateways" -t elem -n "gateway_item" -v "" \
        -s "//gateways/gateway_item[last()]" -t elem -n "interface" -v "wan" \
        -s "//gateways/gateway_item[last()]" -t elem -n "gateway" -v "10.0.10.1@PFCTX_F" \
        -s "//gateways/gateway_item[last()]" -t elem -n "name" -v "WANGW" \
        -s "//gateways/gateway_item[last()]" -t elem -n "weight" -v "1" \
        -s "//gateways/gateway_item[last()]" -t elem -n "ipprotocol" -v "inet" \
        -s "//gateways/gateway_item[last()]" -t elem -n "descr" -v "Default IPv4 Gateway" \
        -s "//gateways/gateway_item[last()]" -t elem -n "defaultgw4" -v "yes" \
        -s "//gateways" -t elem -n "defaultgw4" -v "WANGW" \
        -s "//interfaces/wan" -t elem -n "gateway" -v "WANGW" \
        "$xml_file" || exit 1
    cp "$xml_file" "$backup_xml_file"
    reset_gw_env
    # shellcheck disable=SC2030,SC2031 # Exports are intentionally scoped to this isolated test subshell
    export ROUTE_LOG="$d/route.log" ACTIVE_GW_FILE="$d/active.gw" RESTART_COUNT_FILE="$d/r.cnt"
    : > "$ROUTE_LOG"; echo 0 > "$RESTART_COUNT_FILE"
    WAN_GATEWAY="10.0.20.1"
    run_gw_pipeline
    [ "$tail_rc" -eq 0 ] \
        && [ "$(xml_val "//gateways/gateway_item[name='WANGW']/gateway" "$xml_file")" = "10.0.20.1" ] \
        && [ "$(xml_val "count(//gateways/gateway_item[name='WANGW'])" "$xml_file")" -eq 1 ] \
        && [ "$(xml_val "//gateways/defaultgw4" "$xml_file")" = "WANGW" ]
) && report_case "21" "O2 (H2): пакетное обновление существующего WANGW сохраняет weight/descr, дедуплицирует теги и ловит no-op в post-verify" "PASS" "wangw_batch_update_and_postverify_ok" || report_case "21" "O2 (H2): пакетное обновление существующего WANGW сохраняет weight/descr, дедуплицирует теги и ловит no-op в post-verify" "FAIL" "wangw_batch_update_failed"

# SSOT pfctx_ctx_eth_indices in net-state.sh: no duplicate fallback in standalone GW_BLOCK,
# fail-closed when net-state.sh lacks pfctx_ctx_eth_indices, and GW_BLOCK delegates to it.
(
    d="$TMPDIR_ROOT/g22"; mkdir -p "$d/mods"
    xml_file="$d/config.xml"; backup_xml_file="$d/backup.xml"; LOG="$d/ctx.log"; PID="$d/net.pid"
    : > "$LOG"; echo add > "$PID"
    build_gw_xml "$xml_file" "yes"
    cp "$xml_file" "$backup_xml_file"
    reset_gw_env
    g19_clear_eth
    # shellcheck disable=SC2030,SC2031 # Exports are intentionally scoped to this isolated test subshell
    export ROUTE_LOG="$d/route.log" ACTIVE_GW_FILE="$d/active.gw" RESTART_COUNT_FILE="$d/r.cnt"
    : > "$ROUTE_LOG"; echo 0 > "$RESTART_COUNT_FILE"
    # (a) net-state.sh alone provides pfctx_ctx_eth_indices (numeric sort, dedup, rejects non-ETHx names).
    # shellcheck source=/dev/null
    . "$REPO_DIR/etc/context.d/modules/lock.sh"
    # shellcheck source=/dev/null
    . "$REPO_DIR/etc/context.d/modules/net-state.sh"
    command -v pfctx_ctx_eth_indices >/dev/null 2>&1 || exit 1
    # shellcheck disable=SC2034 # Read dynamically via set inside pfctx_ctx_eth_indices
    ETH10_MAC="aa" ETHERNET2_IP="1.2.3.4" ETH2_GATEWAY="1.2.3.1" ETH0_MAC="bb" ETHbad_MAC="cc" FOO_ETH1_MAC="dd"
    _g22_got=$(pfctx_ctx_eth_indices | tr '\n' ' ')
    [ "$_g22_got" = "0 2 10 " ] || exit 1
    # (b) Standalone GW_BLOCK refuses a stub net-state.sh that has valid_ipv4/ctx_get/PFCTX_FS but lacks pfctx_ctx_eth_indices.
    cp "$REPO_DIR/etc/context.d/modules/lock.sh" "$d/mods/lock.sh"
    cat > "$d/mods/net-state.sh" <<'EOF'
pfctx_net_valid_ipv4() { return 0; }
pfctx_ctx_get() { PFCTX_CTX_VAL=""; PFCTX_CTX_SRC=""; return 0; }
PFCTX_FS=$(printf '\037')
EOF
    (
        unset -f pfctx_net_valid_ipv4 pfctx_ctx_get pfctx_ctx_eth_indices 2>/dev/null || true
        unset PFCTX_FS
        # shellcheck disable=SC2030,SC2031 # Exports are intentionally scoped to this isolated test subshell
        export PFCTX_MODULES_DIR="$d/mods"
        # shellcheck disable=SC2030,SC2031 # Exports are intentionally scoped to this isolated test subshell
        export ETH0_MAC="52:54:00:AA:BB:01" ETH0_GATEWAY="10.0.10.1"
        cd "$d" || exit 1
        rc_b=0
        # shellcheck source=/dev/null
        ( . "$GW_BLOCK" ) 2>"$d/err_b" || rc_b=$?
        [ "$rc_b" -eq 1 ] && grep -q 'pfctx_ctx_eth_indices' "$d/err_b" \
            && ! grep -q 'Found WAN interface' "$LOG" && [ ! -s "$ROUTE_LOG" ]
    ) || exit 1
    # (c) Standalone GW_BLOCK delegates index discovery to pfctx_ctx_eth_indices (no inline fallback copy).
    (
        g19_clear_eth
        # shellcheck disable=SC2030,SC2031 # Exports are intentionally scoped to this isolated test subshell
        export ETH0_MAC="52:54:00:AA:BB:01" ETH0_GATEWAY="10.0.10.1"
        # shellcheck disable=SC2030,SC2031 # Exports are intentionally scoped to this isolated test subshell
        export ETH7_MAC="52:54:00:AA:BB:01" ETH7_GATEWAY="10.0.70.1"
        # shellcheck disable=SC2329 # Invoked by sourced GW_BLOCK to prove delegation to pfctx_ctx_eth_indices
        pfctx_ctx_eth_indices() { printf '7\n'; }
        : > "$LOG"; : > "$ROUTE_LOG"; echo 0 > "$RESTART_COUNT_FILE"
        # shellcheck source=/dev/null
        . "$GW_BLOCK"
        grep -q 'Detected WAN_GATEWAY=10.0.70.1 from ETH7' "$LOG"
    )
) && report_case "22" "SSOT pfctx_ctx_eth_indices в net-state.sh: единый источник без дубля в GW_BLOCK и fail-closed загрузчика" "PASS" "ssot_eth_indices_ok" || report_case "22" "SSOT pfctx_ctx_eth_indices в net-state.sh: единый источник без дубля в GW_BLOCK и fail-closed загрузчика" "FAIL" "ssot_eth_indices_failed"

# 23: Successful RC_RELOAD_ALL=YES reaches reload-iface.sh and invokes the sandbox rc.reload_all mock (never host /etc/rc.reload_all)
(
    d="$TMPDIR_ROOT/g23"; mkdir -p "$d"
    xml_file="$d/config.xml"; backup_xml_file="$d/backup.xml"; LOG="$d/ctx.log"; PID="$d/net.pid"
    : > "$LOG"; echo add > "$PID"
    build_gw_xml "$xml_file" "yes"
    cp "$xml_file" "$backup_xml_file"
    reset_gw_env
    export ROUTE_LOG="$d/route.log" ACTIVE_GW_FILE="$d/active.gw" RESTART_COUNT_FILE="$d/r.cnt" RELOAD_ALL_LOG="$d/reload_all.log"
    : > "$ROUTE_LOG"; : > "$RELOAD_ALL_LOG"; echo 0 > "$RESTART_COUNT_FILE"
    WAN_GATEWAY="10.0.0.1"
    RC_RELOAD_ALL="YES"
    export RC_RELOAD_ALL
    run_gw_pipeline
    [ "$tail_rc" -eq 0 ] \
        && grep -Fxq 'rc.reload_all start' "$RELOAD_ALL_LOG" \
        && [ "$(cat "$RESTART_COUNT_FILE")" -eq 1 ]
) && report_case "23" "Успешный RC_RELOAD_ALL=YES доходит до reload-iface и вызывает мок rc.reload_all" "PASS" "rc_reload_all_mock_called" || report_case "23" "Успешный RC_RELOAD_ALL=YES доходит до reload-iface и вызывает мок rc.reload_all" "FAIL" "rc_reload_all_mock_missed"

echo "SUMMARY: PASS=$PASS_COUNT FAIL=$FAIL_COUNT SKIP=$SKIP_COUNT"
[ "$FAIL_COUNT" -eq 0 ]
