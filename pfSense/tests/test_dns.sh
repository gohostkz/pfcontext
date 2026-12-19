#!/bin/sh
# Stage 7.0 + 7.0.1 (0.4.17 -> 0.4.18): DNS contextualization (ETHx_DNS / ETHERNETx_DNS
# priority, validation, IPv4/IPv6 deduplication, server count cap, empty values),
# config.xml / resolv.conf consistency with pfSense (DHCP override, Unbound resolver/
# forwarding, dnsmasq + no_system_dns, dnslocalhost), preservation of third-party
# DNS XML settings, zero redundant writes/restarts, XML/reload failure recovery,
# write-ahead PFCTX_DNS_PENDING_FILE lifecycle (write errors, SIGKILL, retry, SAVED/
# UNCHANGED/NOT_SAVED, RC_RELOAD_ALL, no || true suppression), PHP dependency &
# strict pfSense API return-code/service-state checks, and post-reload verification
# (31 cases).
set -u

SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
# shellcheck source=tests/lib_common.sh
. "$SCRIPT_DIR/lib_common.sh"
REPO_DIR=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
SRC_DIR="${PFCTX_SRC_DIR:-$REPO_DIR}"

CONTEXT_ONLY="$SRC_DIR/etc/context.d/ContextOnly"
FIXTURE_XML="$SCRIPT_DIR/fixtures/config.xml"

PASS_COUNT=0
FAIL_COUNT=0
SKIP_COUNT=0



PHP_REAL=$(first_executable "${PHP_BINARY:-php}" php php8.3 /opt/pf/php-tools/extracted/usr/bin/php8.3 || true)
REAL_XMLSTARLET=$(first_executable "${XMLSTARLET_BINARY:-xmlstarlet}" xmlstarlet xml /opt/pf/php-tools/extracted/usr/bin/xmlstarlet || true)
REAL_MD5SUM=$(first_executable md5sum || true)

if [ "${REQUIRE_REAL_XMLSTARLET:-0}" = "1" ] && [ -z "$REAL_XMLSTARLET" ]; then
    report_case "0" "Проверка зависимостей (real xmlstarlet)" "SKIP" "xmlstarlet binary not found (REQUIRE_REAL_XMLSTARLET=1)"
    echo "SUMMARY: PASS=$PASS_COUNT FAIL=$FAIL_COUNT SKIP=$SKIP_COUNT"
    exit 0
fi

if [ -z "$PHP_REAL" ] || [ -z "$REAL_XMLSTARLET" ] || [ -z "$T_LOCK_BIN" ] || [ -z "$REAL_MD5SUM" ]; then
    report_case "0" "Проверка зависимостей (php, xmlstarlet, lockf|flock, md5sum)" "SKIP" "dependency_missing"
    echo "SUMMARY: PASS=$PASS_COUNT FAIL=$FAIL_COUNT SKIP=$SKIP_COUNT"
    exit 0
fi

for req in "$CONTEXT_ONLY" "$FIXTURE_XML" "$SRC_DIR/etc/context.d/modules/net-state.sh" \
           "$SRC_DIR/etc/context.d/modules/sync-conf.sh" "$SRC_DIR/etc/context.d/modules/reload-iface.sh"; do
    if [ ! -f "$req" ]; then
        report_case "0" "Проверка файлов проекта ($req)" "FAIL" "missing_required_file"
        echo "SUMMARY: PASS=$PASS_COUNT FAIL=$FAIL_COUNT SKIP=$SKIP_COUNT"
        exit 1
    fi
done

TMPDIR_ROOT=$(umask 077 && mktemp -d "${TMPDIR:-/tmp}/pfctx_dns.XXXXXX")
trap 'rm -rf "$TMPDIR_ROOT"' EXIT
export PFCTX_LOGLEVEL_FILE="$TMPDIR_ROOT/loglevel"

MOCK_BIN="$TMPDIR_ROOT/bin"
INC_DIR="$TMPDIR_ROOT/inc"
mkdir -p "$MOCK_BIN" "$INC_DIR"

REAL_MV=$(command -v mv)
REAL_RM=$(resolve_system_rm)
REAL_MKTEMP=$(command -v mktemp)
REAL_SED=$(command -v sed)
REAL_UNAME=$(command -v uname)

# ---- Real XML-backed pfSense include stubs for reload-iface.sh DNS reload ----
cat > "$INC_DIR/config.inc" <<'EOF'
<?php
$g = [];
function _pfctx_xml_xpath($path_str) {
    $parts = array_values(array_filter(explode('/', trim((string)$path_str, '/')), 'strlen'));
    return '//' . implode('/', $parts);
}
function config_path_enabled($path, $enable_key = "enable", $default = false) {
    $xml_file = getenv('MOCK_XML_FILE');
    if (!$xml_file || !is_readable($xml_file)) { return $default; }
    $xp = _pfctx_xml_xpath($path . '/' . $enable_key);
    $cnt = trim((string)shell_exec('xml sel -t -v ' . escapeshellarg("count($xp)") . ' ' . escapeshellarg($xml_file) . ' 2>/dev/null'));
    return ((int)$cnt) > 0;
}
function config_get_path($path, $default = null) {
    $xml_file = getenv('MOCK_XML_FILE');
    if (!$xml_file || !is_readable($xml_file)) { return $default; }
    $xp = _pfctx_xml_xpath($path);
    $cnt = trim((string)shell_exec('xml sel -t -v ' . escapeshellarg("count($xp)") . ' ' . escapeshellarg($xml_file) . ' 2>/dev/null'));
    if (((int)$cnt) <= 0) { return $default; }
    $val = shell_exec('xml sel -t -v ' . escapeshellarg($xp) . ' ' . escapeshellarg($xml_file) . ' 2>/dev/null');
    return $val === null ? $default : rtrim((string)$val, "\r\n");
}
EOF

cat > "$INC_DIR/interfaces.inc" <<'EOF'
<?php
function get_interface_addresses_all($if) { return ['127.0.0.1', '::1']; }
function get_real_interface($if) { return $if; }
function does_interface_exist($if) { return true; }
function get_interface_ip($if) { return '127.0.0.1'; }
EOF

cat > "$INC_DIR/gwlb.inc" <<'EOF'
<?php
function lookup_gateway_ip_by_name($gwname) { return ''; }
EOF

cat > "$INC_DIR/system.inc" <<'EOF'
<?php
function system_resolvconf_generate($dynupdate = false) {
    if (!function_exists('get_interface_addresses_all') || !function_exists('lookup_gateway_ip_by_name')) {
        fwrite(STDERR, "FATAL: missing interfaces.inc/gwlb.inc dependency for system_resolvconf_generate\n");
        exit(255);
    }
    $logf = getenv('DNS_RELOAD_LOG');
    if ($logf) {
        file_put_contents($logf, "system_resolvconf_generate(" . ($dynupdate ? "true" : "false") . ")\n", FILE_APPEND);
    }
    if (getenv('MOCK_CORRUPT_RESOLV_ON_RELOAD') === '1') {
        $rf = getenv('PFCTX_RESOLV_CONF');
        if ($rf) {
            file_put_contents($rf, "nameserver 203.0.113.77 # stale overwrite\n");
        }
    }
    if (getenv('MOCK_SIGKILL_ON_SYS_RESOLV') === '1') {
        // Parent of this php process, passed by the php wrapper ($MOCK_BIN/php execs php, keeping its PID).
        $ppid = (int)getenv('MOCK_PHP_PPID');
        if ($ppid > 1) {
            exec("kill -9 " . $ppid);
        }
    }
    $ret = getenv('MOCK_RET_SYS_RESOLV');
    if ($ret === 'false') { return false; }
    if ($ret === 'null') { return null; }
    if ($ret === 'str') { return 'err'; }
    if ($ret === '1' || getenv('MOCK_FAIL_SYS_RESOLV') === '1') {
        return 1;
    }
    return 0;
}
EOF

cat > "$INC_DIR/services.inc" <<'EOF'
<?php
function services_dnsmasq_configure($restart_dhcp = true) {
    if (!function_exists('get_real_interface')) {
        fwrite(STDERR, "FATAL: missing interfaces.inc dependency for services_dnsmasq_configure\n");
        exit(255);
    }
    $logf = getenv('DNS_RELOAD_LOG');
    if ($logf) {
        file_put_contents($logf, "services_dnsmasq_configure(" . ($restart_dhcp ? "true" : "false") . ")\n", FILE_APPEND);
    }
    $ret = getenv('MOCK_RET_DNSMASQ');
    if ($ret === 'false') { return false; }
    if ($ret === 'null') { return null; }
    if ($ret === '1' || getenv('MOCK_FAIL_DNSMASQ') === '1') {
        return 1;
    }
    return 0;
}
function services_unbound_configure($restart_dhcp = true, $interface = '') {
    if (!function_exists('get_interface_ip')) {
        fwrite(STDERR, "FATAL: missing interfaces.inc dependency for services_unbound_configure\n");
        exit(255);
    }
    $logf = getenv('DNS_RELOAD_LOG');
    if ($logf) {
        file_put_contents($logf, "services_unbound_configure(" . ($restart_dhcp ? "true" : "false") . ")\n", FILE_APPEND);
    }
    $ret = getenv('MOCK_RET_UNBOUND');
    if ($ret === 'false') { return false; }
    if ($ret === 'null') { return null; }
    if ($ret === '1' || getenv('MOCK_FAIL_UNBOUND') === '1') {
        return 1;
    }
    return 0;
}
EOF

cat > "$INC_DIR/service-utils.inc" <<'EOF'
<?php
function is_service_running($service, $ps = "") {
    $df = getenv('MOCK_SERVICE_DELAY_FILE');
    if ($df) {
        if (!file_exists($df)) {
            file_put_contents($df, "1\n");
            return false;
        }
        return true;
    }
    $s = getenv('MOCK_SERVICE_RUNNING');
    if ($s === false || $s === '') { return true; }
    return $s === $service;
}
EOF

# ---- Fault-injectable command mocks ----
cat > "$MOCK_BIN/$T_LOCK_TOOL" <<EOF
#!/bin/sh
exec "$T_LOCK_BIN" "\$@"
EOF

cat > "$MOCK_BIN/php" <<EOF
#!/bin/sh
# MOCK_PHP_PPID: the parent of php (exec keeps this PID), for the system.inc mock (no /proc on FreeBSD).
MOCK_PHP_PPID=\$PPID; export MOCK_PHP_PPID
exec "$PHP_REAL" "\$@"
EOF

cat > "$MOCK_BIN/xml" <<EOF
#!/bin/sh
if [ "\${1:-}" = "sel" ] && [ -n "\${MOCK_XML_SEL_TRUNC_MATCH:-}" ]; then
    for _xa in "\$@"; do
        case "\$_xa" in
            *"\$MOCK_XML_SEL_TRUNC_MATCH"*)
                . "$SCRIPT_DIR/lib_xmlmock.sh"
                xmlmock_trunc_out "\$@"
                exit 0
                ;;
        esac
    done
fi
if [ "\${1:-}" = "ed" ]; then
    [ -n "\${XML_ED_LOG:-}" ] && echo "xml \$*" >> "\$XML_ED_LOG"
    if [ "\${MOCK_FAIL_XML_DNS_ED:-0}" = "1" ]; then
        case " \$* " in
            *dnsserver*) exit 1 ;;
        esac
    fi
fi
exec "$REAL_XMLSTARLET" "\$@"
EOF

cat > "$MOCK_BIN/sed" <<EOF
#!/bin/sh
if [ "$T_SED_GNU" = "1" ] && [ "\${1:-}" = "-i" ] && [ "\${2:-}" = "" ]; then
    shift 2
    exec "$REAL_SED" -i "\$@"
fi
exec "$REAL_SED" "\$@"
EOF

cat > "$MOCK_BIN/mktemp" <<EOF
#!/bin/sh
exec "$REAL_MKTEMP" "\$@"
EOF

cat > "$MOCK_BIN/mv" <<EOF
#!/bin/sh
_mv_last=""
for _mv_a in "\$@"; do _mv_last="\$_mv_a"; done
case "\$_mv_last" in
    *config.xml)
        [ -n "\${MV_COUNT_FILE:-}" ] && echo 1 >> "\$MV_COUNT_FILE"
        if [ "\${MOCK_FAIL_MV:-0}" = "1" ]; then
            exit 1
        fi
        ;;
    *resolv.conf)
        [ -n "\${RESOLV_WRITE_COUNT_FILE:-}" ] && echo 1 >> "\$RESOLV_WRITE_COUNT_FILE"
        ;;
    *pfcontext.dns.pending)
        if [ "\${MOCK_FAIL_MV_DNS_PENDING:-0}" = "1" ]; then
            exit 1
        fi
        ;;
esac
exec "$REAL_MV" "\$@"
EOF

cat > "$MOCK_BIN/rm" <<EOF
#!/bin/sh
_rm_is_cache=0
for _rm_a in "\$@"; do
    case "\$_rm_a" in
        *pfcontext.dns.pending)
            if [ "\${MOCK_FAIL_RM_DNS_PENDING:-0}" = "1" ]; then
                echo "Simulated rm failure on \$_rm_a" >&2
                exit 1
            fi
            ;;
        *config.cache)
            _rm_is_cache=1
            ;;
    esac
done
"$REAL_RM" "\$@" || exit \$?
if [ "\$_rm_is_cache" -eq 1 ]; then
    if [ -n "\${MOCK_SYMLINK_PENDING_AFTER_CACHE_RM:-}" ] && [ -n "\${PFCTX_DNS_PENDING_FILE:-}" ]; then
        ln -sf "\$MOCK_SYMLINK_PENDING_AFTER_CACHE_RM" "\$PFCTX_DNS_PENDING_FILE"
    fi
    if [ "\${MOCK_SIGKILL_AFTER_CACHE_RM:-0}" = "1" ]; then
        kill -9 "\$PPID"
    fi
fi
exit 0
EOF

cat > "$MOCK_BIN/mount" <<'EOF'
#!/bin/sh
exit 0
EOF

cat > "$MOCK_BIN/umount" <<'EOF'
#!/bin/sh
exit 0
EOF

cat > "$MOCK_BIN/uname" <<EOF
#!/bin/sh
if [ "\${1:-}" = "-n" ] && [ -n "\${MOCK_HOSTNAME_FILE:-}" ] && [ -f "\$MOCK_HOSTNAME_FILE" ]; then
    cat "\$MOCK_HOSTNAME_FILE"
    exit 0
fi
exec "$REAL_UNAME" "\$@"
EOF

cat > "$MOCK_BIN/hostname" <<'EOF'
#!/bin/sh
if [ "$#" -eq 0 ]; then
    cat "$MOCK_HOSTNAME_FILE" 2>/dev/null || echo "pfsense-test"
    exit 0
fi
[ -n "${HOSTNAME_LOG:-}" ] && echo "$1" >> "$HOSTNAME_LOG"
printf '%s\n' "$1" > "$MOCK_HOSTNAME_FILE"
exit 0
EOF

cat > "$MOCK_BIN/ifconfig" <<'EOF'
#!/bin/sh
_if_dir="$MOCK_NET_DIR/ifaces"
_if_order="$MOCK_NET_DIR/if_order"
if [ "$#" -eq 0 ] || [ "${1:-}" = "-l" ]; then
    if [ -f "$_if_order" ]; then
        tr '\n' ' ' < "$_if_order" | sed 's/[[:space:]]*$//'
        echo ""
    fi
    exit 0
fi
_dev="$1"; shift
_f="$_if_dir/$_dev"
if [ "$#" -eq 0 ]; then
    [ -f "$_f" ] || exit 1
    _mac=$(awk -F= '$1=="MAC"{print $2}' "$_f")
    _flags=$(awk -F= '$1=="FLAGS"{print $2}' "$_f")
    _descr=$(awk -F= '$1=="DESCR"{print $2}' "$_f")
    echo "${_dev}: flags=8843<${_flags},BROADCAST,RUNNING,SIMPLEX,MULTICAST> mtu 1500"
    [ -n "$_descr" ] && echo "	description: $_descr"
    [ -n "$_mac" ] && echo "	ether $_mac"
    awk -F= '$1=="IP"{print $2}' "$_f" | while IFS='|' read -r _ip _mask; do
        [ -n "$_ip" ] && echo "	inet $_ip netmask $_mask broadcast 255.255.255.255"
    done
    exit 0
fi
[ -n "${IFACE_LOG:-}" ] && echo "$_dev $*" >> "$IFACE_LOG"
exit 0
EOF

cat > "$MOCK_BIN/netstat" <<'EOF'
#!/bin/sh
if [ "${1:-}" = "-rn" ]; then
    echo "Routing tables"
    echo "Internet:"
    echo "Destination        Gateway            Flags     Netif"
    cat "$MOCK_ROUTES_FILE" 2>/dev/null || true
    exit 0
fi
exit 0
EOF

cat > "$MOCK_BIN/route" <<'EOF'
#!/bin/sh
[ -n "${ROUTE_LOG:-}" ] && printf '%s\n' "$*" >> "$ROUTE_LOG"
exit 0
EOF

cat > "$MOCK_BIN/pfSsh.php" <<'EOF'
#!/bin/sh
[ -n "${RESTART_COUNT_FILE:-}" ] && printf '%s\n' "$*" >> "$RESTART_COUNT_FILE"
if [ "${1:-}" = "playback" ] && [ "${2:-}" = "restartallwan" ]; then
    if [ "${MOCK_CORRUPT_RESOLV_ON_WAN:-0}" = "1" ] && [ -n "${PFCTX_RESOLV_CONF:-}" ]; then
        printf 'nameserver 203.0.113.99 # stale wan overwrite\n' > "$PFCTX_RESOLV_CONF"
    fi
    if [ "${MOCK_FAIL_RESTARTALLWAN:-0}" = "1" ]; then
        echo "Simulated restartallwan failure" >&2
        exit 1
    fi
fi
exit 0
EOF

cat > "$MOCK_BIN/rc.reload_all" <<'EOF'
#!/bin/sh
[ -n "${RELOAD_ALL_COUNT_FILE:-}" ] && echo 1 >> "$RELOAD_ALL_COUNT_FILE"
if [ "${MOCK_FAIL_RELOAD_ALL:-0}" = "1" ]; then
    echo "Simulated rc.reload_all failure" >&2
    exit 1
fi
exit 0
EOF

cat > "$MOCK_BIN/pfctl" <<'EOF'
#!/bin/sh
[ -n "${PFCTL_LOG:-}" ] && printf '%s\n' "$*" >> "$PFCTL_LOG"
if [ "${1:-}" = "-s" ] && [ "${2:-}" = "info" ]; then
    _st=$(cat "$MOCK_PFCTL_STATE_FILE" 2>/dev/null || echo "Enabled")
    echo "Status: $_st for 0 days 00:01:00"
    exit 0
fi
if [ "${1:-}" = "-d" ]; then
    echo "Disabled" > "$MOCK_PFCTL_STATE_FILE"
    exit 0
fi
if [ "${1:-}" = "-e" ]; then
    echo "Enabled" > "$MOCK_PFCTL_STATE_FILE"
    exit 0
fi
exit 0
EOF

cat > "$MOCK_BIN/fsync" <<'EOF'
#!/bin/sh
exit 0
EOF

cat > "$MOCK_BIN/dns_reload_hook" <<'EOF'
#!/bin/sh
[ -n "${DNS_RELOAD_LOG:-}" ] && echo "custom_hook $*" >> "$DNS_RELOAD_LOG"
if [ "${MOCK_FAIL_DNS_RELOAD:-0}" = "1" ]; then
    exit 1
fi
exit 0
EOF

chmod +x "$MOCK_BIN"/*
t_hash_tools_install "$MOCK_BIN" || exit 1

file_md5() {
    "$REAL_MD5SUM" "$1" | awk '{print $1}'
}

file_mode() {
    printf '0%s\n' "$(t_file_mode "$1")"
}

count_lines() {
    [ -f "$1" ] || { echo 0; return; }
    wc -l < "$1" | awk '{print $1}'
}

xsel() {
    "$REAL_XMLSTARLET" sel -t -v "$1" "$2" 2>/dev/null || true
}

xcount() {
    "$REAL_XMLSTARLET" sel -t -v "count($1)" "$2" 2>/dev/null || echo 0
}

add_iface() {
    _ai_if="$1"; _ai_mac="$2"; _ai_flags="$3"; _ai_descr="$4"; _ai_ip="$5"; _ai_mask="$6"
    printf 'MAC=%s\nFLAGS=%s\nDESCR=%s\n' "$_ai_mac" "$_ai_flags" "$_ai_descr" > "$d/net/ifaces/$_ai_if"
    [ -n "$_ai_ip" ] && printf 'IP=%s|%s\n' "$_ai_ip" "$_ai_mask" >> "$d/net/ifaces/$_ai_if"
    printf '%s\n' "$_ai_if" >> "$d/net/if_order"
}

build_xml() {
    _bx_out="$1"
    _bx_hash=$($PHP_REAL -r 'echo password_hash("initial_password", PASSWORD_BCRYPT);')
    sed "s|__BCRYPT_HASH__|$_bx_hash|g" "$FIXTURE_XML" > "$_bx_out"
}

reset_env() {
    unset MOCK_FAIL_MV MOCK_FAIL_MV_DNS_PENDING MOCK_FAIL_XML_DNS_ED MOCK_FAIL_SYS_RESOLV MOCK_FAIL_DNSMASQ \
          MOCK_FAIL_UNBOUND MOCK_FAIL_DNS_RELOAD MOCK_FAIL_RM_DNS_PENDING \
          MOCK_FAIL_RELOAD_ALL MOCK_FAIL_RESTARTALLWAN MOCK_SIGKILL_AFTER_CACHE_RM \
          MOCK_SIGKILL_ON_SYS_RESOLV MOCK_SYMLINK_PENDING_AFTER_CACHE_RM MOCK_SERVICE_DELAY_FILE \
          MOCK_RET_SYS_RESOLV MOCK_RET_DNSMASQ MOCK_RET_UNBOUND \
          MOCK_CORRUPT_RESOLV_ON_RELOAD MOCK_CORRUPT_RESOLV_ON_WAN MOCK_SERVICE_RUNNING \
          PFCTX_DNS_RELOAD_CMD PFCTX_REQUIRE_DNS_RELOAD PFCTX_PFSENSE_INC_DIR PFCTX_DNS_PHP_BIN \
          PFCTX_MAX_DNS_SERVERS PFCTX_BOOT_ID PFCTX_NO_ENQUEUE_ON_BUSY 2>/dev/null || true
}

setup_sandbox() {
    d="$TMPDIR_ROOT/$1"
    mkdir -p "$d/backup" "$d/tmp" "$d/mnt" "$d/modules" "$d/events" "$d/net/ifaces" "$d/var_etc"
    reset_env
    xml_file="$d/config.xml"
    LOG="$d/ctx.log"
    PID="$d/net.pid"
    build_xml "$xml_file"
    : > "$LOG"
    : > "$d/firstboot"
    : > "$d/resolv.conf"
    : > "$d/net/if_order"
    printf 'pfsense-test\n' > "$d/net/hostname"
    printf 'default\t10.0.0.1\twan\n' > "$d/net/routes"

    export TMPDIR="$d/tmp"
    export PFCTX_CONFIG_LOCK="$d/config.lock"
    export PFCTX_CONFIG_CACHE="$d/config.cache"
    export PFCTX_RUN_LOCK="$d/pfcontext.lock"
    export PFCTX_EVENT_DIR="$d/events"
    export PFCTX_LOCK_TIMEOUT=5
    export PFCTX_MODULES_DIR="$d/modules"
    export PFCTX_CONTEXT_BIN="$d/ContextOnly"
    export PFCTX_LOG="$LOG"
    export PFCTX_RESOLV_CONF="$d/resolv.conf"
    export PFCTX_VAR_ETC_DIR="$d/var_etc"
    export PFCTX_PFSENSE_INC_DIR="$INC_DIR"
    # Through the php wrapper: it passes MOCK_PHP_PPID to the system.inc mock (exec keeps the PID).
    export PFCTX_DNS_PHP_BIN="$MOCK_BIN/php"
    export PFCTX_DNS_PENDING_FILE="$d/pfcontext.dns.pending"
    export PFCTX_APPLY_PENDING_FILE="$d/pfcontext.apply.pending"
    export AUTHORIZED_KEYS_FILE="$d/authorized_keys"
    export MOCK_XML_FILE="$xml_file"
    export MOCK_NET_DIR="$d/net"
    export MOCK_HOSTNAME_FILE="$d/net/hostname"
    export MOCK_ROUTES_FILE="$d/net/routes"
    export MOCK_PFCTL_STATE_FILE="$d/pfctl.state"
    echo "Enabled" > "$MOCK_PFCTL_STATE_FILE"

    export MV_COUNT_FILE="$d/mv.cnt"
    export RESTART_COUNT_FILE="$d/restart.cnt"
    export RELOAD_ALL_COUNT_FILE="$d/reload_all.cnt"
    export RESOLV_WRITE_COUNT_FILE="$d/resolv.cnt"
    export DNS_RELOAD_LOG="$d/dns_reload.log"
    export IFACE_LOG="$d/iface.log"
    export ROUTE_LOG="$d/route.log"
    export HOSTNAME_LOG="$d/hostname.log"
    export PFCTL_LOG="$d/pfctl.log"
    export XML_ED_LOG="$d/xmled.log"
    reset_counters

    for m in "$SRC_DIR/etc/context.d/modules/"*.sh; do
        [ -f "$m" ] || continue
        mb=$(basename "$m")
        sed -e "s|/etc/context.d/modules/|$d/modules/|g" \
            -e "s|/etc/context.d/ContextOnly|$d/ContextOnly|g" \
            -e "s|/var/run/pfcontext.lock|$d/pfcontext.lock|g" \
            -e "s|/var/run/pfcontext.events|$d/events|g" \
            -e "s|/var/run/pfctlcontext.pid|$d/pfctlcontext.pid|g" \
            -e "s|/var/run/pfcontext.dns.pending|$d/pfcontext.dns.pending|g" \
            -e "s|/etc/rc.reload_all|$MOCK_BIN/rc.reload_all|g" \
            -e "s|/var/log/context.log|$d/ctx.log|g" \
            -e "s|/etc/resolv.conf|$d/resolv.conf|g" \
            -e "s|^PATH=.*|PATH=$MOCK_BIN:$T_SYS_PATH|" \
            "$m" > "$d/modules/$mb"
        chmod +x "$d/modules/$mb"
    done
    [ -f "$SRC_DIR/etc/context.d/VERSION" ] && cp "$SRC_DIR/etc/context.d/VERSION" "$d/VERSION"

    sed -e "s|/cf/conf/config.xml|$d/config.xml|g" \
        -e "s|/cf/conf/backup/|$d/backup/|g" \
        -e "s|/var/log/context.log|$d/ctx.log|g" \
        -e "s|/etc/context.d/net.pid|$d/net.pid|g" \
        -e "s|/etc/context.d/firstboot|$d/firstboot|g" \
        -e "s|/etc/context.d/modules/|$d/modules/|g" \
        -e "s|/mnt/context|$d/mnt|g" \
        -e "s|/dev/cd0|$d/cd0|g" \
        -e "s|/etc/resolv.conf|$d/resolv.conf|g" \
        -e "s|^PATH=.*|PATH=$MOCK_BIN:$T_SYS_PATH|" \
        "$CONTEXT_ONLY" > "$d/ContextOnly"
    chmod +x "$d/ContextOnly"
}

reset_counters() {
    : > "$MV_COUNT_FILE"; : > "$RESTART_COUNT_FILE"; : > "$RELOAD_ALL_COUNT_FILE"
    : > "$RESOLV_WRITE_COUNT_FILE"; : > "$DNS_RELOAD_LOG"
    : > "$IFACE_LOG"; : > "$ROUTE_LOG"; : > "$HOSTNAME_LOG"; : > "$PFCTL_LOG"
    : > "$XML_ED_LOG"
}

run_sandbox() {
    sh "$d/ContextOnly"
}

# ---------------------------------------------------------------- 1
# ETHx_DNS takes strict precedence over ETHERNETx_DNS on the same index
t01() {
    setup_sandbox t01
    cat > "$d/mnt/context.sh" <<'EOF'
ETH0_DNS="9.9.9.9 1.0.0.1"
ETHERNET0_DNS="4.2.2.1 4.2.2.2"
EOF
    run_sandbox || return 1
    [ "$(xcount '//system/dnsserver' "$xml_file")" -eq 2 ] \
        && [ "$(xsel '//system/dnsserver[1]' "$xml_file")" = "9.9.9.9" ] \
        && [ "$(xsel '//system/dnsserver[2]' "$xml_file")" = "1.0.0.1" ] \
        && grep -Fxq "nameserver 9.9.9.9" "$d/resolv.conf" \
        && grep -Fxq "nameserver 1.0.0.1" "$d/resolv.conf" \
        && ! grep -q '4\.2\.2\.' "$xml_file" \
        && ! grep -q '4\.2\.2\.' "$d/resolv.conf"
}

# ---------------------------------------------------------------- 2
# Whitespace-only ETH0_DNS falls back to ETHERNET0_DNS; all-empty DNS is strict no-op
t02() {
    setup_sandbox t02a
    cat > "$d/mnt/context.sh" <<'EOF'
ETH0_DNS="   	  "
ETHERNET0_DNS="8.8.8.8 1.1.1.1"
EOF
    run_sandbox || return 1
    [ "$(xsel '//system/dnsserver[1]' "$xml_file")" = "8.8.8.8" ] \
        && [ "$(xsel '//system/dnsserver[2]' "$xml_file")" = "1.1.1.1" ] || return 1

    setup_sandbox t02b
    printf 'nameserver 1.1.1.1\nnameserver 8.8.8.8\nsearch localdomain\n' > "$d/resolv.conf"
    res_md5=$(file_md5 "$d/resolv.conf")
    xml_md5=$(file_md5 "$xml_file")
    cat > "$d/mnt/context.sh" <<'EOF'
ETH0_DNS="   "
ETHERNET1_DNS=""
EOF
    reset_counters
    run_sandbox || return 1
    [ "$(count_lines "$RESOLV_WRITE_COUNT_FILE")" -eq 0 ] \
        && [ "$(count_lines "$MV_COUNT_FILE")" -eq 0 ] \
        && [ "$(count_lines "$XML_ED_LOG")" -eq 0 ] \
        && [ "$(count_lines "$DNS_RELOAD_LOG")" -eq 0 ] \
        && [ "$(file_md5 "$d/resolv.conf")" = "$res_md5" ] \
        && [ "$(file_md5 "$xml_file")" = "$xml_md5" ]
}

# ---------------------------------------------------------------- 3
# Multi-NIC priority: WAN-typed NIC precedes lower-numbered LAN/OPT NICs
t03() {
    setup_sandbox t03
    cat > "$d/mnt/context.sh" <<'EOF'
ETH0_TYPE="lan"
ETH0_DNS="1.1.1.1"
ETH1_TYPE="opt1"
ETH1_DNS="8.8.4.4"
ETH2_TYPE="wan"
ETH2_DNS="9.9.9.9 1.0.0.1"
EOF
    run_sandbox || return 1
    [ "$(xcount '//system/dnsserver' "$xml_file")" -eq 4 ] \
        && [ "$(xsel '//system/dnsserver[1]' "$xml_file")" = "9.9.9.9" ] \
        && [ "$(xsel '//system/dnsserver[2]' "$xml_file")" = "1.0.0.1" ] \
        && [ "$(xsel '//system/dnsserver[3]' "$xml_file")" = "1.1.1.1" ] \
        && [ "$(xsel '//system/dnsserver[4]' "$xml_file")" = "8.8.4.4" ] \
        && [ "$(grep -c '^nameserver ' "$d/resolv.conf")" -eq 4 ]
}

# ---------------------------------------------------------------- 4
# 3 and 4 DNS servers preserved in exact order (no middle-server loss)
t04() {
    setup_sandbox t04
    cat > "$d/mnt/context.sh" <<'EOF'
ETH0_DNS="1.1.1.1 8.8.8.8 9.9.9.9"
EOF
    run_sandbox || return 1
    [ "$(xcount '//system/dnsserver' "$xml_file")" -eq 3 ] \
        && [ "$(xsel '//system/dnsserver[1]' "$xml_file")" = "1.1.1.1" ] \
        && [ "$(xsel '//system/dnsserver[2]' "$xml_file")" = "8.8.8.8" ] \
        && [ "$(xsel '//system/dnsserver[3]' "$xml_file")" = "9.9.9.9" ] || return 1

    cat > "$d/mnt/context.sh" <<'EOF'
ETH0_DNS="1.1.1.1 8.8.8.8 9.9.9.9 4.2.2.1"
EOF
    run_sandbox || return 1
    [ "$(xcount '//system/dnsserver' "$xml_file")" -eq 4 ] \
        && [ "$(xsel '//system/dnsserver[1]' "$xml_file")" = "1.1.1.1" ] \
        && [ "$(xsel '//system/dnsserver[2]' "$xml_file")" = "8.8.8.8" ] \
        && [ "$(xsel '//system/dnsserver[3]' "$xml_file")" = "9.9.9.9" ] \
        && [ "$(xsel '//system/dnsserver[4]' "$xml_file")" = "4.2.2.1" ] \
        && [ "$(grep '^nameserver ' "$d/resolv.conf" | awk '{print $2}' | tr '\n' ' ')" = "1.1.1.1 8.8.8.8 9.9.9.9 4.2.2.1 " ]
}

# ---------------------------------------------------------------- 5
# Deduplication preserves first-occurrence order within and across NICs
t05() {
    setup_sandbox t05
    cat > "$d/mnt/context.sh" <<'EOF'
ETH0_TYPE="wan"
ETH0_DNS="8.8.8.8 1.1.1.1 8.8.8.8"
ETH1_TYPE="lan"
ETH1_DNS="1.1.1.1 9.9.9.9 8.8.8.8"
EOF
    run_sandbox || return 1
    [ "$(xcount '//system/dnsserver' "$xml_file")" -eq 3 ] \
        && [ "$(xsel '//system/dnsserver[1]' "$xml_file")" = "8.8.8.8" ] \
        && [ "$(xsel '//system/dnsserver[2]' "$xml_file")" = "1.1.1.1" ] \
        && [ "$(xsel '//system/dnsserver[3]' "$xml_file")" = "9.9.9.9" ]
}

# ---------------------------------------------------------------- 6
# More than 4 unique servers -> capped to 4 with WARN, idempotent on rerun
t06() {
    setup_sandbox t06
    cat > "$d/mnt/context.sh" <<'EOF'
ETH0_DNS="1.1.1.1 8.8.8.8 9.9.9.9 4.2.2.1 208.67.222.222"
EOF
    run_sandbox || return 1
    [ "$(xcount '//system/dnsserver' "$xml_file")" -eq 4 ] \
        && ! grep -q '208\.67\.222\.222' "$xml_file" \
        && ! grep -q '208\.67\.222\.222' "$d/resolv.conf" \
        && grep -q 'WARN.*Truncated DNS server list.*208\.67\.222\.222' "$LOG" || return 1

    reset_counters
    run_sandbox || return 1
    [ "$(count_lines "$RESOLV_WRITE_COUNT_FILE")" -eq 0 ] \
        && [ "$(count_lines "$MV_COUNT_FILE")" -eq 0 ] \
        && [ "$(count_lines "$DNS_RELOAD_LOG")" -eq 0 ]
}

# ---------------------------------------------------------------- 7
# Valid IPv6 and mixed IPv4+IPv6 DNS servers (RFC 5952 canonicalization, mixed-case & expanded deduplication)
t07() {
    setup_sandbox t07
    cat > "$d/mnt/context.sh" <<'EOF'
ETH0_DNS="2001:0DB8:0000:0000:0000:0000:0000:0001 1.1.1.1 2001:db8::1 2001:4860:4860:0:0:0:0:8888 2001:4860:4860::8888"
EOF
    run_sandbox || return 1
    [ "$(xcount '//system/dnsserver' "$xml_file")" -eq 3 ] \
        && [ "$(xsel '//system/dnsserver[1]' "$xml_file")" = "2001:db8::1" ] \
        && [ "$(xsel '//system/dnsserver[2]' "$xml_file")" = "1.1.1.1" ] \
        && [ "$(xsel '//system/dnsserver[3]' "$xml_file")" = "2001:4860:4860::8888" ] \
        && grep -Fxq "nameserver 2001:db8::1" "$d/resolv.conf" \
        && grep -Fxq "nameserver 1.1.1.1" "$d/resolv.conf" \
        && grep -Fxq "nameserver 2001:4860:4860::8888" "$d/resolv.conf"
}

# ---------------------------------------------------------------- 8
# RED: invalid DNS inputs rejected BEFORE any XML/OS mutation (PERMANENT)
t08() {
    for bad in \
        "not-an-ip" \
        "999.1.1.1" \
        "01.2.3.4" \
        "0.0.0.0" \
        "255.255.255.255" \
        "127.0.0.1" \
        "224.0.0.1" \
        "::1" \
        "::" \
        "fe80::1" \
        "ff02::1" \
        "::ffff:7f00:1" \
        "::ffff:0:0" \
        "1:2:3:4:5:6:7::8" \
        "8.8.8.8;id" \
        "1.1.1.1,8.8.8.8" \
        '8.8.8.8"' \
        "1.1.1.1 8.8.8.8 9.9.9.9 1.0.0.1 bad-5th"
    do
        # A sandbox per input: a shared event directory would let the failed.* file of the first input
        # satisfy the event check for every later one.
        _t08_n=$((${_t08_n:-0} + 1))
        setup_sandbox "t08_$_t08_n"
        add_iface re0 "02:00:00:00:00:11" UP "WAN" "10.0.0.10" "255.255.255.0"
        printf 'nameserver 1.1.1.1\n' > "$d/resolv.conf"
        orig_xml_md5=$(file_md5 "$xml_file")
        orig_res_md5=$(file_md5 "$d/resolv.conf")
        cat > "$d/mnt/context.sh" <<EOF
SET_HOSTNAME="bad-dns-host"
ETH0_MAC="02:00:00:00:00:11"
ETH0_IP="198.51.100.8"
ETH0_MASK="255.255.255.0"
ETH0_TYPE="wan"
ETH0_DNS='$bad'
EOF
        rc=0; run_sandbox || rc=$?
        [ "$rc" -eq 1 ] \
            && [ "$(count_lines "$IFACE_LOG")" -eq 0 ] \
            && [ "$(count_lines "$HOSTNAME_LOG")" -eq 0 ] \
            && [ "$(count_lines "$MV_COUNT_FILE")" -eq 0 ] \
            && [ "$(count_lines "$RESOLV_WRITE_COUNT_FILE")" -eq 0 ] \
            && [ "$(count_lines "$DNS_RELOAD_LOG")" -eq 0 ] \
            && [ "$(file_md5 "$xml_file")" = "$orig_xml_md5" ] \
            && [ "$(file_md5 "$d/resolv.conf")" = "$orig_res_md5" ] \
            && grep -q 'error_reason=invalid_dns_server' "$PFCTX_EVENT_DIR"/failed.* || return 1
    done
    return 0
}

# ---------------------------------------------------------------- 9
# Unbound resolver mode (<edns/>, non-53 port / non-lo0 exclusion): 127.0.0.1/::1 rules, no unbound restart
t09() {
    setup_sandbox t09a
    "$REAL_XMLSTARLET" ed -L \
        -s "//pfsense" -t elem -n "unbound" -v "" \
        -s "//unbound" -t elem -n "enable" -v "" \
        -s "//unbound" -t elem -n "edns" -v "" \
        "$xml_file"
    cat > "$d/mnt/context.sh" <<'EOF'
ETH0_DNS="9.9.9.9 1.0.0.1"
EOF
    run_sandbox || return 1
    _want_res="nameserver 127.0.0.1
nameserver ::1
nameserver 9.9.9.9
nameserver 1.0.0.1
search localdomain
options edns0"
    _got_res=$(cat "$d/resolv.conf")
    [ "$_got_res" = "$_want_res" ] \
        && grep -Fxq "system_resolvconf_generate(false)" "$DNS_RELOAD_LOG" \
        && ! grep -q 'services_unbound_configure' "$DNS_RELOAD_LOG" \
        && ! grep -q 'services_dnsmasq_configure' "$DNS_RELOAD_LOG" || return 1

    reset_counters
    run_sandbox || return 1
    [ "$(count_lines "$RESOLV_WRITE_COUNT_FILE")" -eq 0 ] \
        && [ "$(count_lines "$MV_COUNT_FILE")" -eq 0 ] \
        && [ "$(count_lines "$DNS_RELOAD_LOG")" -eq 0 ] || return 1

    # Unbound on non-53 port or non-lo0 active_interface must NOT emit 127.0.0.1/::1 in resolv.conf
    setup_sandbox t09b
    "$REAL_XMLSTARLET" ed -L \
        -s "//pfsense" -t elem -n "unbound" -v "" \
        -s "//unbound" -t elem -n "enable" -v "" \
        -s "//unbound" -t elem -n "port" -v "5353" \
        -s "//unbound" -t elem -n "active_interface" -v "lan" \
        "$xml_file"
    cat > "$d/mnt/context.sh" <<'EOF'
ETH0_DNS="9.9.9.9"
EOF
    run_sandbox || return 1
    ! grep -q '127\.0\.0\.1' "$d/resolv.conf" \
        && ! grep -q '::1' "$d/resolv.conf" \
        && grep -Fxq "nameserver 9.9.9.9" "$d/resolv.conf"
}

# ---------------------------------------------------------------- 10
# Unbound forwarding mode: system_resolvconf_generate + services_unbound_configure(false) on change only
t10() {
    setup_sandbox t10
    "$REAL_XMLSTARLET" ed -L \
        -s "//pfsense" -t elem -n "unbound" -v "" \
        -s "//unbound" -t elem -n "enable" -v "" \
        -s "//unbound" -t elem -n "forwarding" -v "" \
        "$xml_file"
    cat > "$d/mnt/context.sh" <<'EOF'
ETH0_DNS="9.9.9.9"
EOF
    run_sandbox || return 1
    grep -Fxq "system_resolvconf_generate(false)" "$DNS_RELOAD_LOG" \
        && grep -Fxq "services_unbound_configure(false)" "$DNS_RELOAD_LOG" || return 1

    reset_counters
    run_sandbox || return 1
    [ "$(count_lines "$RESOLV_WRITE_COUNT_FILE")" -eq 0 ] \
        && [ "$(count_lines "$DNS_RELOAD_LOG")" -eq 0 ]
}

# ---------------------------------------------------------------- 11
# dnsmasq enabled (isolated no_system_dns, non-53 port, and non-lo0 interface)
t11() {
    setup_sandbox t11a
    "$REAL_XMLSTARLET" ed -L \
        -s "//pfsense" -t elem -n "dnsmasq" -v "" \
        -s "//dnsmasq" -t elem -n "enable" -v "" \
        "$xml_file"
    cat > "$d/mnt/context.sh" <<'EOF'
ETH0_DNS="9.9.9.9"
EOF
    run_sandbox || return 1
    grep -Fxq "nameserver 127.0.0.1" "$d/resolv.conf" \
        && grep -Fxq "nameserver ::1" "$d/resolv.conf" \
        && grep -Fxq "services_dnsmasq_configure(false)" "$DNS_RELOAD_LOG" || return 1

    # no_system_dns alone with port 53 + lo0: keeps 127.0.0.1/::1 in resolv.conf, skips services_dnsmasq_configure
    setup_sandbox t11b
    "$REAL_XMLSTARLET" ed -L \
        -s "//pfsense" -t elem -n "dnsmasq" -v "" \
        -s "//dnsmasq" -t elem -n "enable" -v "" \
        -s "//dnsmasq" -t elem -n "no_system_dns" -v "" \
        "$xml_file"
    cat > "$d/mnt/context.sh" <<'EOF'
ETH0_DNS="9.9.9.9"
EOF
    run_sandbox || return 1
    grep -Fxq "nameserver 127.0.0.1" "$d/resolv.conf" \
        && grep -Fxq "nameserver 9.9.9.9" "$d/resolv.conf" \
        && grep -Fxq "system_resolvconf_generate(false)" "$DNS_RELOAD_LOG" \
        && ! grep -q 'services_dnsmasq_configure' "$DNS_RELOAD_LOG" || return 1

    # Non-53 port alone (without no_system_dns): omits 127.0.0.1/::1, STILL calls services_dnsmasq_configure
    setup_sandbox t11c
    "$REAL_XMLSTARLET" ed -L \
        -s "//pfsense" -t elem -n "dnsmasq" -v "" \
        -s "//dnsmasq" -t elem -n "enable" -v "" \
        -s "//dnsmasq" -t elem -n "port" -v "5353" \
        "$xml_file"
    cat > "$d/mnt/context.sh" <<'EOF'
ETH0_DNS="9.9.9.9"
EOF
    run_sandbox || return 1
    ! grep -q '127\.0\.0\.1' "$d/resolv.conf" \
        && grep -Fxq "nameserver 9.9.9.9" "$d/resolv.conf" \
        && grep -Fxq "services_dnsmasq_configure(false)" "$DNS_RELOAD_LOG" || return 1

    setup_sandbox t11d
    "$REAL_XMLSTARLET" ed -L \
        -s "//pfsense" -t elem -n "dnsmasq" -v "" \
        -s "//dnsmasq" -t elem -n "enable" -v "" \
        -s "//dnsmasq" -t elem -n "interface" -v "lan" \
        "$xml_file"
    cat > "$d/mnt/context.sh" <<'EOF'
ETH0_DNS="9.9.9.9"
EOF
    run_sandbox || return 1
    ! grep -q '127\.0\.0\.1' "$d/resolv.conf" \
        && grep -Fxq "services_dnsmasq_configure(false)" "$DNS_RELOAD_LOG"
}

# ---------------------------------------------------------------- 12
# dnslocalhost=local (with & without active resolver) and dnslocalhost=remote
t12() {
    setup_sandbox t12a
    "$REAL_XMLSTARLET" ed -L \
        -s "//system" -t elem -n "dnslocalhost" -v "local" \
        -s "//pfsense" -t elem -n "unbound" -v "" \
        -s "//unbound" -t elem -n "enable" -v "" \
        "$xml_file"
    cat > "$d/mnt/context.sh" <<'EOF'
ETH0_DNS="9.9.9.9 1.0.0.1"
EOF
    run_sandbox || return 1
    [ "$(xsel '//system/dnsserver[1]' "$xml_file")" = "9.9.9.9" ] \
        && grep -Fxq "nameserver 127.0.0.1" "$d/resolv.conf" \
        && grep -Fxq "nameserver ::1" "$d/resolv.conf" \
        && ! grep -q '9\.9\.9\.9' "$d/resolv.conf" || return 1

    setup_sandbox t12b
    "$REAL_XMLSTARLET" ed -L \
        -s "//system" -t elem -n "dnslocalhost" -v "remote" \
        -s "//pfsense" -t elem -n "unbound" -v "" \
        -s "//unbound" -t elem -n "enable" -v "" \
        "$xml_file"
    cat > "$d/mnt/context.sh" <<'EOF'
ETH0_DNS="9.9.9.9"
EOF
    run_sandbox || return 1
    ! grep -q '127\.0\.0\.1' "$d/resolv.conf" \
        && ! grep -q '::1' "$d/resolv.conf" \
        && grep -Fxq "nameserver 9.9.9.9" "$d/resolv.conf" || return 1

    # dnslocalhost=local without active Unbound/dnsmasq safely skips overwriting resolv.conf
    setup_sandbox t12c
    "$REAL_XMLSTARLET" ed -L -s "//system" -t elem -n "dnslocalhost" -v "local" "$xml_file"
    printf 'nameserver 1.1.1.1\n' > "$d/resolv.conf"
    orig_res_md5=$(file_md5 "$d/resolv.conf")
    cat > "$d/mnt/context.sh" <<'EOF'
ETH0_DNS="9.9.9.9"
EOF
    run_sandbox || return 1
    [ "$(count_lines "$RESOLV_WRITE_COUNT_FILE")" -eq 0 ] \
        && [ "$(file_md5 "$d/resolv.conf")" = "$orig_res_md5" ] \
        && [ "$(xsel '//system/dnsserver[1]' "$xml_file")" = "9.9.9.9" ] \
        && grep -q 'WARN.*No active nameservers to render into resolv.conf' "$LOG"
}

# ---------------------------------------------------------------- 13
# DHCP dynamic DNS (dnsallowoverride + nameserver_* + searchdomain_*) preserved and prioritized
t13() {
    setup_sandbox t13
    printf '192.0.2.53\n' > "$d/var_etc/nameserver_vtnet0"
    printf 'isp.example.net\n' > "$d/var_etc/searchdomain_vtnet0"
    cat > "$d/mnt/context.sh" <<'EOF'
ETH0_DNS="9.9.9.9"
EOF
    run_sandbox || return 1
    _want_res="nameserver 192.0.2.53
nameserver 9.9.9.9
search isp.example.net"
    [ "$(cat "$d/resolv.conf")" = "$_want_res" ] \
        && [ "$(xcount '//system/dnsallowoverride' "$xml_file")" -eq 1 ] \
        && [ "$(xsel '//system/dnsserver[1]' "$xml_file")" = "9.9.9.9" ]
}

# ---------------------------------------------------------------- 14
# Preservation of third-party DNS XML settings (dnsallowoverride, dnslocalhost, dns1gw, dns1host, dhcpd)
t14() {
    setup_sandbox t14
    "$REAL_XMLSTARLET" ed -L \
        -s "//system" -t elem -n "dnslocalhost" -v "remote" \
        -s "//system" -t elem -n "dns1gw" -v "WANGW" \
        -s "//system" -t elem -n "dns1host" -v "dns.quad9.net" \
        -s "//pfsense" -t elem -n "dhcpd" -v "" \
        -s "//dhcpd" -t elem -n "lan" -v "" \
        -s "//dhcpd/lan" -t elem -n "dnsserver" -v "192.168.10.2" \
        -s "//pfsense" -t elem -n "unbound" -v "" \
        -s "//unbound" -t elem -n "enable" -v "" \
        -s "//unbound" -t elem -n "forwarding" -v "" \
        "$xml_file"
    cat > "$d/mnt/context.sh" <<'EOF'
ETH0_DNS="9.9.9.9 1.0.0.1"
EOF
    run_sandbox || return 1
    [ "$(xcount '//system/dnsallowoverride' "$xml_file")" -eq 1 ] \
        && [ "$(xsel '//system/dnslocalhost' "$xml_file")" = "remote" ] \
        && [ "$(xsel '//system/domain' "$xml_file")" = "localdomain" ] \
        && [ "$(xsel '//system/dns1gw' "$xml_file")" = "WANGW" ] \
        && [ "$(xsel '//system/dns1host' "$xml_file")" = "dns.quad9.net" ] \
        && [ "$(xsel '//dhcpd/lan/dnsserver' "$xml_file")" = "192.168.10.2" ] \
        && [ "$(xcount '//unbound/forwarding' "$xml_file")" -eq 1 ] \
        && [ "$(xsel '//system/dnsserver[1]' "$xml_file")" = "9.9.9.9" ] \
        && [ "$(xsel '//system/dnsserver[2]' "$xml_file")" = "1.0.0.1" ]
}

# ---------------------------------------------------------------- 15
# Zero redundant writes/restarts; no double reload on RC_RELOAD_ALL=YES; DNS-only doesn't trigger restartallwan
t15() {
    setup_sandbox t15a
    cat > "$d/mnt/context.sh" <<'EOF'
ETH0_DNS="9.9.9.9 1.0.0.1"
EOF
    run_sandbox || return 1
    [ "$(count_lines "$RESTART_COUNT_FILE")" -eq 0 ] \
        && [ "$(count_lines "$DNS_RELOAD_LOG")" -eq 1 ] || return 1

    reset_counters
    run_sandbox || return 1
    [ "$(count_lines "$RESOLV_WRITE_COUNT_FILE")" -eq 0 ] \
        && [ "$(count_lines "$MV_COUNT_FILE")" -eq 0 ] \
        && [ "$(count_lines "$DNS_RELOAD_LOG")" -eq 0 ] \
        && [ "$(count_lines "$RESTART_COUNT_FILE")" -eq 0 ] || return 1

    setup_sandbox t15b
    cat > "$d/mnt/context.sh" <<'EOF'
RC_RELOAD_ALL="YES"
ETH0_DNS="9.9.9.9"
EOF
    run_sandbox || return 1
    [ "$(count_lines "$RELOAD_ALL_COUNT_FILE")" -eq 1 ] \
        && [ "$(count_lines "$DNS_RELOAD_LOG")" -eq 0 ]
}

# ---------------------------------------------------------------- 16
# XML save failure (NOT_SAVED) restores resolv.conf bytes & mode 0640, skips reload; rerun recovers cleanly
t16() {
    setup_sandbox t16
    printf 'nameserver 1.1.1.1\nsearch localdomain\n' > "$d/resolv.conf"
    chmod 0640 "$d/resolv.conf"
    orig_res_md5=$(file_md5 "$d/resolv.conf")
    orig_xml_md5=$(file_md5 "$xml_file")
    cat > "$d/mnt/context.sh" <<'EOF'
ETH0_DNS="9.9.9.9 1.0.0.1"
EOF
    export MOCK_FAIL_MV=1
    rc=0; run_sandbox || rc=$?
    [ "$rc" -eq 1 ] \
        && [ "$(file_md5 "$d/resolv.conf")" = "$orig_res_md5" ] \
        && [ "$(file_mode "$d/resolv.conf")" = "0640" ] \
        && [ "$(file_md5 "$xml_file")" = "$orig_xml_md5" ] \
        && [ "$(count_lines "$DNS_RELOAD_LOG")" -eq 0 ] || return 1

    unset MOCK_FAIL_MV
    reset_counters
    run_sandbox || return 1
    [ "$(xsel '//system/dnsserver[1]' "$xml_file")" = "9.9.9.9" ] \
        && grep -Fxq "nameserver 9.9.9.9" "$d/resolv.conf" \
        && [ "$(count_lines "$DNS_RELOAD_LOG")" -eq 1 ] || return 1

    reset_counters
    run_sandbox || return 1
    [ "$(count_lines "$RESOLV_WRITE_COUNT_FILE")" -eq 0 ] \
        && [ "$(count_lines "$MV_COUNT_FILE")" -eq 0 ] \
        && [ "$(count_lines "$DNS_RELOAD_LOG")" -eq 0 ]
}

# ---------------------------------------------------------------- 17
# Guard against externally modified resolv.conf during rollback + symlink refusal on apply & rollback
t17() {
    setup_sandbox t17a
    cat > "$d/resolv.conf" <<'EOF'
nameserver 1.1.1.1
EOF
    cat > "$d/mnt/context.sh" <<'EOF'
ETH0_DNS="9.9.9.9"
EOF
    # Hook MOCK_BIN/xml so during xml ed on dnsserver it simulates an external edit of resolv.conf and exits 1
    cat > "$MOCK_BIN/xml" <<EOF
#!/bin/sh
if [ "\${1:-}" = "ed" ] && [ "\${MOCK_MUTATE_RESOLV_ON_ED:-0}" = "1" ]; then
    printf 'nameserver 203.0.113.53 # external edit\n' > "\$PFCTX_RESOLV_CONF"
    exit 1
fi
if [ "\${1:-}" = "ed" ] && [ -n "\${XML_ED_LOG:-}" ]; then
    echo "xml \$*" >> "\$XML_ED_LOG"
fi
exec "$REAL_XMLSTARLET" "\$@"
EOF
    chmod +x "$MOCK_BIN/xml"
    export MOCK_MUTATE_RESOLV_ON_ED=1
    rc=0; run_sandbox || rc=$?
    unset MOCK_MUTATE_RESOLV_ON_ED
    cat > "$MOCK_BIN/xml" <<EOF
#!/bin/sh
if [ "\${1:-}" = "sel" ] && [ -n "\${MOCK_XML_SEL_TRUNC_MATCH:-}" ]; then
    for _xa in "\$@"; do
        case "\$_xa" in
            *"\$MOCK_XML_SEL_TRUNC_MATCH"*)
                . "$SCRIPT_DIR/lib_xmlmock.sh"
                xmlmock_trunc_out "\$@"
                exit 0
                ;;
        esac
    done
fi
if [ "\${1:-}" = "ed" ]; then
    [ -n "\${XML_ED_LOG:-}" ] && echo "xml \$*" >> "\$XML_ED_LOG"
    if [ "\${MOCK_FAIL_XML_DNS_ED:-0}" = "1" ]; then
        case " \$* " in
            *dnsserver*) exit 1 ;;
        esac
    fi
fi
exec "$REAL_XMLSTARLET" "\$@"
EOF
    chmod +x "$MOCK_BIN/xml"
    [ "$rc" -eq 1 ] \
        && grep -Fxq "nameserver 203.0.113.53 # external edit" "$d/resolv.conf" \
        && grep -q 'Skipping resolv.conf rollback: modified externally' "$LOG" || return 1

    # Symlink refusal on /etc/resolv.conf during apply
    setup_sandbox t17b
    printf 'DO_NOT_TOUCH\n' > "$d/victim"
    rm -f "$d/resolv.conf"
    ln -s "$d/victim" "$d/resolv.conf"
    cat > "$d/mnt/context.sh" <<'EOF'
ETH0_DNS="9.9.9.9"
EOF
    rc=0; run_sandbox || rc=$?
    [ "$rc" -eq 1 ] && [ -L "$d/resolv.conf" ] && [ "$(cat "$d/victim")" = "DO_NOT_TOUCH" ] || return 1

    # Symlink refusal in pfctx_net_recover_not_saved() if resolv.conf becomes a symlink before rollback
    setup_sandbox t17c
    printf 'nameserver 1.1.1.1\n' > "$d/resolv.conf"
    printf 'DO_NOT_TOUCH_RB\n' > "$d/victim_rb"
    cat > "$d/mnt/context.sh" <<'EOF'
ETH0_DNS="9.9.9.9"
EOF
    cat > "$MOCK_BIN/xml" <<EOF
#!/bin/sh
if [ "\${1:-}" = "ed" ] && [ "\${MOCK_SYMLINK_RESOLV_ON_ED:-0}" = "1" ]; then
    ln -sf "$d/victim_rb" "\$PFCTX_RESOLV_CONF"
    exit 1
fi
exec "$REAL_XMLSTARLET" "\$@"
EOF
    chmod +x "$MOCK_BIN/xml"
    export MOCK_SYMLINK_RESOLV_ON_ED=1
    rc=0; run_sandbox || rc=$?
    unset MOCK_SYMLINK_RESOLV_ON_ED
    cat > "$MOCK_BIN/xml" <<EOF
#!/bin/sh
if [ "\${1:-}" = "sel" ] && [ -n "\${MOCK_XML_SEL_TRUNC_MATCH:-}" ]; then
    for _xa in "\$@"; do
        case "\$_xa" in
            *"\$MOCK_XML_SEL_TRUNC_MATCH"*)
                . "$SCRIPT_DIR/lib_xmlmock.sh"
                xmlmock_trunc_out "\$@"
                exit 0
                ;;
        esac
    done
fi
if [ "\${1:-}" = "ed" ]; then
    [ -n "\${XML_ED_LOG:-}" ] && echo "xml \$*" >> "\$XML_ED_LOG"
    if [ "\${MOCK_FAIL_XML_DNS_ED:-0}" = "1" ]; then
        case " \$* " in
            *dnsserver*) exit 1 ;;
        esac
    fi
fi
exec "$REAL_XMLSTARLET" "\$@"
EOF
    chmod +x "$MOCK_BIN/xml"
    [ "$rc" -eq 1 ] && [ -L "$d/resolv.conf" ] && [ "$(cat "$d/victim_rb")" = "DO_NOT_TOUCH_RB" ] \
        && grep -q 'Refusing resolv.conf rollback: .* is a symlink' "$LOG"
}

# ---------------------------------------------------------------- 18
# UNKNOWN and SAVED_UNVERIFIED both refuse blind resolv.conf rollback and skip DNS reload
t18() {
    # (a) UNKNOWN (post-mv hash mismatch)
    setup_sandbox t18a
    "$REAL_XMLSTARLET" ed -L -d "//system/dnsallowoverride" "$xml_file"
    printf 'nameserver 1.1.1.1\nsearch localdomain\n' > "$d/resolv.conf"
    cat > "$d/mnt/context.sh" <<'EOF'
ETH0_DNS="9.9.9.9"
EOF
    cat > "$MOCK_BIN/mv" <<EOF
#!/bin/sh
_mv_last=""
for _mv_a in "\$@"; do _mv_last="\$_mv_a"; done
case "\$_mv_last" in
    *config.xml)
        [ -n "\${MV_COUNT_FILE:-}" ] && echo 1 >> "\$MV_COUNT_FILE"
        printf '<corrupt' > "\$_mv_last"
        exit 0
        ;;
    *resolv.conf)
        [ -n "\${RESOLV_WRITE_COUNT_FILE:-}" ] && echo 1 >> "\$RESOLV_WRITE_COUNT_FILE"
        ;;
    *pfcontext.dns.pending)
        if [ "\${MOCK_FAIL_MV_DNS_PENDING:-0}" = "1" ]; then
            exit 1
        fi
        ;;
esac
exec "$REAL_MV" "\$@"
EOF
    chmod +x "$MOCK_BIN/mv"
    rc=0; run_sandbox || rc=$?
    cat > "$MOCK_BIN/mv" <<EOF
#!/bin/sh
_mv_last=""
for _mv_a in "\$@"; do _mv_last="\$_mv_a"; done
case "\$_mv_last" in
    *config.xml)
        [ -n "\${MV_COUNT_FILE:-}" ] && echo 1 >> "\$MV_COUNT_FILE"
        if [ "\${MOCK_FAIL_MV:-0}" = "1" ]; then
            exit 1
        fi
        ;;
    *resolv.conf)
        [ -n "\${RESOLV_WRITE_COUNT_FILE:-}" ] && echo 1 >> "\$RESOLV_WRITE_COUNT_FILE"
        ;;
    *pfcontext.dns.pending)
        if [ "\${MOCK_FAIL_MV_DNS_PENDING:-0}" = "1" ]; then
            exit 1
        fi
        ;;
esac
exec "$REAL_MV" "\$@"
EOF
    chmod +x "$MOCK_BIN/mv"
    [ "$rc" -eq 1 ] \
        && grep -Fxq "nameserver 9.9.9.9" "$d/resolv.conf" \
        && [ "$(count_lines "$DNS_RELOAD_LOG")" -eq 0 ] \
        && grep -q 'SKIPPED_UNKNOWN' "$LOG" || return 1

    # (b) SAVED_UNVERIFIED (config.cache is an unremovable non-empty directory)
    setup_sandbox t18b
    "$REAL_XMLSTARLET" ed -L -d "//system/dnsallowoverride" "$xml_file"
    printf 'nameserver 1.1.1.1\nsearch localdomain\n' > "$d/resolv.conf"
    mkdir -p "$d/config.cache/sub"
    cat > "$d/mnt/context.sh" <<'EOF'
ETH0_DNS="9.9.9.9"
EOF
    rc=0; run_sandbox || rc=$?
    rmdir "$d/config.cache/sub" "$d/config.cache" 2>/dev/null || true
    [ "$rc" -eq 1 ] \
        && grep -Fxq "nameserver 9.9.9.9" "$d/resolv.conf" \
        && [ "$(count_lines "$DNS_RELOAD_LOG")" -eq 0 ] \
        && grep -q 'SKIPPED_SAVED_UNVERIFIED' "$LOG"
}

# ---------------------------------------------------------------- 19
# Post-SIGKILL drift recovery on re-contextualization (both directions)
t19() {
    # (a) resolv.conf already has new DNS while config.xml still has old -> XML updated + DNS reload
    setup_sandbox t19a
    printf 'nameserver 9.9.9.9\nsearch localdomain\n' > "$d/resolv.conf"
    cat > "$d/mnt/context.sh" <<'EOF'
ETH0_DNS="9.9.9.9"
EOF
    run_sandbox || return 1
    [ "$(count_lines "$RESOLV_WRITE_COUNT_FILE")" -eq 0 ] \
        && [ "$(xsel '//system/dnsserver[1]' "$xml_file")" = "9.9.9.9" ] \
        && [ "$(count_lines "$DNS_RELOAD_LOG")" -eq 1 ] || return 1

    # (b) config.xml already has new DNS while resolv.conf is stale -> resolv.conf healed with 0 config.xml mv
    setup_sandbox t19b
    "$REAL_XMLSTARLET" ed -L -d "//system/dnsserver" -s "//system" -t elem -n "dnsserver" -v "9.9.9.9" "$xml_file"
    printf 'nameserver 1.1.1.1\nsearch localdomain\n' > "$d/resolv.conf"
    cat > "$d/mnt/context.sh" <<'EOF'
ETH0_DNS="9.9.9.9"
EOF
    run_sandbox || return 1
    [ "$(count_lines "$MV_COUNT_FILE")" -eq 0 ] \
        && [ "$(count_lines "$RESOLV_WRITE_COUNT_FILE")" -eq 1 ] \
        && grep -Fxq "nameserver 9.9.9.9" "$d/resolv.conf"
}

# ---------------------------------------------------------------- 20
# RED/GREEN: DNS reload failure sets TRANSIENT dns_reload_failed, skips pfctl toggle, persists pending
# reload across retry pass, then succeeds cleanly; XML ed failure rolls back resolv.conf
t20() {
    setup_sandbox t20a
    printf 'Disabled\n' > "$MOCK_PFCTL_STATE_FILE"
    echo "add" > "$PID"
    export PFCTX_DNS_RELOAD_CMD="$MOCK_BIN/dns_reload_hook"
    export MOCK_FAIL_DNS_RELOAD=1
    cat > "$d/mnt/context.sh" <<'EOF'
ETH0_DNS="9.9.9.9"
PFCTL="YES"
EOF
    rc=0; run_sandbox || rc=$?
    [ "$rc" -eq 1 ] \
        && [ -f "$PID" ] \
        && [ -f "$PFCTX_DNS_PENDING_FILE" ] \
        && [ "$(cat "$MOCK_PFCTL_STATE_FILE")" = "Disabled" ] \
        && ! grep -Fxq -- '-e' "$PFCTL_LOG" \
        && grep -q 'error_reason=dns_reload_failed' "$PFCTX_EVENT_DIR"/retry.* || return 1

    # Retry pass after reload fault clears: pending DNS reload MUST execute even though XML/resolv match!
    unset MOCK_FAIL_DNS_RELOAD
    reset_counters
    run_sandbox || return 1
    [ ! -f "$PID" ] \
        && [ ! -e "$PFCTX_DNS_PENDING_FILE" ] \
        && [ "$(cat "$MOCK_PFCTL_STATE_FILE")" = "Enabled" ] \
        && [ "$(count_lines "$DNS_RELOAD_LOG")" -eq 1 ] || return 1

    # Subsequent unchanged pass must not reload DNS again
    reset_counters
    run_sandbox || return 1
    [ "$(count_lines "$DNS_RELOAD_LOG")" -eq 0 ] || return 1

    setup_sandbox t20b
    printf 'nameserver 1.1.1.1\nsearch localdomain\n' > "$d/resolv.conf"
    orig_res_md5=$(file_md5 "$d/resolv.conf")
    export MOCK_FAIL_XML_DNS_ED=1
    cat > "$d/mnt/context.sh" <<'EOF'
ETH0_DNS="9.9.9.9"
EOF
    rc=0; run_sandbox || rc=$?
    [ "$rc" -eq 1 ] \
        && [ "$(file_md5 "$d/resolv.conf")" = "$orig_res_md5" ] \
        && [ "$(count_lines "$DNS_RELOAD_LOG")" -eq 0 ]
}

# ---------------------------------------------------------------- 21
# RED/GREEN: Write error on PFCTX_DNS_PENDING_FILE fails loudly BEFORE config.xml sync (no || true),
# rolls back resolv.conf, leaves XML unchanged, then recovers cleanly once writable
t21() {
    setup_sandbox t21
    printf 'nameserver 1.1.1.1\nsearch localdomain\n' > "$d/resolv.conf"
    orig_res_md5=$(file_md5 "$d/resolv.conf")
    orig_xml_md5=$(file_md5 "$xml_file")
    mkdir -p "$d/ro_pending"
    export PFCTX_DNS_PENDING_FILE="$d/ro_pending/pfcontext.dns.pending"
    export MOCK_FAIL_MV_DNS_PENDING=1
    cat > "$d/mnt/context.sh" <<'EOF'
ETH0_DNS="9.9.9.9 1.0.0.1"
EOF
    rc=0; run_sandbox || rc=$?
    unset MOCK_FAIL_MV_DNS_PENDING
    [ "$rc" -eq 1 ] \
        && [ "$(count_lines "$MV_COUNT_FILE")" -eq 0 ] \
        && [ "$(file_md5 "$xml_file")" = "$orig_xml_md5" ] \
        && [ "$(file_md5 "$d/resolv.conf")" = "$orig_res_md5" ] \
        && [ ! -e "$PFCTX_DNS_PENDING_FILE" ] \
        && grep -q 'error_reason=dns_pending_write_failed' "$PFCTX_EVENT_DIR"/retry.* || return 1

    reset_counters
    run_sandbox || return 1
    [ "$(xsel '//system/dnsserver[1]' "$xml_file")" = "9.9.9.9" ] \
        && [ "$(count_lines "$DNS_RELOAD_LOG")" -eq 1 ] \
        && [ ! -e "$PFCTX_DNS_PENDING_FILE" ]
}

# ---------------------------------------------------------------- 22
# RED: Symlink or directory at PFCTX_DNS_PENDING_FILE refused (PERMANENT, zero XML/OS mutation)
t22() {
    setup_sandbox t22a
    printf 'nameserver 1.1.1.1\nsearch localdomain\n' > "$d/resolv.conf"
    printf 'KEEP_ME\n' > "$d/victim"
    orig_xml_md5=$(file_md5 "$xml_file")
    orig_res_md5=$(file_md5 "$d/resolv.conf")
    ln -s "$d/victim" "$PFCTX_DNS_PENDING_FILE"
    cat > "$d/mnt/context.sh" <<'EOF'
ETH0_DNS="9.9.9.9"
EOF
    rc=0; run_sandbox || rc=$?
    [ "$rc" -eq 1 ] \
        && [ -L "$PFCTX_DNS_PENDING_FILE" ] \
        && [ "$(cat "$d/victim")" = "KEEP_ME" ] \
        && [ "$(count_lines "$MV_COUNT_FILE")" -eq 0 ] \
        && [ "$(file_md5 "$xml_file")" = "$orig_xml_md5" ] \
        && [ "$(file_md5 "$d/resolv.conf")" = "$orig_res_md5" ] \
        && grep -q 'error_reason=invalid_dns_pending_file' "$PFCTX_EVENT_DIR"/failed.* || return 1

    setup_sandbox t22b
    printf 'nameserver 1.1.1.1\nsearch localdomain\n' > "$d/resolv.conf"
    orig_xml_md5=$(file_md5 "$xml_file")
    mkdir -p "$PFCTX_DNS_PENDING_FILE"
    cat > "$d/mnt/context.sh" <<'EOF'
ETH0_DNS="9.9.9.9"
EOF
    rc=0; run_sandbox || rc=$?
    rmdir "$PFCTX_DNS_PENDING_FILE" 2>/dev/null || true
    [ "$rc" -eq 1 ] \
        && [ "$(count_lines "$MV_COUNT_FILE")" -eq 0 ] \
        && [ "$(file_md5 "$xml_file")" = "$orig_xml_md5" ] \
        && grep -q 'error_reason=invalid_dns_pending_file' "$PFCTX_EVENT_DIR"/failed.* || return 1

    # (c) FIFO special file at PFCTX_DNS_PENDING_FILE
    setup_sandbox t22c
    printf 'nameserver 1.1.1.1\nsearch localdomain\n' > "$d/resolv.conf"
    orig_xml_md5=$(file_md5 "$xml_file")
    mkfifo "$PFCTX_DNS_PENDING_FILE"
    cat > "$d/mnt/context.sh" <<'EOF'
ETH0_DNS="9.9.9.9"
EOF
    rc=0; run_sandbox || rc=$?
    rm -f "$PFCTX_DNS_PENDING_FILE" 2>/dev/null || true
    [ "$rc" -eq 1 ] \
        && [ "$(count_lines "$MV_COUNT_FILE")" -eq 0 ] \
        && [ "$(file_md5 "$xml_file")" = "$orig_xml_md5" ] \
        && grep -q 'error_reason=invalid_dns_pending_file' "$PFCTX_EVENT_DIR"/failed.*
}

# ---------------------------------------------------------------- 23
# RED/GREEN: SIGKILL after config.xml mv AND mid-reload-iface.sh preserve PFCTX_DNS_PENDING_FILE;
# next UNCHANGED run completes deferred DNS reload; post-SAVED pending tampering never rolls back live DNS
t23() {
    # (a) SIGKILL immediately after config.xml commit (before reload-iface.sh)
    setup_sandbox t23a
    : > "$PFCTX_CONFIG_CACHE"
    cat > "$d/mnt/context.sh" <<'EOF'
ETH0_DNS="9.9.9.9 1.0.0.1"
EOF
    export MOCK_SIGKILL_AFTER_CACHE_RM=1
    rc=0; run_sandbox || rc=$?
    unset MOCK_SIGKILL_AFTER_CACHE_RM
    [ "$rc" -eq 137 ] \
        && [ "$(xsel '//system/dnsserver[1]' "$xml_file")" = "9.9.9.9" ] \
        && [ -f "$PFCTX_DNS_PENDING_FILE" ] \
        && [ "$(count_lines "$DNS_RELOAD_LOG")" -eq 0 ] || return 1

    reset_counters
    run_sandbox || return 1
    [ "$(count_lines "$MV_COUNT_FILE")" -eq 0 ] \
        && [ "$(count_lines "$DNS_RELOAD_LOG")" -eq 1 ] \
        && grep -Fxq "system_resolvconf_generate(false)" "$DNS_RELOAD_LOG" \
        && [ ! -e "$PFCTX_DNS_PENDING_FILE" ] || return 1

    reset_counters
    run_sandbox || return 1
    [ "$(count_lines "$MV_COUNT_FILE")" -eq 0 ] \
        && [ "$(count_lines "$DNS_RELOAD_LOG")" -eq 0 ] || return 1

    # (b) SIGKILL inside reload-iface.sh right after system_resolvconf_generate() before pending clear
    setup_sandbox t23b
    cat > "$d/mnt/context.sh" <<'EOF'
ETH0_DNS="9.9.9.9"
EOF
    export MOCK_SIGKILL_ON_SYS_RESOLV=1
    rc=0; run_sandbox || rc=$?
    unset MOCK_SIGKILL_ON_SYS_RESOLV
    [ "$rc" -eq 137 ] \
        && [ -f "$PFCTX_DNS_PENDING_FILE" ] \
        && [ "$(count_lines "$DNS_RELOAD_LOG")" -eq 1 ] || return 1

    reset_counters
    run_sandbox || return 1
    [ "$(count_lines "$MV_COUNT_FILE")" -eq 0 ] \
        && [ "$(count_lines "$DNS_RELOAD_LOG")" -eq 1 ] \
        && [ ! -e "$PFCTX_DNS_PENDING_FILE" ] || return 1

    # (c) Post-SAVED pending marker tampering must fail WITHOUT rolling back saved live resolv.conf
    setup_sandbox t23c
    printf 'nameserver 1.1.1.1\nsearch localdomain\n' > "$d/resolv.conf"
    printf 'KEEP_VICTIM\n' > "$d/victim_post_saved"
    : > "$PFCTX_CONFIG_CACHE"
    cat > "$d/mnt/context.sh" <<'EOF'
ETH0_DNS="9.9.9.9"
EOF
    export MOCK_SYMLINK_PENDING_AFTER_CACHE_RM="$d/victim_post_saved"
    rc=0; run_sandbox || rc=$?
    unset MOCK_SYMLINK_PENDING_AFTER_CACHE_RM
    [ "$rc" -eq 1 ] \
        && [ "$(xsel '//system/dnsserver[1]' "$xml_file")" = "9.9.9.9" ] \
        && grep -Fxq "nameserver 9.9.9.9" "$d/resolv.conf" \
        && [ "$(cat "$d/victim_post_saved")" = "KEEP_VICTIM" ] \
        && grep -q 'SKIPPED_SAVED' "$LOG" \
        && ! grep -q 'Recovering' "$LOG"
}

# ---------------------------------------------------------------- 24
# Pre-existing PFCTX_DNS_PENDING_FILE still triggers DNS reload during a SAVED non-DNS update
t24() {
    setup_sandbox t24
    "$REAL_XMLSTARLET" ed -L -d "//system/dnsserver" \
        -s "//system" -t elem -n "dnsserver" -v "9.9.9.9" "$xml_file"
    printf 'nameserver 9.9.9.9\nsearch localdomain\n' > "$d/resolv.conf"
    printf 'pending=1\n' > "$PFCTX_DNS_PENDING_FILE"
    cat > "$d/mnt/context.sh" <<'EOF'
SET_HOSTNAME="saved-non-dns-host"
ETH0_DNS="9.9.9.9"
EOF
    run_sandbox || return 1
    [ "$(xsel '//system/hostname' "$xml_file")" = "saved-non-dns-host" ] \
        && [ "$(count_lines "$DNS_RELOAD_LOG")" -eq 1 ] \
        && [ ! -e "$PFCTX_DNS_PENDING_FILE" ] || return 1

    reset_counters
    run_sandbox || return 1
    [ "$(count_lines "$MV_COUNT_FILE")" -eq 0 ] \
        && [ "$(count_lines "$DNS_RELOAD_LOG")" -eq 0 ]
}

# ---------------------------------------------------------------- 25
# RC_RELOAD_ALL=YES lifecycle: failure retains PFCTX_DNS_PENDING_FILE for retry; success clears it
t25() {
    # (a) A failed full reload remains required even if the next context omits its flag.
    setup_sandbox t25a
    cat > "$d/mnt/context.sh" <<'EOF'
RC_RELOAD_ALL="YES"
ETH0_DNS="9.9.9.9"
EOF
    export MOCK_FAIL_RELOAD_ALL=1
    rc=0; run_sandbox || rc=$?
    unset MOCK_FAIL_RELOAD_ALL
    [ "$rc" -eq 1 ] \
        && [ -f "$PFCTX_DNS_PENDING_FILE" ] \
        && [ "$(count_lines "$DNS_RELOAD_LOG")" -eq 0 ] || return 1

    cat > "$d/mnt/context.sh" <<'EOF'
ETH0_DNS="9.9.9.9"
EOF
    reset_counters
    run_sandbox || return 1
    [ "$(count_lines "$RELOAD_ALL_COUNT_FILE")" -eq 1 ] \
        && [ "$(count_lines "$DNS_RELOAD_LOG")" -eq 0 ] \
        && [ ! -e "$PFCTX_DNS_PENDING_FILE" ] || return 1

    # (b) restartallwan failure inside RC_RELOAD_ALL keeps pending marker; RC_RELOAD_ALL recovery clears it
    setup_sandbox t25b
    cat > "$d/mnt/context.sh" <<'EOF'
RC_RELOAD_ALL="YES"
ETH0_DNS="9.9.9.9"
EOF
    export MOCK_FAIL_RESTARTALLWAN=1
    rc=0; run_sandbox || rc=$?
    unset MOCK_FAIL_RESTARTALLWAN
    [ "$rc" -eq 1 ] && [ -f "$PFCTX_DNS_PENDING_FILE" ] || return 1

    reset_counters
    run_sandbox || return 1
    [ "$(count_lines "$RELOAD_ALL_COUNT_FILE")" -eq 1 ] \
        && [ "$(count_lines "$DNS_RELOAD_LOG")" -eq 0 ] \
        && [ ! -e "$PFCTX_DNS_PENDING_FILE" ]
}

# ---------------------------------------------------------------- 26
# RED/GREEN: Failure removing PFCTX_DNS_PENDING_FILE is never suppressed (no || true),
# skips PFCTL toggle, classifies TRANSIENT dns_pending_clear_failed, then recovers on retry
t26() {
    for mode in normal reload_all; do
        setup_sandbox "t26_${mode}"
        printf 'Disabled\n' > "$MOCK_PFCTL_STATE_FILE"
        if [ "$mode" = "normal" ]; then
            cat > "$d/mnt/context.sh" <<'EOF'
ETH0_DNS="9.9.9.9"
PFCTL="YES"
EOF
        else
            cat > "$d/mnt/context.sh" <<'EOF'
RC_RELOAD_ALL="YES"
ETH0_DNS="9.9.9.9"
PFCTL="YES"
EOF
        fi
        export MOCK_FAIL_RM_DNS_PENDING=1
        rc=0; run_sandbox || rc=$?
        unset MOCK_FAIL_RM_DNS_PENDING
        [ "$rc" -eq 1 ] \
            && [ -f "$PFCTX_DNS_PENDING_FILE" ] \
            && [ "$(cat "$MOCK_PFCTL_STATE_FILE")" = "Disabled" ] \
            && ! grep -Fxq -- '-e' "$PFCTL_LOG" \
            && grep -q 'error_reason=dns_pending_clear_failed' "$PFCTX_EVENT_DIR"/retry.* || return 1

        reset_counters
        run_sandbox || return 1
        [ ! -e "$PFCTX_DNS_PENDING_FILE" ] \
            && [ "$(cat "$MOCK_PFCTL_STATE_FILE")" = "Enabled" ] \
            && grep -Fxq -- '-e' "$PFCTL_LOG" || return 1
    done
    return 0
}

# ---------------------------------------------------------------- 27
# RED: Missing PHP dependencies (inc dir, interfaces.inc, gwlb.inc, php binary, missing API fn)
# fail loudly and retain PFCTX_DNS_PENDING_FILE (zero false success)
t27() {
    # (a) Missing PFCTX_PFSENSE_INC_DIR when explicitly set or PFCTX_REQUIRE_DNS_RELOAD=1
    setup_sandbox t27a
    export PFCTX_PFSENSE_INC_DIR="$d/no_such_inc"
    export PFCTX_REQUIRE_DNS_RELOAD=1
    cat > "$d/mnt/context.sh" <<'EOF'
ETH0_DNS="9.9.9.9"
EOF
    rc=0; run_sandbox || rc=$?
    [ "$rc" -eq 1 ] \
        && [ -f "$PFCTX_DNS_PENDING_FILE" ] \
        && grep -q 'error_reason=dns_reload_failed' "$PFCTX_EVENT_DIR"/retry.* || return 1

    # (b) Partial /etc/inc missing interfaces.inc, gwlb.inc, or service-utils.inc
    for missing_mod in interfaces.inc gwlb.inc service-utils.inc; do
        setup_sandbox "t27_${missing_mod}"
        _pinc="$d/partial_inc"
        mkdir -p "$_pinc"
        cp "$INC_DIR"/*.inc "$_pinc/"
        rm -f "$_pinc/$missing_mod"
        export PFCTX_PFSENSE_INC_DIR="$_pinc"
        cat > "$d/mnt/context.sh" <<'EOF'
ETH0_DNS="9.9.9.9"
EOF
        rc=0; run_sandbox || rc=$?
        [ "$rc" -eq 1 ] \
            && [ -f "$PFCTX_DNS_PENDING_FILE" ] \
            && grep -q "missing required pfSense PHP include(s).*$missing_mod" "$LOG" \
            && ! grep -q 'pfSense DNS services synchronized' "$LOG" || return 1
    done

    # (d) Missing/non-executable PHP binary & bare command name lookup via PATH
    setup_sandbox t27d
    export PFCTX_DNS_PHP_BIN="$d/no_such_php"
    cat > "$d/mnt/context.sh" <<'EOF'
ETH0_DNS="9.9.9.9"
EOF
    rc=0; run_sandbox || rc=$?
    [ "$rc" -eq 1 ] && [ -f "$PFCTX_DNS_PENDING_FILE" ] \
        && grep -q 'PHP binary not found' "$LOG" || return 1

    export PFCTX_DNS_PHP_BIN="php"
    reset_counters
    run_sandbox || return 1
    [ ! -e "$PFCTX_DNS_PENDING_FILE" ] \
        && grep -Fxq "system_resolvconf_generate(false)" "$DNS_RELOAD_LOG" || return 1

    # (e) Missing API function inside loaded PHP include (system_resolvconf_generate / is_service_running)
    for fn_spec in "system.inc:system_resolvconf_generate" "service-utils.inc:is_service_running"; do
        _fn_mod="${fn_spec%%:*}"
        _fn_name="${fn_spec#*:}"
        setup_sandbox "t27e_${_fn_mod}"
        _finc="$d/fn_missing_inc"
        mkdir -p "$_finc"
        cp "$INC_DIR"/*.inc "$_finc/"
        printf '<?php\n' > "$_finc/$_fn_mod"
        export PFCTX_PFSENSE_INC_DIR="$_finc"
        cat > "$d/mnt/context.sh" <<'EOF'
ETH0_DNS="9.9.9.9"
EOF
        rc=0; run_sandbox || rc=$?
        [ "$rc" -eq 1 ] && [ -f "$PFCTX_DNS_PENDING_FILE" ] \
            && grep -q "missing required pfSense DNS API function: ${_fn_name}" "$LOG" || return 1
    done
    return 0
}

# ---------------------------------------------------------------- 28
# RED: Strict pfSense API return-code & service-state validation (false/null/1 and stopped daemon)
# prevent false success via (int)false===0 and retain PFCTX_DNS_PENDING_FILE
t28() {
    # (a) system_resolvconf_generate & services_dnsmasq_configure returning false or null MUST fail
    for badret in false null; do
        setup_sandbox "t28_sys_${badret}"
        export MOCK_RET_SYS_RESOLV="$badret"
        cat > "$d/mnt/context.sh" <<'EOF'
ETH0_DNS="9.9.9.9"
EOF
        rc=0; run_sandbox || rc=$?
        unset MOCK_RET_SYS_RESOLV
        [ "$rc" -eq 1 ] && [ -f "$PFCTX_DNS_PENDING_FILE" ] \
            && ! grep -q 'pfSense DNS services synchronized' "$LOG" || return 1

        setup_sandbox "t28_dm_${badret}"
        "$REAL_XMLSTARLET" ed -L -s "//pfsense" -t elem -n "dnsmasq" -v "" -s "//dnsmasq" -t elem -n "enable" -v "" "$xml_file"
        export MOCK_RET_DNSMASQ="$badret"
        cat > "$d/mnt/context.sh" <<'EOF'
ETH0_DNS="9.9.9.9"
EOF
        rc=0; run_sandbox || rc=$?
        unset MOCK_RET_DNSMASQ
        [ "$rc" -eq 1 ] && [ -f "$PFCTX_DNS_PENDING_FILE" ] \
            && ! grep -q 'pfSense DNS services synchronized' "$LOG" || return 1
    done

    # (b) services_unbound_configure returning false fails loudly
    setup_sandbox t28_ub_false
    "$REAL_XMLSTARLET" ed -L -s "//pfsense" -t elem -n "unbound" -v "" -s "//unbound" -t elem -n "enable" -v "" -s "//unbound" -t elem -n "forwarding" -v "" "$xml_file"
    export MOCK_RET_UNBOUND=false
    cat > "$d/mnt/context.sh" <<'EOF'
ETH0_DNS="9.9.9.9"
EOF
    rc=0; run_sandbox || rc=$?
    unset MOCK_RET_UNBOUND
    [ "$rc" -eq 1 ] && [ -f "$PFCTX_DNS_PENDING_FILE" ] || return 1

    # (c) Stopped unbound / dnsmasq caught via is_service_running() === false, and delayed dnsmasq startup succeeds
    for svc in unbound dnsmasq; do
        setup_sandbox "t28_svc_${svc}"
        if [ "$svc" = "unbound" ]; then
            "$REAL_XMLSTARLET" ed -L -s "//pfsense" -t elem -n "unbound" -v "" -s "//unbound" -t elem -n "enable" -v "" -s "//unbound" -t elem -n "forwarding" -v "" "$xml_file"
        else
            "$REAL_XMLSTARLET" ed -L -s "//pfsense" -t elem -n "dnsmasq" -v "" -s "//dnsmasq" -t elem -n "enable" -v "" "$xml_file"
        fi
        export MOCK_SERVICE_RUNNING="none"
        cat > "$d/mnt/context.sh" <<'EOF'
ETH0_DNS="9.9.9.9"
EOF
        rc=0; run_sandbox || rc=$?
        unset MOCK_SERVICE_RUNNING
        [ "$rc" -eq 1 ] && [ -f "$PFCTX_DNS_PENDING_FILE" ] \
            && ! grep -q 'pfSense DNS services synchronized' "$LOG" || return 1
    done

    # Retry succeeds once delayed dnsmasq daemon passes is_service_running() on 2nd check
    export MOCK_SERVICE_DELAY_FILE="$d/dm_delay.flag"
    reset_counters
    run_sandbox || return 1
    [ ! -e "$PFCTX_DNS_PENDING_FILE" ] \
        && [ -f "$d/dm_delay.flag" ] \
        && grep -Fxq "services_dnsmasq_configure(false)" "$DNS_RELOAD_LOG" \
        && grep -q 'pfSense DNS services synchronized' "$LOG"
}

# ---------------------------------------------------------------- 29
# RED/GREEN: Post-reload DNS verification detects stale/overwritten resolv.conf even when PHP/RC_RELOAD_ALL returns 0
t29() {
    # (a) PHP returns 0 after clobbering resolv.conf -> dns_verify_failed, retains pending marker, heals on retry
    setup_sandbox t29a
    export MOCK_CORRUPT_RESOLV_ON_RELOAD=1
    cat > "$d/mnt/context.sh" <<'EOF'
ETH0_DNS="9.9.9.9"
EOF
    rc=0; run_sandbox || rc=$?
    unset MOCK_CORRUPT_RESOLV_ON_RELOAD
    [ "$rc" -eq 1 ] \
        && [ -f "$PFCTX_DNS_PENDING_FILE" ] \
        && grep -q 'error_reason=dns_verify_failed' "$PFCTX_EVENT_DIR"/retry.* || return 1

    reset_counters
    run_sandbox || return 1
    [ ! -e "$PFCTX_DNS_PENDING_FILE" ] \
        && grep -Fxq "nameserver 9.9.9.9" "$d/resolv.conf" || return 1

    # (b) RC_RELOAD_ALL=YES where restartallwan overwrote resolv.conf with stale IP -> dns_verify_failed
    setup_sandbox t29b
    export MOCK_CORRUPT_RESOLV_ON_WAN=1
    cat > "$d/mnt/context.sh" <<'EOF'
RC_RELOAD_ALL="YES"
ETH0_DNS="9.9.9.9"
EOF
    rc=0; run_sandbox || rc=$?
    unset MOCK_CORRUPT_RESOLV_ON_WAN
    [ "$rc" -eq 1 ] \
        && [ -f "$PFCTX_DNS_PENDING_FILE" ] \
        && grep -q 'error_reason=dns_verify_failed' "$PFCTX_EVENT_DIR"/retry.*
}

# ---------------------------------------------------------------- 30
# NOT_SAVED cleans newly created write-ahead pending marker (no leak), while preserving pre-existing marker
t30() {
    # (a) Fresh pending marker created before sync-conf.sh is cleaned on NOT_SAVED (MOCK_FAIL_MV=1)
    setup_sandbox t30a
    cat > "$d/mnt/context.sh" <<'EOF'
ETH0_DNS="9.9.9.9"
EOF
    export MOCK_FAIL_MV=1
    rc=0; run_sandbox || rc=$?
    unset MOCK_FAIL_MV
    [ "$rc" -eq 1 ] && [ ! -e "$PFCTX_DNS_PENDING_FILE" ] || return 1

    # (b) Pre-existing pending marker from an earlier interrupted run is PRESERVED on NOT_SAVED
    setup_sandbox t30b
    printf 'pending=1\nfrom=prior\n' > "$PFCTX_DNS_PENDING_FILE"
    cat > "$d/mnt/context.sh" <<'EOF'
ETH0_DNS="9.9.9.9"
EOF
    export MOCK_FAIL_MV=1
    rc=0; run_sandbox || rc=$?
    unset MOCK_FAIL_MV
    [ "$rc" -eq 1 ] && [ -f "$PFCTX_DNS_PENDING_FILE" ]
}

# ---------------------------------------------------------------- 31
# Idempotency + preservation of third-party DNS XML settings across retry + active service-utils verification
t31() {
    setup_sandbox t31
    _sinc="$d/svc_inc"
    mkdir -p "$_sinc"
    cp "$INC_DIR"/*.inc "$_sinc/"
    cat > "$_sinc/service-utils.inc" <<'EOF'
<?php
function is_service_running($service, $ps = "") {
    return getenv('MOCK_SERVICE_RUNNING') === $service;
}
EOF
    "$REAL_XMLSTARLET" ed -L \
        -s "//system" -t elem -n "dnslocalhost" -v "remote" \
        -s "//system" -t elem -n "dns1gw" -v "WANGW" \
        -s "//pfsense" -t elem -n "dhcpd" -v "" \
        -s "//dhcpd" -t elem -n "lan" -v "" \
        -s "//dhcpd/lan" -t elem -n "dnsserver" -v "192.168.10.2" \
        -s "//pfsense" -t elem -n "unbound" -v "" \
        -s "//unbound" -t elem -n "enable" -v "" \
        -s "//unbound" -t elem -n "forwarding" -v "" \
        "$xml_file"
    export PFCTX_PFSENSE_INC_DIR="$_sinc"
    export MOCK_FAIL_UNBOUND=1
    cat > "$d/mnt/context.sh" <<'EOF'
ETH0_DNS="9.9.9.9 1.0.0.1"
EOF
    rc=0; run_sandbox || rc=$?
    unset MOCK_FAIL_UNBOUND
    [ "$rc" -eq 1 ] && [ -f "$PFCTX_DNS_PENDING_FILE" ] || return 1

    export MOCK_SERVICE_RUNNING="unbound"
    reset_counters
    run_sandbox || return 1
    [ ! -e "$PFCTX_DNS_PENDING_FILE" ] \
        && grep -Fxq "services_unbound_configure(false)" "$DNS_RELOAD_LOG" \
        && [ "$(xcount '//system/dnsallowoverride' "$xml_file")" -eq 1 ] \
        && [ "$(xsel '//system/dnslocalhost' "$xml_file")" = "remote" ] \
        && [ "$(xsel '//system/dns1gw' "$xml_file")" = "WANGW" ] \
        && [ "$(xsel '//dhcpd/lan/dnsserver' "$xml_file")" = "192.168.10.2" ] || return 1

    reset_counters
    run_sandbox || return 1
    [ "$(count_lines "$RESOLV_WRITE_COUNT_FILE")" -eq 0 ] \
        && [ "$(count_lines "$MV_COUNT_FILE")" -eq 0 ] \
        && [ "$(count_lines "$DNS_RELOAD_LOG")" -eq 0 ]
}

# ---------------------------------------------------------------- 32
# D-14 RED/GREEN: semantically equivalent IPv6 in XML & resolv.conf is idempotent (0 writes/reloads)
# and invalid SET_HOSTNAME is rejected fail-closed (PERMANENT invalid_hostname)
t32() {
    # (a) Uncompressed IPv6 in XML + resolv.conf matches canonical IPv6 idempotently
    setup_sandbox t32a
    "$REAL_XMLSTARLET" ed -L -d "//system/dnsserver" \
        -s "//system" -t elem -n "dnsserver" -v "2001:4860:4860:0000:0000:0000:0000:8888" \
        "$xml_file"
    printf 'nameserver 2001:4860:4860:0000:0000:0000:0000:8888\nsearch localdomain\n' > "$d/resolv.conf"
    cat > "$d/mnt/context.sh" <<'EOF'
ETH0_DNS="2001:4860:4860::8888"
EOF
    reset_counters
    run_sandbox || return 1
    [ "$(count_lines "$MV_COUNT_FILE")" -eq 0 ] \
        && [ "$(count_lines "$RESOLV_WRITE_COUNT_FILE")" -eq 0 ] \
        && [ "$(count_lines "$DNS_RELOAD_LOG")" -eq 0 ] || return 1

    # (b) Invalid SET_HOSTNAME with spaces/bad chars rejected fail-closed (PERMANENT)
    setup_sandbox t32b
    orig_hn=$(xsel "//system/hostname" "$xml_file")
    cat > "$d/mnt/context.sh" <<'EOF'
SET_HOSTNAME="bad host name!"
EOF
    rc=0; run_sandbox || rc=$?
    [ "$rc" -eq 1 ] \
        && [ "$(xsel "//system/hostname" "$xml_file")" = "$orig_hn" ] \
        && [ "$(count_lines "$MV_COUNT_FILE")" -eq 0 ] \
        && grep -q 'error_reason=invalid_hostname' "$PFCTX_EVENT_DIR"/failed.*
}

# ---------------------------------------------------------------- 33
# O2 TDD (H3): empty <dnsserver/>, spaces/newlines in <domain>/<dnsserver>, non-default
# unbound/dnsmasq port & interface, and fail-closed on truncated xml sel output
_t33_ns() {
    # shellcheck disable=SC2016 # Arguments are expanded inside the child sh -c invocation.
    env PATH="$MOCK_BIN:$PATH" sh -c '. "$1"; . "$2"; shift 2; "$@"' \
        _ "$d/modules/lock.sh" "$d/modules/net-state.sh" "$@"
}

_t33_ns_trunc() {
    _tn_m="$1"; _tn_o="$2"; shift 2
    # shellcheck disable=SC2016 # Arguments are expanded inside the child sh -c invocation.
    env PATH="$MOCK_BIN:$PATH" MOCK_XML_SEL_TRUNC_MATCH="$_tn_m" MOCK_XML_SEL_TRUNC_OUT="$_tn_o" \
        sh -c '. "$1"; . "$2"; shift 2; "$@"' \
        _ "$d/modules/lock.sh" "$d/modules/net-state.sh" "$@"
}

t33() {
    # (a) Empty <dnsserver/> + padded/newline <dnsserver> and <domain>
    setup_sandbox t33a
    _t33_nl='
'
    "$REAL_XMLSTARLET" ed -L -d "//system/dnsserver" -d "//system/dnsallowoverride" \
        -u "//system/domain" -v "  corp.example.local${_t33_nl}" \
        "$xml_file" || return 1
    # 0 <dnsserver> elements must succeed (rc=0) with empty stdout (not treated as xml error)
    _t33_zero=$(_t33_ns pfctx_dns_xml_read_servers "$xml_file") || return 1
    [ -z "$_t33_zero" ] || return 1

    "$REAL_XMLSTARLET" ed -L \
        -s "//system" -t elem -n "dnsserver" -v "9.9.9.9" \
        -s "//system" -t elem -n "dnsserver" -v "" \
        -s "//system" -t elem -n "dnsserver" -v " 1.1.1.1${_t33_nl}" \
        "$xml_file" || return 1
    _t33_rd=$(_t33_ns pfctx_dns_xml_read_servers "$xml_file") || return 1
    [ "$_t33_rd" = "9.9.9.9 1.1.1.1" ] || return 1
    cat > "$d/mnt/context.sh" <<'EOF'
ETH0_DNS="9.9.9.9 1.1.1.1"
EOF
    run_sandbox || return 1
    [ "$(xcount '//system/dnsserver' "$xml_file")" -eq 2 ] \
        && [ "$(xsel '//system/dnsserver[1]' "$xml_file")" = "9.9.9.9" ] \
        && [ "$(xsel 'string-length(//system/dnsserver[1])' "$xml_file")" = "7" ] \
        && [ "$(xsel '//system/dnsserver[2]' "$xml_file")" = "1.1.1.1" ] \
        && [ "$(xsel 'string-length(//system/dnsserver[2])' "$xml_file")" = "7" ] \
        && grep -Fxq "nameserver 9.9.9.9" "$d/resolv.conf" \
        && grep -Fxq "nameserver 1.1.1.1" "$d/resolv.conf" \
        && grep -Fxq "search corp.example.local" "$d/resolv.conf" || return 1
    reset_counters
    run_sandbox || return 1
    [ "$(count_lines "$MV_COUNT_FILE")" -eq 0 ] \
        && [ "$(count_lines "$RESOLV_WRITE_COUNT_FILE")" -eq 0 ] \
        && [ "$(count_lines "$DNS_RELOAD_LOG")" -eq 0 ] || return 1

    # (b) Unbound on non-53 port with <edns/> + dnsmasq without lo0 -> no 127.0.0.1, edns0 kept;
    # adding lo0 to dnsmasq/interface -> 127.0.0.1 & ::1 included.
    setup_sandbox t33b
    "$REAL_XMLSTARLET" ed -L -d "//system/dnsallowoverride" \
        -s "//pfsense" -t elem -n "unbound" -v "" \
        -s "//unbound" -t elem -n "enable" -v "" \
        -s "//unbound" -t elem -n "edns" -v "" \
        -s "//unbound" -t elem -n "port" -v "5353" \
        -s "//unbound" -t elem -n "active_interface" -v "all" \
        -s "//pfsense" -t elem -n "dnsmasq" -v "" \
        -s "//dnsmasq" -t elem -n "enable" -v "" \
        -s "//dnsmasq" -t elem -n "port" -v "53" \
        -s "//dnsmasq" -t elem -n "interface" -v "lan" \
        "$xml_file" || return 1
    _t33_out=$(_t33_ns pfctx_dns_render_resolvconf "$xml_file" "9.9.9.9" "$d/var_etc") || return 1
    ! printf '%s\n' "$_t33_out" | grep -Fxq "nameserver 127.0.0.1" \
        && printf '%s\n' "$_t33_out" | grep -Fxq "nameserver 9.9.9.9" \
        && printf '%s\n' "$_t33_out" | grep -Fxq "options edns0" || return 1

    "$REAL_XMLSTARLET" ed -L -u "//dnsmasq/interface" -v "lan,lo0" "$xml_file" || return 1
    _t33_out2=$(_t33_ns pfctx_dns_render_resolvconf "$xml_file" "9.9.9.9" "$d/var_etc") || return 1
    printf '%s\n' "$_t33_out2" | grep -Fxq "nameserver 127.0.0.1" \
        && printf '%s\n' "$_t33_out2" | grep -Fxq "nameserver ::1" || return 1

    # (c) Truncated xml sel output (rc=0) fails closed in render_resolvconf, xml_read_servers, xml_update_servers.
    _t33_r1=0
    _t33_ns_trunc "dnsallowoverride" "0{FS}0" \
        pfctx_dns_render_resolvconf "$xml_file" "9.9.9.9" "$d/var_etc" >/dev/null || _t33_r1=$?
    [ "$_t33_r1" -eq 1 ] || return 1

    _t33_r2=0
    _t33_ns_trunc "dnsserver" "1 2" \
        pfctx_dns_xml_read_servers "$xml_file" >/dev/null || _t33_r2=$?
    [ "$_t33_r2" -eq 1 ] || return 1

    _t33_r3=0
    _t33_ns_trunc "dnsserver" "1 2" \
        pfctx_dns_xml_update_servers "$xml_file" "9.9.9.9" >/dev/null || _t33_r3=$?
    [ "$_t33_r3" -eq 1 ] || return 1

    # Sentinel present, but record count (1) mismatches declared count (2) -> fail closed
    _t33_r4=0
    _t33_ns_trunc "dnsserver" "1 2{RS}9.9.9.9{RS}END" \
        pfctx_dns_xml_read_servers "$xml_file" >/dev/null || _t33_r4=$?
    [ "$_t33_r4" -eq 1 ] || return 1

    # Former delimiter text is ordinary XML text now (delimiters are per-load random tokens): port "53@PFCTX_F@lo0"
    # is simply not 53, so no loopback; render succeeds and fields never shift.
    "$REAL_XMLSTARLET" ed -L -u "//dnsmasq/interface" -v "lan" \
        -u "//dnsmasq/port" -v "53@PFCTX_F@lo0" "$xml_file" || return 1
    _t33_r5=0
    _t33_out5=$(_t33_ns pfctx_dns_render_resolvconf "$xml_file" "9.9.9.9" "$d/var_etc") || _t33_r5=$?
    [ "$_t33_r5" -eq 0 ] \
        && ! printf '%s\n' "$_t33_out5" | grep -Fxq "nameserver 127.0.0.1" \
        && printf '%s\n' "$_t33_out5" | grep -Fxq "nameserver 9.9.9.9" || return 1
    # Domain ending in "@PFCTX_F" (old delimiter prefix) must be kept verbatim in the search line.
    "$REAL_XMLSTARLET" ed -L -u "//system/domain" -v "corp.example@PFCTX_F" "$xml_file" || return 1
    _t33_out6=$(_t33_ns pfctx_dns_render_resolvconf "$xml_file" "9.9.9.9" "$d/var_etc") || return 1
    printf '%s\n' "$_t33_out6" | grep -Fxq "search corp.example@PFCTX_F" || return 1

    # Extra FS delimiter in mocked policy output (11 FS instead of 10) must fail closed
    _t33_r6=0
    _t33_ns_trunc "dnsallowoverride" "0{FS}1{FS}0{FS}0{FS}{FS}53{FS}lo0{FS}lan{FS}{FS}{FS}dom{FS}END" \
        pfctx_dns_render_resolvconf "$xml_file" "9.9.9.9" "$d/var_etc" >/dev/null || _t33_r6=$?
    [ "$_t33_r6" -eq 1 ]
}

# run_case() and skip_case() come from lib_common.sh. The cases share state, so they run one by one.
# shellcheck disable=SC2034 # Read by run_case() in lib_common.sh.
PFCTX_CASE_JOBS=1

run_case 1  "Приоритет ETHx_DNS над ETHERNETx_DNS в пределах одного интерфейса" t01
run_case 2  "Пробельный ETHx_DNS (фоллбэк на ETHERNETx_DNS) и пустой DNS как строгий no-op" t02
run_case 3  "Межинтерфейсный приоритет DNS: WAN (wan) перед LAN/OPT и прочими NIC" t03
run_case 4  "Сохранение 3 и 4 DNS-серверов в исходном порядке без потери средних записей" t04
run_case 5  "Дедупликация DNS внутри и между интерфейсами с сохранением первого вхождения" t05
run_case 6  "Ограничение числа DNS до PFCTX_MAX_DNS_SERVERS=4 с WARN и идемпотентным повтором" t06
run_case 7  "Поддержка валидных IPv6 и смешанных IPv4+IPv6 DNS-серверов" t07
run_case 8  "RED: отклонение невалидных DNS (включая 5-й токен) ДО изменений XML/OS (PERMANENT)" t08
run_case 9  "Unbound в режиме резолвера (<edns/>): 127.0.0.1/::1, search, edns0, без перезапуска Unbound" t09
run_case 10 "Unbound в режиме forwarding: вызов system_resolvconf_generate и services_unbound_configure" t10
run_case 11 "dnsmasq: переконфигурация с учётом no_system_dns, нестандартного порта и исключения lo0" t11
run_case 12 "Поведение dnslocalhost=local и dnslocalhost=remote в resolv.conf и config.xml" t12
run_case 13 "Динамические DHCP/PPP DNS (dnsallowoverride, nameserver_*, searchdomain_*) в resolv.conf" t13
run_case 14 "Сохранность сторонних DNS-настроек (dnsallowoverride, dnslocalhost, dns1gw/host, dhcpd)" t14
run_case 15 "Исключение лишних записей/перезапусков: повтор, RC_RELOAD_ALL=YES и DNS без restartallwan" t15
run_case 16 "Отказ сохранения XML (NOT_SAVED): откат resolv.conf (байты/права), затем штатное восстановление" t16
run_case 17 "Защита от перезаписи внешней правки resolv.conf и отказ при симлинке resolv.conf" t17
run_case 18 "Политика SAVED_UNVERIFIED/UNKNOWN: запрет слепого отката resolv.conf и перезапуска DNS" t18
run_case 19 "Восстановление после SIGKILL/расхождения (resolv.conf опережает config.xml и наоборот)" t19
run_case 20 "RED: сбой DNS-перезагрузки (TRANSIENT, сохранение PF/net.pid) и сбой XML-записи DNS" t20
run_case 21 "RED/GREEN: отказ записи PFCTX_DNS_PENDING_FILE блокирует sync XML с откатом resolv.conf и восстановлением" t21
run_case 22 "RED: отказ при симлинке или каталоге вместо PFCTX_DNS_PENDING_FILE (PERMANENT)" t22
run_case 23 "RED/GREEN: SIGKILL сразу после коммита config.xml сохраняет write-ahead pending и дожимает reload на повторе" t23
run_case 24 "Исполнение накопленного PFCTX_DNS_PENDING_FILE при SAVED не-DNS изменения и no-op после очистки" t24
run_case 25 "Жизненный цикл PFCTX_DNS_PENDING_FILE при RC_RELOAD_ALL=YES (сбой rc.reload_all, сбой restartallwan, успех)" t25
run_case 26 "RED/GREEN: сбой удаления PFCTX_DNS_PENDING_FILE не подавляется (без || true) на обычном пути и RC_RELOAD_ALL" t26
run_case 27 "RED: отсутствие PHP-зависимостей (inc dir, interfaces.inc, gwlb.inc, php, API) не даёт ложный успех" t27
run_case 28 "RED: строгая проверка возвратов pfSense API (false/null/1) и статуса демона (is_service_running)" t28
run_case 29 "RED/GREEN: пост-проверка фактического resolv.conf выявляет порчу/устаревание даже при rc=0" t29
run_case 30 "Политика NOT_SAVED: очистка нового write-ahead pending (без утечки) при сохранении старого pending" t30
run_case 31 "Идемпотентность и сохранность сторонних DNS-настроек при повторе с активным service-utils.inc" t31
run_case 32 "D-14: семантическая эквивалентность IPv6 DNS и валидация SET_HOSTNAME" t32
run_case 33 "O2 (H3): пустой <dnsserver/>, пробелы/\\n в <domain>/<dnsserver>, порты unbound/dnsmasq и отказ на усечённом xml sel" t33

echo "SUMMARY: PASS=$PASS_COUNT FAIL=$FAIL_COUNT SKIP=$SKIP_COUNT"
[ "$FAIL_COUNT" -eq 0 ]
