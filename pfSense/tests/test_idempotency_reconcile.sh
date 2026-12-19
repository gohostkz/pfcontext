#!/bin/sh
# Stage 5.3 (0.4.12): ContextOnly idempotency, zero redundant rebuilds/restarts/writes,
# ETHx/ETHERNETx deduplication, MAC-based multi-driver matching, runtime<->XML drift
# detection without net.pid, SIGKILL recovery without net.pid, and third-party/DHCP/VIP
# preservation (104 cases).
set -u

SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
# shellcheck source=tests/lib_common.sh
. "$SCRIPT_DIR/lib_common.sh"
# shellcheck source=tests/lib_netmock.sh
. "$SCRIPT_DIR/lib_netmock.sh"
REPO_DIR=$(CDPATH= cd -- "$SCRIPT_DIR/.." && pwd)
SRC_DIR="${PFCTX_SRC_DIR:-$REPO_DIR}"

CONTEXT_ONLY="$SRC_DIR/etc/context.d/ContextOnly"
QUEUE_RUNNER="$SRC_DIR/etc/context.d/modules/queue-runner.sh"
CHANGEPASS="$SRC_DIR/etc/phpshellsessions/ChangePassTool"
SYNC_CONF="$SRC_DIR/etc/context.d/modules/sync-conf.sh"
RELOAD_IFACE="$SRC_DIR/etc/context.d/modules/reload-iface.sh"
PFCTL_MOD="$SRC_DIR/etc/context.d/modules/pfctl.sh"
ADDSSHKEY="$SRC_DIR/etc/context.d/modules/addsshkey.sh"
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

for req in "$CONTEXT_ONLY" "$QUEUE_RUNNER" "$CHANGEPASS" "$SYNC_CONF" "$RELOAD_IFACE" "$PFCTL_MOD" "$ADDSSHKEY" "$FIXTURE_XML"; do
    if [ ! -f "$req" ]; then
        report_case "0" "Проверка файлов проекта ($req)" "FAIL" "missing_required_file"
        echo "SUMMARY: PASS=$PASS_COUNT FAIL=$FAIL_COUNT SKIP=$SKIP_COUNT"
        exit 1
    fi
done

# Cases use separate sandboxes: run up to 4 of them at once (PFCTX_CASE_JOBS=1: one by one).
PFCTX_CASE_JOBS="${PFCTX_CASE_JOBS:-4}"
TMPDIR_ROOT=$(umask 077 && mktemp -d "${TMPDIR:-/tmp}/pfctx_idemp.XXXXXX")
trap 'rm -rf "$TMPDIR_ROOT"' EXIT

MOCK_BIN="$TMPDIR_ROOT/bin"
INC_DIR="$TMPDIR_ROOT/inc"
mkdir -p "$MOCK_BIN" "$INC_DIR"

REAL_MV=$(command -v mv)
REAL_MKTEMP=$(command -v mktemp)
REAL_SED=$(command -v sed)
REAL_OD=$(command -v od)

# ---- pfSense include mocks for ChangePassTool ----
cat > "$INC_DIR/config.inc" <<'EOF'
<?php
$g = [];
function config_del_path($path) {}
function write_config($desc) {
    global $pfctx_new_hash, $pfctx_username;
    $path = getenv('MOCK_XML_FILE');
    $lockfile = getenv('PFCTX_CONFIG_LOCK');
    $fp = fopen($lockfile, 'c+');
    if (!$fp) { return false; }
    if (!flock($fp, LOCK_EX | LOCK_NB)) {
        $t0 = time();
        while (!flock($fp, LOCK_EX | LOCK_NB)) {
            if (time() - $t0 >= 5) { fclose($fp); return false; }
            usleep(50000);
        }
    }
    $cmd = 'xml ed -L -u ' . escapeshellarg("//user[name='{$pfctx_username}']/bcrypt-hash")
         . ' -v ' . escapeshellarg($pfctx_new_hash)
         . ' -u /pfsense/revision/time -v 2000 -u /pfsense/revision/description -v "password changed" -u /pfsense/revision/username -v "(system)"'
         . ' ' . escapeshellarg($path);
    $rc = 0;
    system($cmd, $rc);
    flock($fp, LOCK_UN);
    fclose($fp);
    return $rc === 0 ? ['written' => true] : false;
}
EOF
cat > "$INC_DIR/auth.inc" <<'EOF'
<?php
function index_users() { return []; }
function getUserEntry($username) {
    global $pfctx_username;
    $pfctx_username = $username;
    $path = getenv('MOCK_XML_FILE');
    if ($username !== 'admin') { return ['item' => null]; }
    $hash = trim((string)shell_exec('xml sel -t -m "//user[name=\'admin\']" -v "bcrypt-hash" -n ' . escapeshellarg($path) . ' 2>/dev/null'));
    return ['item' => ['name' => 'admin', 'uid' => '0', 'bcrypt-hash' => $hash]];
}
function local_user_set_password(&$user_item_config, $password) {
    global $pfctx_new_hash;
    if (strlen($password) > 72) { return false; }
    $hash = password_hash($password, PASSWORD_BCRYPT);
    if ($hash === false) { return false; }
    $pfctx_new_hash = $hash;
    $user_item_config['item']['bcrypt-hash'] = $hash;
    return true;
}
function local_user_set($user) {
    // Opt-in emulation of pfSense: authorized_keys is rewritten from config.xml.
    if (getenv('MOCK_PFSENSE_AK') === '1') {
        $b64 = trim((string)shell_exec('xml sel -t -m "//user[name=\'admin\']" -v "authorizedkeys" ' . escapeshellarg(getenv('MOCK_XML_FILE')) . ' 2>/dev/null'));
        file_put_contents(getenv('AUTHORIZED_KEYS_FILE'), base64_decode($b64));
    }
    return true;
}
function is_account_disabled($username) { return false; }
function is_account_expired($username) { return false; }
EOF
cat > "$INC_DIR/functions.inc" <<'EOF'
<?php
if (!function_exists('gettext')) { function gettext($s) { return $s; } }
EOF
cat > "$INC_DIR/pfSsh_runner.php" <<EOF
<?php
\$code = file_get_contents('$CHANGEPASS');
eval(\$code);
EOF

# ---- Stateful OS / pfSense command mocks ----
cat > "$MOCK_BIN/$T_LOCK_TOOL" <<EOF
#!/bin/sh
exec "$T_LOCK_BIN" "\$@"
EOF

cat > "$MOCK_BIN/php" <<EOF
#!/bin/sh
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
if [ "\${1:-}" = "ed" ] && [ -n "\${XML_ED_LOG:-}" ]; then
    echo "xml \$*" >> "\$XML_ED_LOG"
fi
# MOCK_XML_LIBXML215=1: xmlstarlet 1.6.1 with libxml2 2.15 (pfSense CE 2.9.2) prints the text
# "&#xFFFD;" for a control character other than TAB/LF/CR in xml sel output. Each such call
# is logged to XML_SEL_LOG.
if [ "\${1:-}" = "sel" ] && [ "\${MOCK_XML_LIBXML215:-0}" = "1" ]; then
    [ -z "\${XML_SEL_LOG:-}" ] || echo "xml \$*" >> "\$XML_SEL_LOG"
    _xo=\$("$REAL_MKTEMP") || exit 1
    _xrc=0; "$REAL_XMLSTARLET" "\$@" > "\$_xo" || _xrc=\$?
    _xcc=\$(printf '[\001-\010\013\014\016-\037]')
    LC_ALL=C "$REAL_SED" "s/\$_xcc/\\&#xFFFD;/g" "\$_xo"
    rm -f "\$_xo"
    exit "\$_xrc"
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
case "\${1:-}" in
    *.config.xml.ssh.*)
        [ -n "\${SSH_TMP_COUNT_FILE:-}" ] && echo 1 >> "\$SSH_TMP_COUNT_FILE"
        ;;
esac
exec "$REAL_MKTEMP" "\$@"
EOF

cat > "$MOCK_BIN/mv" <<EOF
#!/bin/sh
_mv_last=""
for _mv_a in "\$@"; do _mv_last="\$_mv_a"; done
case "\$_mv_last" in
    *config.xml)
        [ -n "\${MV_COUNT_FILE:-}" ] && echo 1 >> "\$MV_COUNT_FILE"
        if [ -n "\${MOCK_MV_AFTER_HOOK:-}" ]; then
            "$REAL_MV" "\$@" || exit \$?
            eval "\$MOCK_MV_AFTER_HOOK"
            exit 0
        fi
        ;;
    *resolv.conf)
        [ -n "\${RESOLV_WRITE_COUNT_FILE:-}" ] && echo 1 >> "\$RESOLV_WRITE_COUNT_FILE"
        ;;
    *authorized_keys)
        [ -n "\${AUTH_KEYS_WRITE_COUNT_FILE:-}" ] && echo 1 >> "\$AUTH_KEYS_WRITE_COUNT_FILE"
        if [ -n "\${MOCK_AUTH_BEFORE_RENAME:-}" ]; then
            eval "\$MOCK_AUTH_BEFORE_RENAME"
        fi
        ;;
esac
exec "$REAL_MV" "\$@"
EOF

# mount, umount, uname, hostname, ifconfig, netstat, route, pfctl: one copy in lib_netmock.sh
netmock_install "$MOCK_BIN"

cat > "$MOCK_BIN/pfSsh.php" <<EOF
#!/bin/sh
if [ "\${1:-}" = "playback" ] && [ "\${2:-}" = "restartallwan" ]; then
    [ -n "\${RESTART_COUNT_FILE:-}" ] && echo 1 >> "\$RESTART_COUNT_FILE"
    exit 0
fi
if [ "\${1:-}" = "playback" ] && [ "\${2:-}" = "ChangePassTool" ]; then
    [ -n "\${CHANGEPASS_COUNT_FILE:-}" ] && echo 1 >> "\$CHANGEPASS_COUNT_FILE"
fi
"$PHP_REAL" -d "include_path=$INC_DIR" "$INC_DIR/pfSsh_runner.php" "\$@"
EOF

cat > "$MOCK_BIN/rc.reload_all" <<'EOF'
#!/bin/sh
[ -n "${RELOAD_ALL_COUNT_FILE:-}" ] && echo 1 >> "$RELOAD_ALL_COUNT_FILE"
exit 0
EOF

# MOCK_OD_FAIL=1: od(1) fails, so net-state.sh cannot draw its random xml sel delimiters.
cat > "$MOCK_BIN/od" <<EOF
#!/bin/sh
[ "\${MOCK_OD_FAIL:-0}" = "1" ] && exit 1
exec "$REAL_OD" "\$@"
EOF

chmod +x "$MOCK_BIN"/*
export PATH="$MOCK_BIN:$PATH"

file_md5() { "$REAL_MD5SUM" "$1" | awk '{print $1}'; }
xsel() { "$REAL_XMLSTARLET" sel -t -v "$1" "$2"; }
xcount() { "$REAL_XMLSTARLET" sel -t -v "count($1)" "$2"; }
count_lines() { if [ -f "$1" ]; then wc -l < "$1" | awk '{print $1}'; else echo 0; fi; }
file_stamp() { stat -c '%i:%Y:%y:%s' "$1" 2>/dev/null || stat -f '%i:%Fm:%z' "$1" 2>/dev/null; }
iface_primary_ip() { sed -n 's/^IP=\([^|]*\)|.*/\1/p' "$MOCK_NET_DIR/ifaces/$1" 2>/dev/null | head -n 1; }
iface_has_ip() { grep -Fq "IP=$2|$3" "$MOCK_NET_DIR/ifaces/$1" 2>/dev/null; }
iface_descr() { sed -n 's/^DESCR=//p' "$MOCK_NET_DIR/ifaces/$1" 2>/dev/null | head -n 1; }
cur_default_gw() { awk '/^default[[:space:]]/{print $2; exit}' "$MOCK_ROUTES_FILE" 2>/dev/null; }
cur_hostname() { cat "$MOCK_HOSTNAME_FILE" 2>/dev/null; }

add_iface() { netmock_add_iface "$MOCK_NET_DIR" "$@"; }

remove_iface() {
    rm -f "$MOCK_NET_DIR/ifaces/$1"
}

build_xml() { netmock_fixture_xml "$1" "$PHP_REAL" "$FIXTURE_XML" old; }

reset_env() {
    for v in MOCK_HOSTNAME_HOOK PFCTX_EVENT_TYPE PFCTX_MAX_RERUNS PFCTX_RERUN_COUNT \
             PFCTX_NOW_EPOCH PFCTX_NO_ENQUEUE_ON_BUSY PFCTX_CLAIMED_EVENTS \
             PFCTX_LOCK_INHERITED _pfctx_rl_dir _pfctx_rl_pid \
             PFCTX_ERROR_CLASS PFCTX_ERROR_REASON \
             PFCTX_NET_SNAPSHOT_DIR PFCTX_NET_JOURNAL PFCTX_RECOVERY_STATE \
             _PFCTX_COMMIT_BASELINE_HASH XML_BASELINE_FILE XML_BASELINE_HASH XML_BASELINE_TRACKED; do
        unset "$v" 2>/dev/null || true
    done
}

setup_sandbox() {
    d="$TMPDIR_ROOT/$1"
    mkdir -p "$d/backup" "$d/tmp" "$d/mnt" "$d/modules" "$d/events" "$d/net/ifaces"
    reset_env
    xml_file="$d/config.xml"
    LOG="$d/ctx.log"
    PID="$d/net.pid"
    build_xml "$xml_file"
    : > "$LOG"
    : > "$d/firstboot"
    # run.sh exports one shared set of these for the whole suite; parallel cases
    # must not share them.
    mkdir -p "$d/var_etc"
    export PFCTX_FIRSTBOOT_FLAG="$d/firstboot" PFCTX_LOGLEVEL_FILE="$d/loglevel" PFCTX_RESIZE_LOCK="$d/resize.lock" \
        PFCTX_PKG_BUSY_FILE="$d/pkg.busy" PFCTX_VAR_ETC_DIR="$d/var_etc"
    printf 'nameserver 1.1.1.1\nnameserver 8.8.8.8\n' > "$d/resolv.conf"
    : > "$d/net/if_order"
    printf 'old-host\n' > "$d/net/hostname"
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
    export PFCTX_DNS_PENDING_FILE="$d/pfcontext.dns.pending"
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
    export CHANGEPASS_COUNT_FILE="$d/changepass.cnt"
    export SSH_TMP_COUNT_FILE="$d/sshtmp.cnt"
    export RESOLV_WRITE_COUNT_FILE="$d/resolv.cnt"
    export AUTH_KEYS_WRITE_COUNT_FILE="$d/authkeys.cnt"
    export IFACE_LOG="$d/iface.log"
    export ROUTE_LOG="$d/route.log"
    export HOSTNAME_LOG="$d/hostname.log"
    export PFCTL_LOG="$d/pfctl.log"
    export XML_ED_LOG="$d/xmled.log"
    export FORBIDDEN_OPS_LOG="$d/forbidden.log"
    reset_counters

    netmock_patch_tree "$d" "$SRC_DIR" "$CONTEXT_ONLY" "$MOCK_BIN" "$MOCK_BIN:$T_SYS_PATH"
    : > "$d/cd0"
}

reset_counters() {
    : > "$MV_COUNT_FILE"; : > "$RESTART_COUNT_FILE"; : > "$RELOAD_ALL_COUNT_FILE"
    : > "$CHANGEPASS_COUNT_FILE"; : > "$SSH_TMP_COUNT_FILE"; : > "$RESOLV_WRITE_COUNT_FILE"
    : > "$AUTH_KEYS_WRITE_COUNT_FILE"
    : > "$IFACE_LOG"; : > "$ROUTE_LOG"; : > "$HOSTNAME_LOG"; : > "$PFCTL_LOG"
    : > "$XML_ED_LOG"; : > "$FORBIDDEN_OPS_LOG"
}

run_sandbox() {
    sh "$d/ContextOnly"
}

# Early boot mode (/etc/rc.custom_boot_early): XML only.
run_early() {
    sh "$d/ContextOnly" --early
}

run_queue() {
    sh "$d/modules/queue-runner.sh"
}

SSH_TEST_KEY="ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIMockStage53TestKey0000000000000000000001 admin@test"

# ---------------------------------------------------------------- 1
# Full end-to-end idempotency on repeated unchanged context (all subsystems)
# Args: $1 - sandbox name (default t01).
t01() {
    setup_sandbox "${1:-t01}"
    add_iface vtnet0 "02:00:00:00:4f:83" UP "" "10.0.0.10" "255.255.255.0"
    add_iface vtnet1 "02:00:00:00:c9:0f" UP "" "192.168.10.1" "255.255.255.0"
    echo "add" > "$PID"
    cat > "$d/mnt/context.sh" <<EOF
SET_HOSTNAME="idemp-full-01"
PASSWORD="Strong!Pass53"
SSH_PUBLIC_KEY="$SSH_TEST_KEY"
BLOCK_PRIVATE_NETWORKS="YES"
BLOCK_BOGON_NETWORKS="NO"
PFCTL="NO"
ETH0_MAC="02:00:00:00:4f:83"
ETH0_IP="198.18.79.131"
ETH0_MASK="255.255.255.0"
ETH0_GATEWAY="198.18.79.1"
ETH0_TYPE="wan"
ETH0_DNS="8.8.8.8 1.1.1.1"
ETH1_MAC="02:00:00:00:c9:0f"
ETH1_IP="10.201.0.15"
ETH1_MASK="255.255.255.0"
ETH1_TYPE="lan"
EOF
    run_sandbox || return 1
    xml_md5=$(file_md5 "$xml_file")
    res_md5=$(file_md5 "$d/resolv.conf")
    ak_stamp=$(file_stamp "$AUTHORIZED_KEYS_FILE")
    pf_stamp=$(file_stamp "$d/pfctlcontext.pid")
    sleep 1
    reset_counters
    run_sandbox || return 1
    [ "$(count_lines "$IFACE_LOG")" -eq 0 ] \
        && [ "$(count_lines "$ROUTE_LOG")" -eq 0 ] \
        && [ "$(count_lines "$HOSTNAME_LOG")" -eq 0 ] \
        && [ "$(count_lines "$RESOLV_WRITE_COUNT_FILE")" -eq 0 ] \
        && [ "$(count_lines "$MV_COUNT_FILE")" -eq 0 ] \
        && [ "$(count_lines "$RESTART_COUNT_FILE")" -eq 0 ] \
        && [ "$(count_lines "$RELOAD_ALL_COUNT_FILE")" -eq 0 ] \
        && [ "$(count_lines "$CHANGEPASS_COUNT_FILE")" -eq 0 ] \
        && [ "$(count_lines "$SSH_TMP_COUNT_FILE")" -eq 0 ] \
        && [ "$(count_lines "$AUTH_KEYS_WRITE_COUNT_FILE")" -eq 0 ] \
        && ! grep -Eq 'pfctl -(d|e)' "$PFCTL_LOG" \
        && [ "$(file_md5 "$xml_file")" = "$xml_md5" ] \
        && [ "$(file_md5 "$d/resolv.conf")" = "$res_md5" ] \
        && [ "$(file_stamp "$AUTHORIZED_KEYS_FILE")" = "$ak_stamp" ] \
        && [ "$(file_stamp "$d/pfctlcontext.pid")" = "$pf_stamp" ]
}

# ---------------------------------------------------------------- 2
# Unchanged context against WebGUI-formatted config.xml (extra tags + formatting preserved, 0 xml ed)
t02() {
    setup_sandbox t02
    add_iface vtnet0 "02:00:00:00:4f:83" UP "WAN" "198.18.79.131" "255.255.255.0"
    add_iface vtnet1 "02:00:00:00:c9:0f" UP "LAN" "10.201.0.15" "255.255.255.0"
    printf 'webgui-host-02\n' > "$d/net/hostname"
    printf 'nameserver 208.67.220.220\nnameserver 8.8.8.8\n' > "$d/resolv.conf"
    printf 'default\t198.18.79.1\twan\n' > "$d/net/routes"
    h=$("$PHP_REAL" -r 'echo password_hash("initial_password", PASSWORD_BCRYPT);')
    cat > "$xml_file" <<EOF
<?xml version="1.0"?>
<pfsense>
  <system>
    <hostname>webgui-host-02</hostname>
    <domain>corp.local</domain>
    <dnsserver>208.67.220.220</dnsserver>
    <dnsserver>8.8.8.8</dnsserver>
    <dnsallowoverride></dnsallowoverride>
    <user>
      <name>admin</name>
      <bcrypt-hash>${h}</bcrypt-hash>
      <uid>0</uid>
    </user>
  </system>
  <interfaces>
    <wan>
      <enable></enable>
      <if>vtnet0</if>
      <descr><![CDATA[WAN]]></descr>
      <spoofmac>02:00:00:00:4f:83</spoofmac>
      <ipaddr>198.18.79.131</ipaddr>
      <subnet>24</subnet>
      <gateway>WANGW</gateway>
      <ipaddrv6>dhcp6</ipaddrv6>
      <mtu>1500</mtu>
      <blockpriv></blockpriv>
      <blockbogons></blockbogons>
    </wan>
    <lan>
      <enable></enable>
      <if>vtnet1</if>
      <descr><![CDATA[LAN]]></descr>
      <spoofmac>02:00:00:00:c9:0f</spoofmac>
      <ipaddr>10.201.0.15</ipaddr>
      <subnet>24</subnet>
    </lan>
  </interfaces>
  <gateways>
    <gateway_item>
      <interface>wan</interface>
      <gateway>198.18.79.1</gateway>
      <name>WANGW</name>
      <weight>1</weight>
      <ipprotocol>inet</ipprotocol>
    </gateway_item>
    <defaultgw4>WANGW</defaultgw4>
  </gateways>
</pfsense>
EOF
    xml_md5=$(file_md5 "$xml_file")
    cat > "$d/mnt/context.sh" <<'EOF'
SET_HOSTNAME="webgui-host-02"
ETH0_MAC="02:00:00:00:4f:83"
ETH0_IP="198.18.79.131"
ETH0_MASK="255.255.255.0"
ETH0_GATEWAY="198.18.79.1"
ETH0_TYPE="wan"
ETH0_DNS="208.67.220.220 8.8.8.8"
ETH1_MAC="02:00:00:00:c9:0f"
ETH1_IP="10.201.0.15"
ETH1_MASK="255.255.255.0"
ETH1_TYPE="lan"
EOF
    reset_counters
    run_sandbox || return 1
    [ "$(count_lines "$XML_ED_LOG")" -eq 0 ] \
        && [ "$(count_lines "$MV_COUNT_FILE")" -eq 0 ] \
        && [ "$(count_lines "$IFACE_LOG")" -eq 0 ] \
        && [ "$(count_lines "$RESTART_COUNT_FILE")" -eq 0 ] \
        && [ "$(file_md5 "$xml_file")" = "$xml_md5" ]
}

# ---------------------------------------------------------------- 3
# Unchanged context WITH net.pid present -> 0 ifconfig writes, 0 mv, 0 restarts, net.pid removed
t03() {
    setup_sandbox t03
    add_iface re0 "02:00:00:00:00:11" UP "" "10.0.0.10" "255.255.255.0"
    cat > "$d/mnt/context.sh" <<'EOF'
ETH0_MAC="02:00:00:00:00:11"
ETH0_IP="203.0.113.3"
ETH0_MASK="255.255.255.0"
ETH0_GATEWAY="203.0.113.1"
ETH0_TYPE="wan"
EOF
    run_sandbox || return 1
    reset_counters
    echo "add" > "$PID"
    run_sandbox || return 1
    [ "$(count_lines "$IFACE_LOG")" -eq 0 ] \
        && [ "$(count_lines "$MV_COUNT_FILE")" -eq 0 ] \
        && [ "$(count_lines "$RESTART_COUNT_FILE")" -eq 0 ] \
        && [ ! -f "$PID" ]
}

# ---------------------------------------------------------------- 4
# ETHx + ETHERNETx coexistence: ETHx takes precedence over ETHERNETx, no duplicate assignment
t04() {
    setup_sandbox t04
    add_iface vtnet0 "02:00:00:00:00:10" UP "" "10.0.0.10" "255.255.255.0"
    add_iface vtnet1 "02:00:00:00:00:20" UP "" "10.0.0.20" "255.255.255.0"
    cat > "$d/mnt/context.sh" <<'EOF'
ETH0_MAC="02:00:00:00:00:10"
ETH0_IP="198.51.100.10"
ETH0_MASK="255.255.255.0"
ETH0_TYPE="wan"
ETHERNET0_MAC="02:00:00:00:00:10"
ETHERNET0_IP="198.51.100.99"
ETHERNET0_MASK="255.255.255.0"
ETHERNET0_TYPE="opt5"
ETHERNET0_DNS="9.9.9.9 1.1.1.1"
ETHERNET1_MAC="02:00:00:00:00:20"
ETHERNET1_IP="192.168.50.1"
ETHERNET1_MASK="255.255.255.0"
ETHERNET1_TYPE="lan"
EOF
    run_sandbox || return 1
    [ "$(iface_primary_ip vtnet0)" = "198.51.100.10" ] \
        && [ "$(iface_primary_ip vtnet1)" = "192.168.50.1" ] \
        && [ "$(xsel '//interfaces/wan/ipaddr' "$xml_file")" = "198.51.100.10" ] \
        && [ "$(xsel '//interfaces/lan/ipaddr' "$xml_file")" = "192.168.50.1" ] \
        && [ "$(xcount '//interfaces/*' "$xml_file")" -eq 2 ] \
        && grep -Fxq "nameserver 9.9.9.9" "$d/resolv.conf" || return 1
    reset_counters
    run_sandbox || return 1
    [ "$(count_lines "$IFACE_LOG")" -eq 0 ] \
        && [ "$(count_lines "$MV_COUNT_FILE")" -eq 0 ] \
        && [ "$(count_lines "$RESTART_COUNT_FILE")" -eq 0 ]
}

# ---------------------------------------------------------------- 5
# Duplicate MAC in context AND virtual VLAN sharing parent MAC -> physical assigned once, VLAN untouched
t05() {
    setup_sandbox t05
    add_iface vtnet0 "02:00:00:00:00:11" UP "" "10.0.0.10" "255.255.255.0"
    add_iface "vtnet0.100" "02:00:00:00:00:11" UP "VLAN100" "172.16.100.1" "255.255.255.0"
    cat > "$d/mnt/context.sh" <<'EOF'
ETH0_MAC="02:00:00:00:00:11"
ETH0_IP="198.51.100.5"
ETH0_MASK="255.255.255.0"
ETH0_TYPE="wan"
ETH1_MAC="02:00:00:00:00:11"
ETH1_IP="192.168.99.5"
ETH1_MASK="255.255.255.0"
ETH1_TYPE="lan"
EOF
    run_sandbox || return 1
    [ "$(iface_primary_ip vtnet0)" = "198.51.100.5" ] \
        && [ "$(iface_primary_ip "vtnet0.100")" = "172.16.100.1" ] \
        && [ "$(iface_descr "vtnet0.100")" = "VLAN100" ] \
        && [ "$(xcount '//interfaces/*' "$xml_file")" -eq 1 ] \
        && [ "$(xsel '//interfaces/wan/if' "$xml_file")" = "vtnet0" ]
}

# ---------------------------------------------------------------- 6
# Multi-driver MAC matching (vtnet0/re0/em0/vmx0) & NIC rename vtnet0 -> re0 with same MAC (no net.pid)
t06() {
    setup_sandbox t06
    add_iface vtnet0 "02:00:00:00:00:01" UP "" "10.0.0.1" "255.255.255.0"
    add_iface em0 "02:00:00:00:00:02" UP "" "10.0.0.2" "255.255.255.0"
    add_iface vmx0 "02:00:00:00:00:03" UP "" "10.0.0.3" "255.255.255.0"
    cat > "$d/mnt/context.sh" <<'EOF'
ETH0_MAC="02:00:00:00:00:01"
ETH0_IP="198.51.100.1"
ETH0_MASK="255.255.255.0"
ETH0_TYPE="wan"
ETH1_MAC="02:00:00:00:00:02"
ETH1_IP="192.168.1.1"
ETH1_MASK="255.255.255.0"
ETH1_TYPE="lan"
ETH2_MAC="02:00:00:00:00:03"
ETH2_IP="172.16.10.1"
ETH2_MASK="255.255.255.0"
ETH2_TYPE="opt1"
EOF
    run_sandbox || return 1
    [ "$(xsel '//interfaces/wan/if' "$xml_file")" = "vtnet0" ] \
        && [ "$(xsel '//interfaces/lan/if' "$xml_file")" = "em0" ] \
        && [ "$(xsel '//interfaces/opt1/if' "$xml_file")" = "vmx0" ] || return 1

    # Simulate hypervisor NIC driver change vtnet0 -> re0 preserving MAC, WITHOUT net.pid
    remove_iface vtnet0
    add_iface re0 "02:00:00:00:00:01" UP "" "10.0.0.1" "255.255.255.0"
    run_sandbox || return 1
    [ "$(xsel '//interfaces/wan/if' "$xml_file")" = "re0" ] \
        && [ "$(iface_primary_ip re0)" = "198.51.100.1" ] \
        && [ "$(xcount '//interfaces/*' "$xml_file")" -eq 3 ]
}

# ---------------------------------------------------------------- 7
# IP and netmask change WITHOUT net.pid and WITH unchanged description=WAN
t07() {
    setup_sandbox t07
    add_iface re0 "02:00:00:00:00:11" UP "" "10.0.0.10" "255.255.255.0"
    cat > "$d/mnt/context.sh" <<'EOF'
ETH0_MAC="02:00:00:00:00:11"
ETH0_IP="198.51.100.10"
ETH0_MASK="255.255.255.0"
ETH0_TYPE="wan"
EOF
    run_sandbox || return 1
    cat > "$d/mnt/context.sh" <<'EOF'
ETH0_MAC="02:00:00:00:00:11"
ETH0_IP="203.0.113.77"
ETH0_MASK="255.255.255.128"
ETH0_TYPE="wan"
EOF
    run_sandbox || return 1
    [ "$(iface_primary_ip re0)" = "203.0.113.77" ] \
        && iface_has_ip re0 "203.0.113.77" "255.255.255.128" \
        && [ "$(xsel '//interfaces/wan/ipaddr' "$xml_file")" = "203.0.113.77" ] \
        && [ "$(xsel '//interfaces/wan/subnet' "$xml_file")" = "25" ]
}

# ---------------------------------------------------------------- 8
# Role change (opt1 -> wan) and role swap (wan <-> lan) WITHOUT net.pid
t08() {
    setup_sandbox t08
    add_iface vtnet0 "02:00:00:00:00:11" UP "" "10.0.0.1" "255.255.255.0"
    add_iface vtnet1 "02:00:00:00:00:22" UP "" "10.0.0.2" "255.255.255.0"
    cat > "$d/mnt/context.sh" <<'EOF'
ETH0_MAC="02:00:00:00:00:11"
ETH0_IP="198.51.100.1"
ETH0_MASK="255.255.255.0"
ETH0_TYPE="opt1"
ETH1_MAC="02:00:00:00:00:22"
ETH1_IP="192.168.1.1"
ETH1_MASK="255.255.255.0"
ETH1_TYPE="lan"
EOF
    run_sandbox || return 1
    [ "$(xcount '//interfaces/opt1' "$xml_file")" -eq 1 ] || return 1

    # Change opt1 -> wan and swap wan <-> lan WITHOUT net.pid
    cat > "$d/mnt/context.sh" <<'EOF'
ETH0_MAC="02:00:00:00:00:11"
ETH0_IP="198.51.100.1"
ETH0_MASK="255.255.255.0"
ETH0_TYPE="wan"
ETH1_MAC="02:00:00:00:00:22"
ETH1_IP="192.168.1.1"
ETH1_MASK="255.255.255.0"
ETH1_TYPE="lan"
EOF
    run_sandbox || return 1
    [ "$(xcount '//interfaces/opt1' "$xml_file")" -eq 0 ] \
        && [ "$(xsel '//interfaces/wan/if' "$xml_file")" = "vtnet0" ] \
        && [ "$(xsel '//interfaces/lan/if' "$xml_file")" = "vtnet1" ] || return 1

    cat > "$d/mnt/context.sh" <<'EOF'
ETH0_MAC="02:00:00:00:00:11"
ETH0_IP="192.168.1.1"
ETH0_MASK="255.255.255.0"
ETH0_TYPE="lan"
ETH1_MAC="02:00:00:00:00:22"
ETH1_IP="198.51.100.2"
ETH1_MASK="255.255.255.0"
ETH1_TYPE="wan"
EOF
    run_sandbox || return 1
    [ "$(xsel '//interfaces/wan/if' "$xml_file")" = "vtnet1" ] \
        && [ "$(xsel '//interfaces/lan/if' "$xml_file")" = "vtnet0" ] \
        && [ "$(iface_primary_ip vtnet1)" = "198.51.100.2" ] \
        && [ "$(iface_primary_ip vtnet0)" = "192.168.1.1" ] \
        && [ "$(xcount '//interfaces/*' "$xml_file")" -eq 2 ]
}

# ---------------------------------------------------------------- 9
# Runtime vs XML drift detection WITHOUT net.pid
t09() {
    # (a) Runtime IP drifted while XML matches context -> runtime repaired
    setup_sandbox t09a
    add_iface re0 "02:00:00:00:00:11" UP "" "10.0.0.10" "255.255.255.0"
    cat > "$d/mnt/context.sh" <<'EOF'
ETH0_MAC="02:00:00:00:00:11"
ETH0_IP="198.51.100.9"
ETH0_MASK="255.255.255.0"
ETH0_TYPE="wan"
EOF
    run_sandbox || return 1
    printf 'MAC=02:00:00:00:00:11\nFLAGS=UP\nDESCR=WAN\nIP=172.16.0.99|255.255.255.0\n' > "$d/net/ifaces/re0"
    reset_counters
    run_sandbox || return 1
    [ "$(iface_primary_ip re0)" = "198.51.100.9" ] \
        && [ "$(count_lines "$IFACE_LOG")" -ge 1 ] \
        && [ "$(count_lines "$MV_COUNT_FILE")" -eq 0 ] || return 1

    # (b) XML IP/subnet drifted while runtime matches context & description -> XML repaired, 0 ifconfig writes
    setup_sandbox t09b
    add_iface re0 "02:00:00:00:00:11" UP "" "10.0.0.10" "255.255.255.0"
    cat > "$d/mnt/context.sh" <<'EOF'
ETH0_MAC="02:00:00:00:00:11"
ETH0_IP="198.51.100.9"
ETH0_MASK="255.255.255.0"
ETH0_TYPE="wan"
EOF
    run_sandbox || return 1
    "$REAL_XMLSTARLET" ed -L -u "//interfaces/wan/ipaddr" -v "10.0.0.10" -u "//interfaces/wan/subnet" -v "8" "$xml_file"
    reset_counters
    run_sandbox || return 1
    [ "$(xsel '//interfaces/wan/ipaddr' "$xml_file")" = "198.51.100.9" ] \
        && [ "$(xsel '//interfaces/wan/subnet' "$xml_file")" = "24" ] \
        && [ "$(count_lines "$IFACE_LOG")" -eq 0 ] \
        && [ "$(count_lines "$MV_COUNT_FILE")" -eq 1 ] \
        && [ "$(count_lines "$RESTART_COUNT_FILE")" -eq 1 ]
}

# ---------------------------------------------------------------- 10
# SIGKILL after runtime changes before XML commit WITH ABSENT net.pid (+ WebGUI & third-party preserved)
t10() {
    setup_sandbox t10
    add_iface vtnet0 "02:00:00:00:00:11" UP "OPT1" "10.0.0.10" "255.255.255.0"
    add_iface em1 "02:00:00:00:00:33" UP "DMZ" "172.16.1.1" "255.255.255.0"
    "$REAL_XMLSTARLET" ed -L \
        -u "//system/domain" -v "webgui-edit.local" \
        -s "//interfaces" -t elem -n opt1 -v "" \
        -s "//interfaces/opt1" -t elem -n descr -v "OPT1" \
        -s "//interfaces/opt1" -t elem -n enable -v "" \
        -s "//interfaces/opt1" -t elem -n ipaddr -v "10.0.0.10" \
        -s "//interfaces/opt1" -t elem -n if -v "vtnet0" \
        -s "//interfaces/opt1" -t elem -n spoofmac -v "02:00:00:00:00:11" \
        -s "//interfaces/opt1" -t elem -n subnet -v "24" \
        -s "//interfaces" -t elem -n opt2 -v "" \
        -s "//interfaces/opt2" -t elem -n descr -v "DMZ" \
        -s "//interfaces/opt2" -t elem -n enable -v "" \
        -s "//interfaces/opt2" -t elem -n ipaddr -v "172.16.1.1" \
        -s "//interfaces/opt2" -t elem -n if -v "em1" \
        -s "//interfaces/opt2" -t elem -n spoofmac -v "02:00:00:00:00:33" \
        -s "//interfaces/opt2" -t elem -n subnet -v "24" \
        "$xml_file"
    # Simulate runtime state already mutated before SIGKILL, with net.pid ABSENT and orphaned inflight.*
    printf 'MAC=02:00:00:00:00:11\nFLAGS=UP\nDESCR=WAN\nIP=203.0.113.10|255.255.255.0\n' > "$d/net/ifaces/vtnet0"
    printf 'default\t203.0.113.1\twan\n' > "$d/net/routes"
    printf 'sigkill-host-10\n' > "$d/net/hostname"
    printf 'nameserver 9.9.9.9\n' > "$d/resolv.conf"
    printf 'state=INFLIGHT\ntype=cdrom\npid=99999\n' > "$PFCTX_EVENT_DIR/inflight.99999.0.0"
    cat > "$d/mnt/context.sh" <<'EOF'
SET_HOSTNAME="sigkill-host-10"
ETH0_MAC="02:00:00:00:00:11"
ETH0_IP="203.0.113.10"
ETH0_MASK="255.255.255.0"
ETH0_GATEWAY="203.0.113.1"
ETH0_TYPE="wan"
ETH0_DNS="9.9.9.9"
EOF
    reset_counters
    run_queue || return 1
    [ "$(count_lines "$IFACE_LOG")" -eq 0 ] \
        && [ "$(count_lines "$ROUTE_LOG")" -eq 0 ] \
        && [ "$(count_lines "$HOSTNAME_LOG")" -eq 0 ] \
        && [ "$(count_lines "$RESOLV_WRITE_COUNT_FILE")" -eq 0 ] \
        && [ "$(xsel '//interfaces/wan/ipaddr' "$xml_file")" = "203.0.113.10" ] \
        && [ "$(xcount '//interfaces/opt1' "$xml_file")" -eq 0 ] \
        && [ "$(xsel '//interfaces/opt2/if' "$xml_file")" = "em1" ] \
        && [ "$(xsel '//system/domain' "$xml_file")" = "webgui-edit.local" ] \
        && [ "$(xsel '//system/hostname' "$xml_file")" = "sigkill-host-10" ] \
        && [ "$(xsel '//gateways/gateway_item[name="WANGW"]/gateway' "$xml_file")" = "203.0.113.1" ] \
        && [ "$(ev_count -name 'ev.*' -o -name 'inflight.*')" -eq 0 ]
}

# ---------------------------------------------------------------- 11
# Description-only mismatch (context.tar 15:00:54): only description updated, 0 restarts, 0 XML mv
t11() {
    setup_sandbox t11
    add_iface vtnet0 "02:00:00:00:4f:83" UP "" "198.18.79.131" "255.255.255.0"
    add_iface vtnet1 "02:00:00:00:c9:0f" UP "" "10.201.0.15" "255.255.255.0"
    cat > "$d/mnt/context.sh" <<'EOF'
ETH0_MAC="02:00:00:00:4f:83"
ETH0_IP="198.18.79.131"
ETH0_MASK="255.255.255.0"
ETH0_GATEWAY="198.18.79.1"
ETH0_TYPE="wan"
ETH1_MAC="02:00:00:00:c9:0f"
ETH1_IP="10.201.0.15"
ETH1_MASK="255.255.255.0"
ETH1_TYPE="lan"
EOF
    run_sandbox || return 1
    # Clear only runtime descriptions (simulate kernel/driver quirk from context.tar 15:00:54)
    printf 'MAC=02:00:00:00:4f:83\nFLAGS=UP\nDESCR=\nIP=198.18.79.131|255.255.255.0\n' > "$d/net/ifaces/vtnet0"
    printf 'MAC=02:00:00:00:c9:0f\nFLAGS=UP\nDESCR=\nIP=10.201.0.15|255.255.255.0\n' > "$d/net/ifaces/vtnet1"
    reset_counters
    run_sandbox || return 1
    [ "$(iface_descr vtnet0)" = "WAN" ] \
        && [ "$(iface_descr vtnet1)" = "LAN" ] \
        && ! grep -q 'inet ' "$IFACE_LOG" \
        && ! grep -q 'ether ' "$IFACE_LOG" \
        && [ "$(count_lines "$MV_COUNT_FILE")" -eq 0 ] \
        && [ "$(count_lines "$RESTART_COUNT_FILE")" -eq 0 ]
}

# ---------------------------------------------------------------- 12
# Third-party VLAN/unmanaged/DHCP/VIP/extra-tag preservation
t12() {
    setup_sandbox t12
    add_iface vtnet0 "02:00:00:00:00:11" UP "WAN" "10.0.0.10" "255.255.255.0" "10.0.0.99" "255.255.255.255"
    add_iface em1 "02:00:00:00:00:22" UP "LAN" "192.168.10.1" "255.255.255.0"
    add_iface vlan0 "02:00:00:00:00:11" UP "VLAN10" "172.16.10.1" "255.255.255.0"
    add_iface em2 "02:00:00:00:00:33" UP "DHCPOPT" "10.20.30.40" "255.255.255.0"
    add_iface em3 "02:00:00:00:00:44" UP "" "10.30.40.50" "255.255.255.0"
    "$REAL_XMLSTARLET" ed -L \
        -s "//interfaces" -t elem -n wan -v "" \
        -s "//interfaces/wan" -t elem -n descr -v "WAN" \
        -s "//interfaces/wan" -t elem -n enable -v "" \
        -s "//interfaces/wan" -t elem -n ipaddr -v "10.0.0.10" \
        -s "//interfaces/wan" -t elem -n if -v "vtnet0" \
        -s "//interfaces/wan" -t elem -n spoofmac -v "02:00:00:00:00:11" \
        -s "//interfaces/wan" -t elem -n subnet -v "24" \
        -s "//interfaces/wan" -t elem -n ipaddrv6 -v "dhcp6" \
        -s "//interfaces/wan" -t elem -n mtu -v "1492" \
        -s "//interfaces" -t elem -n lan -v "" \
        -s "//interfaces/lan" -t elem -n descr -v "LAN" \
        -s "//interfaces/lan" -t elem -n enable -v "" \
        -s "//interfaces/lan" -t elem -n ipaddr -v "192.168.10.1" \
        -s "//interfaces/lan" -t elem -n if -v "em1" \
        -s "//interfaces/lan" -t elem -n subnet -v "24" \
        -s "//interfaces" -t elem -n opt1 -v "" \
        -s "//interfaces/opt1" -t elem -n descr -v "VLAN10" \
        -s "//interfaces/opt1" -t elem -n enable -v "" \
        -s "//interfaces/opt1" -t elem -n ipaddr -v "172.16.10.1" \
        -s "//interfaces/opt1" -t elem -n if -v "vlan0" \
        -s "//interfaces/opt1" -t elem -n subnet -v "24" \
        -s "//interfaces" -t elem -n opt2 -v "" \
        -s "//interfaces/opt2" -t elem -n descr -v "DHCPOPT" \
        -s "//interfaces/opt2" -t elem -n enable -v "" \
        -s "//interfaces/opt2" -t elem -n ipaddr -v "dhcp" \
        -s "//interfaces/opt2" -t elem -n if -v "em2" \
        -s "//interfaces/opt2" -t elem -n spoofmac -v "02:00:00:00:00:33" \
        "$xml_file"
    cat > "$d/mnt/context.sh" <<'EOF'
ETH0_MAC="02:00:00:00:00:11"
ETH0_IP="198.51.100.12"
ETH0_MASK="255.255.255.0"
ETH0_TYPE="wan"
ETH2_MAC="02:00:00:00:00:33"
ETH2_TYPE="opt2"
ETH3_MAC="02:00:00:00:00:44"
ETH3_IP="172.20.0.1"
ETH3_MASK="255.255.255.0"
EOF
    run_sandbox || return 1
    [ "$(xsel '//interfaces/wan/ipaddr' "$xml_file")" = "198.51.100.12" ] \
        && [ "$(xsel '//interfaces/wan/ipaddrv6' "$xml_file")" = "dhcp6" ] \
        && [ "$(xsel '//interfaces/wan/mtu' "$xml_file")" = "1492" ] \
        && iface_has_ip vtnet0 "198.51.100.12" "255.255.255.0" \
        && iface_has_ip vtnet0 "10.0.0.99" "255.255.255.255" \
        && [ "$(xsel '//interfaces/lan/if' "$xml_file")" = "em1" ] \
        && [ "$(xsel '//interfaces/lan/ipaddr' "$xml_file")" = "192.168.10.1" ] \
        && [ "$(xsel '//interfaces/opt1/if' "$xml_file")" = "vlan0" ] \
        && [ "$(xsel '//interfaces/opt2/ipaddr' "$xml_file")" = "dhcp" ] \
        && [ "$(xsel '//interfaces/opt3/if' "$xml_file")" = "em3" ]
}

# ---------------------------------------------------------------- 13
# Context with NO ETH*/ETHERNET* variables and net.pid present -> existing WAN/LAN untouched
t13() {
    setup_sandbox t13
    add_iface vtnet0 "02:00:00:00:00:11" UP "WAN" "10.0.0.10" "255.255.255.0"
    add_iface vtnet1 "02:00:00:00:00:22" UP "LAN" "192.168.10.1" "255.255.255.0"
    "$REAL_XMLSTARLET" ed -L \
        -s "//interfaces" -t elem -n wan -v "" \
        -s "//interfaces/wan" -t elem -n if -v "vtnet0" \
        -s "//interfaces/wan" -t elem -n ipaddr -v "10.0.0.10" \
        -s "//interfaces" -t elem -n lan -v "" \
        -s "//interfaces/lan" -t elem -n if -v "vtnet1" \
        -s "//interfaces/lan" -t elem -n ipaddr -v "192.168.10.1" \
        "$xml_file"
    echo "add" > "$PID"
    cat > "$d/mnt/context.sh" <<'EOF'
SET_HOSTNAME="no-eth-host-13"
EOF
    run_sandbox || return 1
    [ "$(xsel '//interfaces/wan/ipaddr' "$xml_file")" = "10.0.0.10" ] \
        && [ "$(xsel '//interfaces/lan/ipaddr' "$xml_file")" = "192.168.10.1" ] \
        && [ "$(xsel '//system/hostname' "$xml_file")" = "no-eth-host-13" ] \
        && [ ! -f "$PID" ]
}

# ---------------------------------------------------------------- 14
# Detached managed NIC removed from XML (with & without net.pid) while WAN and VLAN stay intact
t14() {
    setup_sandbox t14
    add_iface vtnet0 "02:00:00:00:00:11" UP "" "10.0.0.10" "255.255.255.0"
    add_iface vtnet1 "02:00:00:00:00:22" UP "" "192.168.10.1" "255.255.255.0"
    add_iface vlan0 "02:00:00:00:00:11" UP "VLAN10" "172.16.10.1" "255.255.255.0"
    "$REAL_XMLSTARLET" ed -L \
        -s "//interfaces" -t elem -n opt1 -v "" \
        -s "//interfaces/opt1" -t elem -n descr -v "VLAN10" \
        -s "//interfaces/opt1" -t elem -n if -v "vlan0" \
        -s "//interfaces/opt1" -t elem -n ipaddr -v "172.16.10.1" \
        -s "//interfaces/opt1" -t elem -n subnet -v "24" "$xml_file"
    cat > "$d/mnt/context.sh" <<'EOF'
ETH0_MAC="02:00:00:00:00:11"
ETH0_IP="198.51.100.14"
ETH0_MASK="255.255.255.0"
ETH0_TYPE="wan"
ETH1_MAC="02:00:00:00:00:22"
ETH1_IP="192.168.10.1"
ETH1_MASK="255.255.255.0"
ETH1_TYPE="lan"
EOF
    run_sandbox || return 1
    [ "$(xcount '//interfaces/lan' "$xml_file")" -eq 1 ] || return 1

    # Detach vtnet1 without net.pid (and without ETH1 in context) -> stale managed lan removed, wan & opt1 kept
    remove_iface vtnet1
    cat > "$d/mnt/context.sh" <<'EOF'
ETH0_MAC="02:00:00:00:00:11"
ETH0_IP="198.51.100.14"
ETH0_MASK="255.255.255.0"
ETH0_TYPE="wan"
EOF
    run_sandbox || return 1
    [ "$(xcount '//interfaces/lan' "$xml_file")" -eq 0 ] \
        && [ "$(xsel '//interfaces/wan/if' "$xml_file")" = "vtnet0" ] \
        && [ "$(xsel '//interfaces/opt1/if' "$xml_file")" = "vlan0" ]
}

# ---------------------------------------------------------------- 15
# PFCTL=NO / PFCTL=YES idempotency in reload-iface.sh (pfctlcontext.pid not rewritten)
t15() {
    setup_sandbox t15
    cat > "$d/mnt/context.sh" <<'EOF'
PFCTL="NO"
EOF
    run_sandbox || return 1
    [ -f "$d/pfctlcontext.pid" ] || return 1
    st1=$(file_stamp "$d/pfctlcontext.pid")
    sleep 1
    reset_counters
    run_sandbox || return 1
    [ "$(file_stamp "$d/pfctlcontext.pid")" = "$st1" ] \
        && ! grep -Eq 'pfctl -(d|e)' "$PFCTL_LOG" || return 1

    cat > "$d/mnt/context.sh" <<'EOF'
PFCTL="YES"
EOF
    run_sandbox || return 1
    [ ! -e "$d/pfctlcontext.pid" ] || return 1

    # Stale pid file while PF already Enabled -> cleaned once, next run does 0 pfctl -e
    echo "99999" > "$d/pfctlcontext.pid"
    reset_counters
    run_sandbox || return 1
    [ ! -e "$d/pfctlcontext.pid" ] && ! grep -Eq 'pfctl -(d|e)' "$PFCTL_LOG"
}

# ---------------------------------------------------------------- 16
# RC_RELOAD_ALL=YES + RC_RELOAD_IFACE=YES combined -> restartallwan called once (not twice)
t16() {
    setup_sandbox t16
    cat > "$d/mnt/context.sh" <<'EOF'
RC_RELOAD_ALL="YES"
RC_RELOAD_IFACE="YES"
EOF
    run_sandbox || return 1
    [ "$(count_lines "$RELOAD_ALL_COUNT_FILE")" -eq 1 ] \
        && [ "$(count_lines "$RESTART_COUNT_FILE")" -eq 1 ]
}

# ---------------------------------------------------------------- 17
# addsshkey.sh idempotency -> 0 mktemp/cp/mv in /cf/conf and untouched authorized_keys
t17() {
    setup_sandbox t17
    cat > "$d/mnt/context.sh" <<EOF
SSH_PUBLIC_KEY="$SSH_TEST_KEY"
EOF
    run_sandbox || return 1
    ak_md5=$(file_md5 "$AUTHORIZED_KEYS_FILE")
    xml_md5=$(file_md5 "$xml_file")
    reset_counters
    run_sandbox || return 1
    [ "$(count_lines "$SSH_TMP_COUNT_FILE")" -eq 0 ] \
        && [ "$(count_lines "$AUTH_KEYS_WRITE_COUNT_FILE")" -eq 0 ] \
        && [ "$(count_lines "$MV_COUNT_FILE")" -eq 0 ] \
        && [ "$(file_md5 "$AUTHORIZED_KEYS_FILE")" = "$ak_md5" ] \
        && [ "$(file_md5 "$xml_file")" = "$xml_md5" ]
}

# ---------------------------------------------------------------- 18
# DNS edge cases (1 DNS, 2 DNS, ETHERNET0_DNS, missing <dnsserver>/<hostname>)
t18() {
    setup_sandbox t18
    "$REAL_XMLSTARLET" ed -L -d "//system/dnsserver" -d "//system/hostname" "$xml_file"
    cat > "$d/mnt/context.sh" <<'EOF'
SET_HOSTNAME="dns-edge-18"
ETHERNET0_DNS="9.9.9.9"
EOF
    run_sandbox || return 1
    [ "$(xcount '//system/dnsserver' "$xml_file")" -eq 1 ] \
        && [ "$(xsel '//system/dnsserver[1]' "$xml_file")" = "9.9.9.9" ] \
        && [ "$(xsel '//system/hostname' "$xml_file")" = "dns-edge-18" ] \
        && [ "$(grep -c '^nameserver ' "$d/resolv.conf")" -eq 1 ] || return 1
    reset_counters
    run_sandbox || return 1
    [ "$(count_lines "$MV_COUNT_FILE")" -eq 0 ] \
        && [ "$(count_lines "$RESOLV_WRITE_COUNT_FILE")" -eq 0 ] \
        && [ "$(count_lines "$HOSTNAME_LOG")" -eq 0 ]
}

# ---------------------------------------------------------------- 19
# Invalid interface IP or non-contiguous netmask rejected BEFORE ifconfig/route
t19() {
    setup_sandbox t19
    add_iface re0 "02:00:00:00:00:11" UP "WAN" "10.0.0.10" "255.255.255.0"
    cat > "$d/mnt/context.sh" <<'EOF'
ETH0_MAC="02:00:00:00:00:11"
ETH0_IP="198.51.100.19"
ETH0_MASK="255.0.255.0"
ETH0_TYPE="wan"
EOF
    rc=0; run_sandbox || rc=$?
    [ "$rc" -eq 1 ] \
        && [ "$(count_lines "$IFACE_LOG")" -eq 0 ] \
        && [ "$(count_lines "$MV_COUNT_FILE")" -eq 0 ] \
        && [ "$(iface_primary_ip re0)" = "10.0.0.10" ] \
        && grep -q 'error_class=PERMANENT' "$PFCTX_EVENT_DIR"/failed.*
}

# ---------------------------------------------------------------- 20
# Gateway detection deduplication across ETHx_GATEWAY and ETHERNETx_GATEWAY
t20() {
    setup_sandbox t20
    add_iface re0 "02:00:00:00:00:11" UP "WAN" "198.51.100.20" "255.255.255.0"
    cat > "$d/mnt/context.sh" <<'EOF'
ETH0_MAC="02:00:00:00:00:11"
ETH0_IP="198.51.100.20"
ETH0_MASK="255.255.255.0"
ETH0_GATEWAY="198.51.100.1"
ETH0_TYPE="wan"
ETHERNET0_MAC="02:00:00:00:00:11"
ETHERNET0_GATEWAY="198.51.100.254"
EOF
    run_sandbox || return 1
    [ "$(cur_default_gw)" = "198.51.100.1" ] \
        && [ "$(xsel '//gateways/gateway_item[name="WANGW"]/gateway' "$xml_file")" = "198.51.100.1" ]
}

# ---------------------------------------------------------------- 21
# D-01 RED/GREEN: ifconfig -l failure or empty output fails closed without deleting WAN/LAN
t21() {
    setup_sandbox t21a
    add_iface vtnet0 "02:00:00:00:00:11" UP "WAN" "10.0.0.10" "255.255.255.0"
    add_iface vtnet1 "02:00:00:00:00:22" UP "LAN" "192.168.10.1" "255.255.255.0"
    cat > "$d/mnt/context.sh" <<'EOF'
ETH0_MAC="02:00:00:00:00:11"
ETH0_IP="10.0.0.10"
ETH0_MASK="255.255.255.0"
ETH0_TYPE="wan"
ETH1_MAC="02:00:00:00:00:22"
ETH1_IP="192.168.10.1"
ETH1_MASK="255.255.255.0"
ETH1_TYPE="lan"
EOF
    run_sandbox || return 1
    [ "$(xcount '//interfaces/wan' "$xml_file")" -eq 1 ] && [ "$(xcount '//interfaces/lan' "$xml_file")" -eq 1 ] || return 1

    # Wrap ifconfig to fail on -l (rc=1)
    mkdir -p "$d/fail_bin"
    sed "s|^PATH=|PATH=$d/fail_bin:|" "$d/ContextOnly" > "$d/ContextOnly.fail"
    chmod +x "$d/ContextOnly.fail"
    cat > "$d/fail_bin/ifconfig" <<EOF
#!/bin/sh
if [ "\${1:-}" = "-l" ]; then exit 1; fi
exec "$MOCK_BIN/ifconfig" "\$@"
EOF
    chmod +x "$d/fail_bin/ifconfig"
    : > "$MV_COUNT_FILE"
    rc=0; sh "$d/ContextOnly.fail" || rc=$?
    [ "$rc" -eq 1 ] \
        && [ "$(count_lines "$MV_COUNT_FILE")" -eq 0 ] \
        && [ "$(xcount '//interfaces/wan' "$xml_file")" -eq 1 ] \
        && [ "$(xcount '//interfaces/lan' "$xml_file")" -eq 1 ] || return 1

    # Wrap ifconfig to return empty output on -l (rc=0)
    cat > "$d/fail_bin/ifconfig" <<EOF
#!/bin/sh
if [ "\${1:-}" = "-l" ]; then exit 0; fi
exec "$MOCK_BIN/ifconfig" "\$@"
EOF
    chmod +x "$d/fail_bin/ifconfig"
    : > "$MV_COUNT_FILE"
    rc=0; sh "$d/ContextOnly.fail" || rc=$?
    [ "$rc" -eq 1 ] \
        && [ "$(count_lines "$MV_COUNT_FILE")" -eq 0 ] \
        && [ "$(xcount '//interfaces/wan' "$xml_file")" -eq 1 ] \
        && [ "$(xcount '//interfaces/lan' "$xml_file")" -eq 1 ]
}

# ---------------------------------------------------------------- 22
# D-01 RED/GREEN: omitted TYPE preserves existing XML WAN/LAN role; per-iface ifconfig error fails closed
t22() {
    setup_sandbox t22
    add_iface vtnet0 "02:00:00:00:00:11" UP "WAN" "10.0.0.10" "255.255.255.0"
    add_iface vtnet1 "02:00:00:00:00:22" UP "LAN" "192.168.10.1" "255.255.255.0"
    cat > "$d/mnt/context.sh" <<'EOF'
ETH0_MAC="02:00:00:00:00:11"
ETH0_IP="10.0.0.10"
ETH0_MASK="255.255.255.0"
ETH0_TYPE="wan"
ETH1_MAC="02:00:00:00:00:22"
ETH1_IP="192.168.10.1"
ETH1_MASK="255.255.255.0"
ETH1_TYPE="lan"
EOF
    run_sandbox || return 1

    # Re-run with ETH0_TYPE omitted (plus new NIC without TYPE -> opt1): wan must stay wan, not demote to opt1
    add_iface vtnet2 "02:00:00:00:00:33" UP "" "" ""
    cat > "$d/mnt/context.sh" <<'EOF'
ETH0_MAC="02:00:00:00:00:11"
ETH0_IP="10.0.0.10"
ETH0_MASK="255.255.255.0"
ETH1_MAC="02:00:00:00:00:22"
ETH1_IP="192.168.10.1"
ETH1_MASK="255.255.255.0"
ETH1_TYPE="lan"
ETH2_MAC="02:00:00:00:00:33"
ETH2_IP="172.16.0.1"
ETH2_MASK="255.255.255.0"
EOF
    run_sandbox || return 1
    [ "$(xcount '//interfaces/wan' "$xml_file")" -eq 1 ] \
        && [ "$(xsel '//interfaces/wan/if' "$xml_file")" = "vtnet0" ] \
        && [ "$(xcount '//interfaces/lan' "$xml_file")" -eq 1 ] \
        && [ "$(xsel '//interfaces/opt1/if' "$xml_file")" = "vtnet2" ] || return 1

    # Renamed NIC (vtnet0 -> re0) with same MAC and omitted ETH0_TYPE must STILL preserve wan
    rm -f "$MOCK_NET_DIR/ifaces/vtnet0"
    grep -vx 'vtnet0' "$MOCK_NET_DIR/if_order" > "$MOCK_NET_DIR/if_order.tmp" && mv "$MOCK_NET_DIR/if_order.tmp" "$MOCK_NET_DIR/if_order"
    add_iface re0 "02:00:00:00:00:11" UP "WAN" "10.0.0.10" "255.255.255.0"
    run_sandbox || return 1
    [ "$(xcount '//interfaces/wan' "$xml_file")" -eq 1 ] \
        && [ "$(xsel '//interfaces/wan/if' "$xml_file")" = "re0" ] || return 1

    # Per-interface ifconfig failure on re0 must fail closed without deleting wan
    mkdir -p "$d/fail_if_bin"
    sed "s|^PATH=|PATH=$d/fail_if_bin:|" "$d/ContextOnly" > "$d/ContextOnly.fail_if"
    chmod +x "$d/ContextOnly.fail_if"
    cat > "$d/fail_if_bin/ifconfig" <<EOF
#!/bin/sh
if [ "\${1:-}" = "re0" ]; then exit 1; fi
exec "$MOCK_BIN/ifconfig" "\$@"
EOF
    chmod +x "$d/fail_if_bin/ifconfig"
    : > "$MV_COUNT_FILE"
    rc=0; sh "$d/ContextOnly.fail_if" || rc=$?
    [ "$rc" -eq 1 ] \
        && [ "$(count_lines "$MV_COUNT_FILE")" -eq 0 ] \
        && [ "$(xcount '//interfaces/wan' "$xml_file")" -eq 1 ]
}

# ---------------------------------------------------------------- 23
# D-12 RED/GREEN: symlink CONTEXT_MOUNT / CONTEXT_FILE rejected fail-closed,
# non-cd9660 mount not unmounted, and symlink AUTHORIZED_KEYS_FILE rejected by addsshkey.sh
t23() {
    # (a) Symlink at CONTEXT_FILE rejected fail-closed (PERMANENT invalid_context_file)
    setup_sandbox t23a
    printf 'SET_HOSTNAME="symlink-ctx-23a"\n' > "$d/real_ctx.sh"
    ln -s "$d/real_ctx.sh" "$d/mnt/context.sh"
    rc=0; run_sandbox || rc=$?
    [ "$rc" -eq 1 ] && [ "$(count_lines "$MV_COUNT_FILE")" -eq 0 ] \
        && grep -q 'Refusing symlink context file' "$LOG" || return 1

    # (b) Symlink at AUTHORIZED_KEYS_FILE rejected fail-closed by addsshkey.sh
    setup_sandbox t23b
    printf 'KEEP-SSH\n' > "$d/victim_ak"
    ln -s "$d/victim_ak" "$d/authorized_keys"
    cat > "$d/mnt/context.sh" <<'EOF'
SSH_PUBLIC_KEY="ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIG8f2zJ4M9xN0m2r8V9lK2vN1pQ4sT6uW8yZ0aB2cD4e test23@host"
EOF
    rc=0; run_sandbox || rc=$?
    [ "$rc" -eq 1 ] \
        && [ "$(cat "$d/victim_ak")" = "KEEP-SSH" ] \
        && grep -q 'symlink or directory at' "$LOG"
}

# SSH-only XML update after an unchanged main sync must not inherit a forged
# primary-sync flag and leave a spurious service apply marker.
t24() {
    setup_sandbox t24
    export PFCTX_APPLY_PENDING_FILE="$d/apply.pending" _ctx_primary_sync=1
    cat > "$d/mnt/context.sh" <<EOF
_ctx_primary_sync=1
SSH_PUBLIC_KEY="$SSH_TEST_KEY"
EOF
    run_sandbox || return 1
    [ ! -e "$PFCTX_APPLY_PENDING_FILE" ] && [ -s "$AUTHORIZED_KEYS_FILE" ] \
        && [ "$(count_lines "$RESTART_COUNT_FILE")" -eq 0 ]
}

# SSH has a separate XML commit after reload; its cache obligation must also
# survive a kill between rename and cache invalidation without forcing reload.
t25() {
    setup_sandbox t25
    export PFCTX_APPLY_PENDING_FILE="$d/apply.pending"
    cat > "$d/mnt/context.sh" <<EOF
SSH_PUBLIC_KEY="$SSH_TEST_KEY"
EOF
    printf 'stale cache\n' > "$PFCTX_CONFIG_CACHE"
    touch -t 203001010000 "$PFCTX_CONFIG_CACHE"
    export MOCK_MV_AFTER_HOOK=": > '$d/moved'; while [ ! -e '$d/move_go' ]; do sleep 0.05; done"
    sh "$d/ContextOnly" & ctx_pid=$!
    wait_for_file "$d/moved" || { : > "$d/move_go"; kill "$ctx_pid" 2>/dev/null || true; wait "$ctx_pid" 2>/dev/null || true; return 1; }
    marker_ok=0
    if [ -f "$PFCTX_APPLY_PENDING_FILE" ] \
        && [ "$(sed -n 's/^config_hash=//p' "$PFCTX_APPLY_PENDING_FILE")" = "$(file_md5 "$xml_file")" ]; then
        marker_ok=1
    fi
    kill -KILL "$ctx_pid"; : > "$d/move_go"; wait "$ctx_pid" 2>/dev/null || true
    unset MOCK_MV_AFTER_HOOK
    t_lock_wait 5 "$PFCTX_RUN_LOCK" || return 1
    [ "$marker_ok" -eq 1 ] || return 1
    run_sandbox || return 1
    [ ! -e "$PFCTX_CONFIG_CACHE" ] && [ ! -e "$PFCTX_APPLY_PENDING_FILE" ] \
        && [ -s "$AUTHORIZED_KEYS_FILE" ] && [ "$(count_lines "$RESTART_COUNT_FILE")" -eq 0 ]
}

# A direct invocation has no claimed event. The apply marker must wake up the
# queue after SIGKILL between the SSH XML commit and the authorized_keys rename.
t26() {
    setup_sandbox t26
    export PFCTX_APPLY_PENDING_FILE="$d/apply.pending"
    printf 'SSH_PUBLIC_KEY="%s"\n' "$SSH_TEST_KEY" > "$d/mnt/context.sh"
    export MOCK_AUTH_BEFORE_RENAME=": > '$d/ssh_ready'; while [ ! -e '$d/ssh_go' ]; do sleep 0.05; done; exit 1"
    sh "$d/ContextOnly" & ctx_pid=$!
    wait_for_file "$d/ssh_ready" || { : > "$d/ssh_go"; kill "$ctx_pid" 2>/dev/null || true; wait "$ctx_pid" 2>/dev/null || true; return 1; }
    kill -KILL "$ctx_pid"; : > "$d/ssh_go"; wait "$ctx_pid" 2>/dev/null || true
    unset MOCK_AUTH_BEFORE_RENAME
    t_lock_wait 5 "$PFCTX_RUN_LOCK" || return 1

    [ -n "$(xsel "//user[name='admin']/authorizedkeys" "$xml_file")" ] \
        && [ ! -s "$AUTHORIZED_KEYS_FILE" ] \
        && [ -f "$PFCTX_APPLY_PENDING_FILE" ] || return 1
    committed_hash=$(file_md5 "$xml_file")
    run_queue || return 1
    [ "$(file_md5 "$xml_file")" = "$committed_hash" ] \
        && grep -Fxq "$SSH_TEST_KEY" "$AUTHORIZED_KEYS_FILE" \
        && [ ! -e "$PFCTX_APPLY_PENDING_FILE" ] \
        && [ "$(count_lines "$RESTART_COUNT_FILE")" -eq 0 ] \
        && [ "$(count_lines "$RELOAD_ALL_COUNT_FILE")" -eq 0 ]
}

# A WebGUI revocation between main sync and reload must win over an older SSH intent.
t27() {
    setup_sandbox t27
    export PFCTX_APPLY_PENDING_FILE="$d/apply.pending"
    printf 'SSH_PUBLIC_KEY="%s"\n' "$SSH_TEST_KEY" > "$d/mnt/context.sh"
    key_b64=$(printf '%s\n' "$SSH_TEST_KEY" | base64 | tr -d '\n')
    key_hash=$(printf '%s' "$SSH_TEST_KEY" | "$PHP_REAL" -r 'echo hash("sha256", stream_get_contents(STDIN));')
    saved_base=$(file_md5 "$xml_file")
    "$REAL_XMLSTARLET" ed -L -s "//user[name='admin']" -t elem -n authorizedkeys -v "$key_b64" "$xml_file" || return 1
    saved_ssh=$(file_md5 "$xml_file")
    printf 'pending=1\nreload_all=NO\nreload_iface=NO\nconfig_hash=%s\nrun_id=old.ssh\nssh_key_hash=%s\nssh_base_hash=%s\n' \
        "$saved_ssh" "$key_hash" "$saved_base" > "$PFCTX_APPLY_PENDING_FILE"
    "$REAL_XMLSTARLET" ed -d "//user[name='admin']/authorizedkeys" -u /pfsense/system/domain -v gui.example "$xml_file" > "$d/gui.xml" || return 1
    {
        printf '"%s" %s "%s" cp "%s" "%s" || exit 1\n' "$T_LOCK_BIN" "$T_LOCK_HOLD" "$PFCTX_CONFIG_LOCK" "$d/gui.xml" "$xml_file"
        cat "$d/modules/reload-iface.sh"
    } > "$d/reload.inject"
    mv "$d/reload.inject" "$d/modules/reload-iface.sh"

    rc=0; run_sandbox || rc=$?
    [ "$rc" -eq 1 ] && cmp -s "$xml_file" "$d/gui.xml" \
        && [ ! -s "$AUTHORIZED_KEYS_FILE" ] \
        && grep -Fxq "config_hash=$saved_ssh" "$PFCTX_APPLY_PENDING_FILE" \
        && t_lock_try "$PFCTX_RUN_LOCK"
}

# ND-02 end to end: two keys with a password change (pfSense local_user_set()
# rewrites authorized_keys from XML) and a later re-run as after a reboot.
t28() {
    setup_sandbox t28
    export PFCTX_APPLY_PENDING_FILE="$d/apply.pending" MOCK_PFSENSE_AK=1
    second="ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIMockSecondKey00000000000000000000000002 ops@test"
    b64=$(printf '%s\n' "$SSH_TEST_KEY" | base64 | tr -d '\n')
    "$REAL_XMLSTARLET" ed -L -s "//user[name='admin']" -t elem -n authorizedkeys -v "$b64" "$xml_file" || return 1
    printf '%s\n' "$SSH_TEST_KEY" > "$AUTHORIZED_KEYS_FILE"
    printf 'SSH_PUBLIC_KEY="%s\n%s"\nPASSWORD="Strong!Pass91"\n' "$SSH_TEST_KEY" "$second" > "$d/mnt/context.sh"
    run_sandbox || return 1
    both() {
        xsel "//user[name='admin']/authorizedkeys" "$xml_file" | base64 -d > "$d/xml.keys"
        for k in "$SSH_TEST_KEY" "$second"; do
            [ "$(grep -Fxc "$k" "$d/xml.keys")" -eq 1 ] && [ "$(grep -Fxc "$k" "$AUTHORIZED_KEYS_FILE")" -eq 1 ] || return 1
        done
    }
    both && [ ! -e "$PFCTX_APPLY_PENDING_FILE" ] || return 1
    # second password change: pfSense rewrites the file from XML
    printf 'SSH_PUBLIC_KEY="%s\n%s"\nPASSWORD="Other!Pass92"\n' "$SSH_TEST_KEY" "$second" > "$d/mnt/context.sh"
    printf 'stale\n' > "$AUTHORIZED_KEYS_FILE"
    run_sandbox || return 1
    both && ! grep -qx stale "$AUTHORIZED_KEYS_FILE" || return 1
    # reboot: pfSense rewrites the file from XML again, re-run changes nothing
    cp "$d/xml.keys" "$AUTHORIZED_KEYS_FILE"
    h1=$(file_md5 "$xml_file"); h2=$(file_md5 "$AUTHORIZED_KEYS_FILE")
    run_sandbox || return 1
    both && [ "$(file_md5 "$xml_file")" = "$h1" ] && [ "$(file_md5 "$AUTHORIZED_KEYS_FILE")" = "$h2" ] \
        && [ "$(count_lines "$CHANGEPASS_COUNT_FILE")" -ge 1 ]
}

# ---------------------------------------------------------------- 29
# CODE-1/A1: interface sync (create, add and deduplicate <enable>) edits only managed
# interfaces; foreign <enable>YES</enable> and equal <descr> values stay as they were.
t29() {
    setup_sandbox t29
    add_iface vtnet0 "02:00:00:00:00:11" UP "" "10.0.0.10" "255.255.255.0"
    add_iface vtnet1 "02:00:00:00:00:22" UP "" "10.0.1.10" "255.255.255.0"
    add_iface vtnet2 "02:00:00:00:00:33" UP "" "10.0.2.10" "255.255.255.0"
    cat > "$xml_file" <<'EOF'
<?xml version="1.0"?>
<pfsense>
  <system>
    <hostname>pfsense-test</hostname>
    <domain>localdomain</domain>
  </system>
  <interfaces>
    <lan>
      <descr><![CDATA[LAN]]></descr>
      <if>vtnet1</if>
      <spoofmac>02:00:00:00:00:22</spoofmac>
      <ipaddr>10.0.1.10</ipaddr>
      <subnet>24</subnet>
    </lan>
    <opt1>
      <descr><![CDATA[OPT1]]></descr>
      <enable></enable>
      <enable></enable>
      <if>vtnet2</if>
      <spoofmac>02:00:00:00:00:33</spoofmac>
      <ipaddr>10.0.2.10</ipaddr>
      <subnet>24</subnet>
    </opt1>
  </interfaces>
  <nat>
    <rule><enable>YES</enable><descr>WAN</descr></rule>
    <rule><enable>YES</enable><descr>LAN</descr></rule>
    <rule><enable>YES</enable><descr>OPT1</descr></rule>
  </nat>
</pfsense>
EOF
    cat > "$d/mnt/context.sh" <<'EOF'
ETH0_MAC="02:00:00:00:00:11"
ETH0_IP="198.51.100.5"
ETH0_MASK="255.255.255.0"
ETH0_TYPE="wan"
ETH1_MAC="02:00:00:00:00:22"
ETH1_IP="192.168.99.5"
ETH1_MASK="255.255.255.0"
ETH1_TYPE="lan"
ETH2_MAC="02:00:00:00:00:33"
ETH2_IP="172.16.5.5"
ETH2_MASK="255.255.255.0"
ETH2_TYPE="opt1"
EOF
    run_sandbox || return 1
    for _t29_n in WAN LAN OPT1; do
        [ "$(xcount "//nat/rule[enable='YES' and descr='${_t29_n}']" "$xml_file")" -eq 1 ] || return 1
    done
    # XPath cannot see a CDATA wrapper, so the foreign section is also checked as text.
    ! sed -n '/<nat>/,/<\/nat>/p' "$xml_file" | grep -q 'CDATA' || return 1
    for _t29_r in wan:WAN lan:LAN opt1:OPT1; do
        _t29_x="//interfaces/${_t29_r%%:*}"
        [ "$(xcount "$_t29_x/enable" "$xml_file")" -eq 1 ] || return 1
        [ "$(xcount "$_t29_x/enable[. = '']" "$xml_file")" -eq 1 ] || return 1
        [ "$(xsel "$_t29_x/descr" "$xml_file")" = "${_t29_r#*:}" ] || return 1
    done
    xml_md5=$(file_md5 "$xml_file")
    reset_counters
    run_sandbox || return 1
    [ "$(count_lines "$MV_COUNT_FILE")" -eq 0 ] \
        && [ "$(file_md5 "$xml_file")" = "$xml_md5" ]
}

# ---------------------------------------------------------------- 30
# CODE-3/A3: an explicit optN request is reserved; an earlier NIC without TYPE cannot take it.
t30() {
    setup_sandbox t30
    add_iface vtnet0 "02:00:00:00:00:11" UP "" "10.0.0.10" "255.255.255.0"
    add_iface vtnet1 "02:00:00:00:00:22" UP "" "10.0.1.10" "255.255.255.0"
    cat > "$d/mnt/context.sh" <<'EOF'
ETH0_MAC="02:00:00:00:00:11"
ETH0_IP="198.51.100.5"
ETH0_MASK="255.255.255.0"
ETH1_MAC="02:00:00:00:00:22"
ETH1_IP="192.168.99.5"
ETH1_MASK="255.255.255.0"
ETH1_TYPE="opt1"
EOF
    run_sandbox || return 1
    [ "$(xcount '//interfaces/*' "$xml_file")" -eq 2 ] \
        && [ "$(xsel '//interfaces/opt1/if' "$xml_file")" = "vtnet1" ] \
        && [ "$(xsel '//interfaces/opt2/if' "$xml_file")" = "vtnet0" ]
}

# ---------------------------------------------------------------- 31
# CODE-2/A2: unrecognized TYPE (leading zero, suffix, opt0) is warned about and gets a free
# OPT role; it never reaches XPath, an element name or shell arithmetic.
t31() {
    setup_sandbox t31
    add_iface vtnet0 "02:00:00:00:00:11" UP "" "10.0.0.10" "255.255.255.0"
    add_iface vtnet1 "02:00:00:00:00:22" UP "" "10.0.1.10" "255.255.255.0"
    add_iface vtnet2 "02:00:00:00:00:33" UP "" "10.0.2.10" "255.255.255.0"
    add_iface vtnet3 "02:00:00:00:00:44" UP "" "10.0.3.10" "255.255.255.0"
    add_iface vtnet4 "02:00:00:00:00:55" UP "" "10.0.4.10" "255.255.255.0"
    cat > "$d/mnt/context.sh" <<'EOF'
ETH0_MAC="02:00:00:00:00:11"
ETH0_IP="198.51.100.5"
ETH0_MASK="255.255.255.0"
ETH0_TYPE="opt08"
ETH1_MAC="02:00:00:00:00:22"
ETH1_IP="192.168.99.5"
ETH1_MASK="255.255.255.0"
ETH1_TYPE="opt1x/y"
ETH2_MAC="02:00:00:00:00:33"
ETH2_IP="172.16.5.5"
ETH2_MASK="255.255.255.0"
ETH2_TYPE="opt0"
ETH3_MAC="02:00:00:00:00:44"
ETH3_IP="172.16.6.5"
ETH3_MASK="255.255.255.0"
ETH3_TYPE="OPT2"
ETH4_MAC="02:00:00:00:00:55"
ETH4_IP="172.16.7.5"
ETH4_MASK="255.255.255.0"
ETH4_TYPE="opt99999999999999999999"
EOF
    run_sandbox || return 1
    [ "$(xcount '//interfaces/*' "$xml_file")" -eq 5 ] || return 1
    for _t31_p in opt1:vtnet0 opt2:vtnet3 opt3:vtnet1 opt4:vtnet2 opt5:vtnet4; do
        [ "$(xsel "//interfaces/${_t31_p%%:*}/if" "$xml_file")" = "${_t31_p#*:}" ] || return 1
    done
    [ "$(grep -c 'Unrecognized TYPE' "$LOG")" -eq 4 ] || return 1
    xml_md5=$(file_md5 "$xml_file")
    reset_counters
    run_sandbox || return 1
    [ "$(count_lines "$MV_COUNT_FILE")" -eq 0 ] \
        && [ "$(file_md5 "$xml_file")" = "$xml_md5" ]
}

# ---------------------------------------------------------------- 32
# CODE-4/A4: assignments on virtual interfaces are third-party even when their spoofmac
# equals a context MAC.
t32() {
    setup_sandbox t32
    add_iface vtnet0 "02:00:00:00:00:11" UP "" "10.0.0.10" "255.255.255.0"
    add_iface "vtnet0.100" "02:00:00:00:00:11" UP "VLAN100" "172.16.100.1" "255.255.255.0"
    add_iface bridge0 "02:00:00:00:00:11" UP "BR0" "172.16.200.1" "255.255.255.0"
    cat > "$xml_file" <<'EOF'
<?xml version="1.0"?>
<pfsense>
  <system>
    <hostname>pfsense-test</hostname>
    <domain>localdomain</domain>
  </system>
  <interfaces>
    <opt1>
      <descr>VLAN100</descr>
      <enable></enable>
      <if>vtnet0.100</if>
      <spoofmac>02:00:00:00:00:11</spoofmac>
      <ipaddr>172.16.100.1</ipaddr>
      <subnet>24</subnet>
    </opt1>
    <opt2>
      <descr>BR0</descr>
      <enable></enable>
      <if>bridge0</if>
      <spoofmac>02:00:00:00:00:11</spoofmac>
      <ipaddr>172.16.200.1</ipaddr>
      <subnet>24</subnet>
    </opt2>
  </interfaces>
</pfsense>
EOF
    cat > "$d/mnt/context.sh" <<'EOF'
ETH0_MAC="02:00:00:00:00:11"
ETH0_IP="198.51.100.5"
ETH0_MASK="255.255.255.0"
ETH0_TYPE="wan"
EOF
    run_sandbox || return 1
    [ "$(xcount '//interfaces/*' "$xml_file")" -eq 3 ] \
        && [ "$(xsel '//interfaces/wan/if' "$xml_file")" = "vtnet0" ] \
        && [ "$(xsel '//interfaces/opt1/if' "$xml_file")" = "vtnet0.100" ] \
        && [ "$(xsel '//interfaces/opt1/ipaddr' "$xml_file")" = "172.16.100.1" ] \
        && [ "$(xsel '//interfaces/opt2/if' "$xml_file")" = "bridge0" ] \
        && [ "$(xsel '//interfaces/opt2/ipaddr' "$xml_file")" = "172.16.200.1" ]
}

# ---------------------------------------------------------------- 33
# CODE-5/A5: a duplicated role element rejects the run before any change; no copy is deleted.
t33() {
    setup_sandbox t33
    add_iface vtnet0 "02:00:00:00:00:11" UP "" "10.0.0.10" "255.255.255.0"
    add_iface vtnet1 "02:00:00:00:00:22" UP "" "10.0.1.10" "255.255.255.0"
    cat > "$xml_file" <<'EOF'
<?xml version="1.0"?>
<pfsense>
  <system>
    <hostname>pfsense-test</hostname>
    <domain>localdomain</domain>
  </system>
  <interfaces>
    <lan>
      <descr>LAN</descr>
      <enable></enable>
      <if>vtnet1</if>
      <spoofmac>02:00:00:00:00:22</spoofmac>
      <ipaddr>10.0.1.10</ipaddr>
      <subnet>24</subnet>
    </lan>
    <lan>
      <descr>LAN</descr>
      <enable></enable>
      <if>vtnet1</if>
      <spoofmac>02:00:00:00:00:22</spoofmac>
      <ipaddr>10.0.1.10</ipaddr>
      <subnet>24</subnet>
    </lan>
  </interfaces>
</pfsense>
EOF
    cat > "$d/mnt/context.sh" <<'EOF'
ETH0_MAC="02:00:00:00:00:11"
ETH0_IP="198.51.100.5"
ETH0_MASK="255.255.255.0"
ETH0_TYPE="wan"
ETH1_MAC="02:00:00:00:00:22"
ETH1_TYPE="lan"
EOF
    xml_md5=$(file_md5 "$xml_file")
    if run_sandbox; then return 1; fi
    [ "$(file_md5 "$xml_file")" = "$xml_md5" ] \
        && [ "$(count_lines "$IFACE_LOG")" -eq 0 ] \
        && [ "$(count_lines "$MV_COUNT_FILE")" -eq 0 ] \
        && grep -q "Duplicate interface role 'lan'" "$LOG"
}

# ---------------------------------------------------------------- 34
# A third-party role with a leading zero (<opt08>) must not break OPT numbering.
t34() {
    setup_sandbox t34
    add_iface vtnet0 "02:00:00:00:00:11" UP "" "10.0.0.10" "255.255.255.0"
    add_iface vtnet9 "02:00:00:00:00:99" UP "OPT08" "10.0.9.10" "255.255.255.0"
    cat > "$xml_file" <<'EOF'
<?xml version="1.0"?>
<pfsense>
  <system>
    <hostname>pfsense-test</hostname>
    <domain>localdomain</domain>
  </system>
  <interfaces>
    <opt08>
      <descr>OPT08</descr>
      <enable></enable>
      <if>vtnet9</if>
      <spoofmac>02:00:00:00:00:99</spoofmac>
      <ipaddr>10.0.9.10</ipaddr>
      <subnet>24</subnet>
    </opt08>
  </interfaces>
</pfsense>
EOF
    cat > "$d/mnt/context.sh" <<'EOF'
ETH0_MAC="02:00:00:00:00:11"
ETH0_IP="198.51.100.5"
ETH0_MASK="255.255.255.0"
ETH0_TYPE="opt1x"
EOF
    run_sandbox || return 1
    [ "$(xsel '//interfaces/opt1/if' "$xml_file")" = "vtnet0" ] \
        && [ "$(xsel '//interfaces/opt08/if' "$xml_file")" = "vtnet9" ]
}

# ---------------------------------------------------------------- 35
# CODE-6/A7: the early "cannot load lock.sh" record reports the installed version (or
# "unknown"), never a hardcoded release number.
t35() {
    setup_sandbox t35
    _t35_src="$SRC_DIR/etc/context.d"
    mkdir -p "${d:?}/fb/ctx/modules" || return 1
    # Rewrite /etc/context.d/{modules,VERSION} and PATH so installed host files on pfSense
    # are never loaded or reached when testing the missing-lock.sh emergency log path.
    for _t35_pair in \
        "$_t35_src/ContextOnly|$d/fb/ctx/ContextOnly" \
        "$_t35_src/modules/queue-runner.sh|$d/fb/ctx/modules/queue-runner.sh" \
        "$_t35_src/modules/pfctl_off|$d/fb/ctx/modules/pfctl_off" \
        "$_t35_src/modules/ResizeZfs|$d/fb/ctx/modules/ResizeZfs" \
        "$SRC_DIR/usr/local/etc/rc.d/pfcontext.sh|$d/fb/pfcontext.sh"; do
        _t35_in="${_t35_pair%%|*}"
        _t35_out="${_t35_pair#*|}"
        sed -e "s|/etc/context.d/modules/|$d/fb/no_modules/|g" \
            -e "s|/etc/context.d/VERSION|$d/fb/no_version|g" \
            -e "s|^PATH=.*|PATH=$MOCK_BIN:$T_SYS_PATH|" \
            -e "s|^export PATH=.*|export PATH=$MOCK_BIN:$T_SYS_PATH|" \
            "$_t35_in" > "$_t35_out" || return 1
    done
    printf '9.8.7\n' > "$d/fb/ctx/VERSION"
    : > "$d/fb/pf.pid"
    for _t35_s in ctx/ContextOnly ctx/modules/queue-runner.sh ctx/modules/pfctl_off \
        ctx/modules/ResizeZfs pfcontext.sh; do
        : > "$d/fb/log"
        _t35_rc=0
        (cd "$d/fb" && env -u PFCTX_MODULES_DIR -u PFCTX_VERSION PFCTX_LOG="$d/fb/log" \
            PFCTX_PF_PID_FILE="$d/fb/pf.pid" sh "./$_t35_s" start >/dev/null 2>&1) || _t35_rc=$?
        [ "$_t35_rc" -eq 1 ] || return 1
        _t35_want="9.8.7"
        [ "$_t35_s" = "pfcontext.sh" ] && _t35_want="unknown"
        grep -qF "[pfcontext:$_t35_want]" "$d/fb/log" || return 1
    done
}

# ---------------------------------------------------------------- 36
# OPT roles are bound to the NIC MAC: removing a NIC leaves a gap, other NICs keep their
# role and settings, and the next added NIC takes the free number with a clean node.
t36_ctx() {
    printf 'ETH%s_MAC="%s"\nETH%s_IP="%s"\nETH%s_MASK="255.255.255.0"\n' \
        "$1" "$2" "$1" "$3" "$1" >> "$d/mnt/context.sh"
    [ -z "${4:-}" ] || printf 'ETH%s_TYPE="%s"\n' "$1" "$4" >> "$d/mnt/context.sh"
}
t36_base() {
    : > "$d/mnt/context.sh"
    t36_ctx 0 "02:00:00:00:00:11" 198.51.100.5 wan
    t36_ctx 1 "02:00:00:00:00:22" 10.0.1.10 lan
}
# Args: role, expected MAC suffix ("-" means the role must be absent).
t36_role() {
    if [ "$2" = "-" ]; then
        [ "$(xcount "//interfaces/$1" "$xml_file")" -eq 0 ]
    else
        [ "$(xsel "//interfaces/$1/spoofmac" "$xml_file")" = "02:00:00:00:00:$2" ]
    fi
}
t36_setup() {
    setup_sandbox "$1"
    add_iface vtnet0 "02:00:00:00:00:11" UP "" "198.51.100.5" "255.255.255.0"
    add_iface vtnet1 "02:00:00:00:00:22" UP "" "10.0.1.10" "255.255.255.0"
    add_iface re0 "02:00:00:00:00:aa" UP "" "172.16.1.1" "255.255.255.0"
    add_iface re1 "02:00:00:00:00:bb" UP "" "172.16.2.1" "255.255.255.0"
    add_iface re2 "02:00:00:00:00:cc" UP "" "172.16.3.1" "255.255.255.0"
    t36_base
    t36_ctx 2 "02:00:00:00:00:aa" 172.16.1.1
    t36_ctx 3 "02:00:00:00:00:bb" 172.16.2.1
    t36_ctx 4 "02:00:00:00:00:cc" 172.16.3.1
    run_sandbox || return 1
    t36_role opt1 aa && t36_role opt2 bb && t36_role opt3 cc
}
t36() {
    t36_setup t36 || return 1
    "$REAL_XMLSTARLET" ed -L -s "//interfaces/opt1" -t elem -n mtu -v 1400 \
        -s "//interfaces/opt2" -t elem -n mtu -v 1300 "$xml_file"
    remove_iface re0
    t36_base
    t36_ctx 3 "02:00:00:00:00:bb" 172.16.2.1
    t36_ctx 4 "02:00:00:00:00:cc" 172.16.3.1
    run_sandbox || return 1
    t36_role opt1 - && t36_role opt2 bb && t36_role opt3 cc || return 1
    [ "$(xsel '//interfaces/opt2/mtu' "$xml_file")" = "1300" ] || return 1
    xml_md5=$(file_md5 "$xml_file")
    reset_counters
    run_sandbox || return 1
    [ "$(file_md5 "$xml_file")" = "$xml_md5" ] || return 1
    # A new NIC listed after the existing ones takes the free opt1.
    add_iface re3 "02:00:00:00:00:dd" UP "" "172.16.4.1" "255.255.255.0"
    t36_ctx 5 "02:00:00:00:00:dd" 172.16.4.1
    run_sandbox || return 1
    t36_role opt1 dd && t36_role opt2 bb && t36_role opt3 cc \
        && [ "$(xcount '//interfaces/opt1/mtu' "$xml_file")" -eq 0 ] \
        && [ "$(xsel '//interfaces/opt2/mtu' "$xml_file")" = "1300" ]
}

# ---------------------------------------------------------------- 37
# A new NIC listed before the existing ones, and a device renamed by the OS, must not move
# existing OPT roles; an explicit TYPE still wins over the remembered role.
t37() {
    t36_setup t37 || return 1
    remove_iface re0
    remove_iface re1
    remove_iface re2
    : > "$MOCK_NET_DIR/if_order"
    add_iface vtnet0 "02:00:00:00:00:11" UP "WAN" "198.51.100.5" "255.255.255.0"
    add_iface vtnet1 "02:00:00:00:00:22" UP "LAN" "10.0.1.10" "255.255.255.0"
    add_iface re0 "02:00:00:00:00:dd" UP "" "172.16.4.1" "255.255.255.0"
    add_iface re1 "02:00:00:00:00:bb" UP "" "172.16.2.1" "255.255.255.0"
    add_iface re2 "02:00:00:00:00:cc" UP "" "172.16.3.1" "255.255.255.0"
    t36_base
    t36_ctx 2 "02:00:00:00:00:dd" 172.16.4.1
    t36_ctx 3 "02:00:00:00:00:bb" 172.16.2.1 other
    t36_ctx 4 "02:00:00:00:00:cc" 172.16.3.1
    run_sandbox || return 1
    t36_role opt1 dd && t36_role opt2 bb && t36_role opt3 cc || return 1
    # cc moves from re2 to re0 and dd from re0 to re2: roles follow the MAC.
    add_iface re0 "02:00:00:00:00:cc" UP "" "172.16.3.1" "255.255.255.0"
    add_iface re2 "02:00:00:00:00:dd" UP "" "172.16.4.1" "255.255.255.0"
    run_sandbox || return 1
    t36_role opt1 dd && t36_role opt2 bb && t36_role opt3 cc \
        && [ "$(xsel '//interfaces/opt3/if' "$xml_file")" = "re0" ] || return 1
    # Explicit TYPE=opt2 on dd takes opt2; the previous owner gets a free number.
    t36_base
    t36_ctx 2 "02:00:00:00:00:dd" 172.16.4.1 opt2
    t36_ctx 3 "02:00:00:00:00:bb" 172.16.2.1
    t36_ctx 4 "02:00:00:00:00:cc" 172.16.3.1
    run_sandbox || return 1
    t36_role opt2 dd && t36_role opt1 bb && t36_role opt3 cc
}

# ---------------------------------------------------------------- 38
# 1.6: before pfSense reads config.xml, <if> follows the NIC hardware MAC after the OS
# renumbered devices; roles, other settings and the rest of the file stay as they were.
t38_xml() {
    # Args: if of opt1, if of opt3, extra top-level XML.
    cat > "$xml_file" <<EOF
<?xml version="1.0"?>
<pfsense>
  <system>
    <hostname>pfsense-test</hostname>
    <domain>localdomain</domain>
  </system>
  <interfaces>
    <wan><descr>WAN</descr><enable/><if>vtnet0</if><spoofmac>02:00:00:00:00:11</spoofmac></wan>
    <lan><descr>LAN</descr><enable/><if>vtnet1</if></lan>
    <opt1><descr>OPT1</descr><enable/><if>$1</if><spoofmac>02:00:00:00:00:BB</spoofmac><mtu>1400</mtu></opt1>
    <opt3><descr>OPT3</descr><enable/><if>$2</if><spoofmac>02:00:00:00:00:cc</spoofmac></opt3>
  </interfaces>
  ${3:-}
</pfsense>
EOF
}
t38_setup() {
    setup_sandbox "$1"
    add_iface vtnet0 "02:00:00:00:00:11" UP "" "" ""
    add_iface vtnet1 "02:00:00:00:00:22" UP "" "" ""
    add_iface re0 "02:00:00:00:00:bb" UP "" "" ""
    add_iface re1 "02:00:00:00:00:cc" UP "" "" ""
    return 0
}
t38_run() {
    PFCTX_CONFIG_XML="$xml_file" PFCTX_BACKUP_DIR="$d/backup" \
        PFCTX_CONTEXT_DEV="$d/context.iso" sh "$d/modules/iface-remap.sh"
}
t38() {
    t38_setup t38 || return 1
    t38_xml re1 re2
    cp "$xml_file" "$d/orig.xml"
    : > "$d/config.cache"
    t38_run || return 1
    [ "$(xsel '//interfaces/opt1/if' "$xml_file")" = "re0" ] \
        && [ "$(xsel '//interfaces/opt3/if' "$xml_file")" = "re1" ] \
        && [ "$(xsel '//interfaces/wan/if' "$xml_file")" = "vtnet0" ] \
        && [ "$(xsel '//interfaces/lan/if' "$xml_file")" = "vtnet1" ] \
        && [ "$(xsel '//interfaces/opt1/mtu' "$xml_file")" = "1400" ] \
        && [ ! -e "$d/config.cache" ] || return 1
    # Only the two <if> values differ from the original, which is kept as a backup.
    "$REAL_XMLSTARLET" ed -u '//interfaces/opt1/if' -v re0 -u '//interfaces/opt3/if' -v re1 \
        "$d/orig.xml" > "$d/want.xml" || return 1
    cmp -s "$d/want.xml" "$xml_file" || return 1
    cmp -s "$d/orig.xml" "$d/backup/"config.xml.* || return 1
    xml_md5=$(file_md5 "$xml_file")
    reset_counters
    t38_run || return 1
    [ "$(count_lines "$MV_COUNT_FILE")" -eq 0 ] && [ "$(file_md5 "$xml_file")" = "$xml_md5" ] || return 1
    # A spoofed current MAC must not mislead the match: the hardware address wins.
    printf 'MAC=02:00:00:00:00:cc\nHW=02:00:00:00:00:bb\nFLAGS=UP\n' > "$d/net/ifaces/re0"
    printf 'MAC=02:00:00:00:00:bb\nHW=02:00:00:00:00:cc\nFLAGS=UP\n' > "$d/net/ifaces/re1"
    t38_run || return 1
    [ "$(file_md5 "$xml_file")" = "$xml_md5" ] || return 1
    # od fails, so net-state.sh is not loaded: rc=0, no XML write, config.xml and backups unchanged.
    t38_setup t38b || return 1
    t38_xml re1 re2
    xml_md5=$(file_md5 "$xml_file")
    reset_counters
    ( export MOCK_OD_FAIL=1; t38_run ) || return 1
    [ "$(count_lines "$XML_ED_LOG")" -eq 0 ] && [ "$(count_lines "$MV_COUNT_FILE")" -eq 0 ] \
        && [ "$(file_md5 "$xml_file")" = "$xml_md5" ] \
        && [ -z "$(find "$d/backup" -name 'config.xml.*')" ] \
        && grep -q '\[iface-remap\] \[RES:SKIPPED\].*cannot load net-state.sh' "$LOG"
}

# ---------------------------------------------------------------- 39
# 1.6 fail-safe: anything ambiguous leaves config.xml untouched and never fails the boot.
t39_unchanged() {
    xml_md5=$(file_md5 "$xml_file")
    t38_run || return 1
    [ "$(file_md5 "$xml_file")" = "$xml_md5" ]
}
t39() {
    t38_setup t39 || return 1
    # A role of a vanished NIC already uses the target name.
    t38_xml re0 re2
    sed -i.bak 's/02:00:00:00:00:BB/02:00:00:00:00:99/' "$xml_file" && rm -f "$xml_file".bak
    "$REAL_XMLSTARLET" ed -L -u '//interfaces/opt3/spoofmac' -v '02:00:00:00:00:bb' "$xml_file"
    t39_unchanged || return 1
    # A VLAN, QinQ or LAGG refers to a name that would move.
    for _t39_x in '<vlans><vlan><if>re1</if><tag>5</tag></vlan></vlans>' \
        '<qinqs><qinqentry><if>re2</if><tag>6</tag></qinqentry></qinqs>' \
        '<laggs><lagg><members>vtnet9,re1</members></lagg></laggs>'; do
        t38_xml re1 re2 "$_t39_x"
        t39_unchanged || return 1
    done
    # Two NICs with the same hardware MAC.
    t38_xml re1 re2
    add_iface re2 "02:00:00:00:00:cc" UP "" "" ""
    add_iface re3 "02:00:00:00:00:bb" UP "" "" ""
    t39_unchanged || return 1
    # Broken XML and a missing file.
    printf '<pfsense><interfaces>' > "$xml_file"
    t39_unchanged || return 1
    rm -f "$xml_file"
    t38_run && [ ! -e "$xml_file" ]
}

# ---------------------------------------------------------------- 40
# 1.6: NICs removed while the VM was off - their OPT roles are dropped before pfSense reads
# config.xml; the remaining roles keep their numbers and settings.
t40_ctx() {
    # Args: MAC suffixes present in the context disk (a tar archive stands in for the ISO).
    : > "$d/context.sh"
    _t40_n=0
    for _t40_m in "$@"; do
        printf "ETH%s_MAC='02:00:00:00:00:%s'\n" "$_t40_n" "$_t40_m" >> "$d/context.sh"
        _t40_n=$((_t40_n + 1))
    done
    tar -C "$d" -cf "$d/context.iso" context.sh
}
t40_xml() {
    # Args: descr of opt2, extra top-level XML.
    cat > "$xml_file" <<EOF
<?xml version="1.0"?>
<pfsense>
  <system><hostname>pfsense-test</hostname><domain>localdomain</domain></system>
  <interfaces>
    <wan><descr>WAN</descr><enable/><if>vtnet0</if><spoofmac>02:00:00:00:00:11</spoofmac></wan>
    <lan><descr>LAN</descr><enable/><if>vtnet1</if><spoofmac>02:00:00:00:00:22</spoofmac></lan>
    <opt1><descr>OPT1</descr><enable/><if>re1</if><spoofmac>02:00:00:00:00:13</spoofmac><mtu>1400</mtu></opt1>
    <opt2><descr><![CDATA[${1:-OPT2}]]></descr><enable/><if>re2</if><spoofmac>02:00:00:00:00:15</spoofmac></opt2>
    <opt3><descr>OPT3</descr><enable/><if>vtnet2</if><spoofmac>02:00:00:00:00:16</spoofmac></opt3>
    <opt4><descr>OPT4</descr><enable/><if>re3</if><spoofmac>02:00:00:00:00:17</spoofmac></opt4>
  </interfaces>
  ${2:-}
</pfsense>
EOF
}
t40_setup() {
    setup_sandbox "$1"
    add_iface vtnet0 "02:00:00:00:00:11" UP "" "" ""
    add_iface vtnet1 "02:00:00:00:00:22" UP "" "" ""
    add_iface vtnet2 "02:00:00:00:00:13" UP "" "" ""
    add_iface vtnet3 "02:00:00:00:00:17" UP "" "" ""
    return 0
}
t40_roles() {
    xml sel -t -m '/pfsense/interfaces/*' -v 'local-name()' -o = -v if -o ' ' "$xml_file"
}
t40() {
    t40_setup t40 || return 1
    t40_xml
    cp "$xml_file" "$d/orig.xml"
    t40_ctx 11 22 13 17
    t38_run || return 1
    # opt3 held vtnet2, now taken by opt1: both stale roles go, in one write.
    [ "$(t40_roles)" = "wan=vtnet0 lan=vtnet1 opt1=vtnet2 opt4=vtnet3 " ] \
        && [ "$(xsel '//interfaces/opt1/mtu' "$xml_file")" = "1400" ] \
        && cmp -s "$d/orig.xml" "$d/backup/"config.xml.* \
        && grep -q 'removed opt2' "$LOG" && grep -q 'removed opt3' "$LOG" || return 1
    xml_md5=$(file_md5 "$xml_file")
    t38_run && [ "$(file_md5 "$xml_file")" = "$xml_md5" ]
}

# ---------------------------------------------------------------- 41
# 1.6 removal guards: no deletion without proof that the NIC is gone and that the role is ours.
t41_kept() {
    t38_run || return 1
    [ "$(xcount "//interfaces/$1" "$xml_file")" -eq 1 ]
}
t41() {
    t40_setup t41 || return 1
    # Context unreadable, or it does not describe any NIC of this machine.
    t40_xml; rm -f "$d/context.iso"; t41_kept opt2 || return 1
    t40_xml; t40_ctx 77 88; t41_kept opt2 || return 1
    # The missing MAC is still declared in the context.
    t40_xml; t40_ctx 11 22 13 17 15; t41_kept opt2 || return 1
    # A renamed (user-owned) role is never removed.
    t40_xml "My DMZ"; t40_ctx 11 22 13 17; t41_kept opt2 || return 1
    # A VLAN on the device of a removed role blocks every change.
    t40_xml OPT2 '<vlans><vlan><if>re2</if><tag>5</tag></vlan></vlans>'
    t40_ctx 11 22 13 17
    t39_unchanged || return 1
    # A bridge member is never removed (its bridge would keep a dangling member), but it no longer
    # blocks the other roles: opt3 goes, opt1 and opt4 follow their MAC, opt2 keeps its free name.
    t40_xml OPT2 '<bridges><bridged><members>opt2,lan</members><bridgeif>bridge0</bridgeif></bridged></bridges>'
    t40_ctx 11 22 13 17
    t38_run || return 1
    [ "$(t40_roles)" = "wan=vtnet0 lan=vtnet1 opt1=vtnet2 opt2=re2 opt4=vtnet3 " ] \
        && [ "$(xsel '//bridges/bridged/members' "$xml_file")" = "opt2,lan" ] || return 1
    # WAN, LAN and roles without spoofmac stay even when their NIC is gone.
    t40_xml; t40_ctx 11 22 13 17
    "$REAL_XMLSTARLET" ed -L -u '//interfaces/lan/spoofmac' -v '02:00:00:00:00:99' \
        -u '//interfaces/lan/if' -v re9 -d '//interfaces/opt2/spoofmac' "$xml_file"
    t41_kept lan && t41_kept opt2
}

# ---------------------------------------------------------------- 42
# While pfSense is booting, event runs only queue: reconfiguring NICs then moved the LAN
# route to another interface. The boot run applies everything and acknowledges the events.
t42_ctx() {
    cat > "$d/mnt/context.sh" <<'EOF'
ETH0_MAC="02:00:00:00:00:11"
ETH0_IP="198.51.100.5"
ETH0_MASK="255.255.255.0"
ETH0_TYPE="wan"
PFCTX_BOOTING_FILE="/nonexistent"
EOF
}
t42() {
    setup_sandbox t42
    add_iface vtnet0 "02:00:00:00:00:11" UP "" "10.0.0.10" "255.255.255.0"
    t42_ctx
    export PFCTX_BOOTING_FILE="$d/booting"
    : > "$PFCTX_BOOTING_FILE"
    xml_md5=$(file_md5 "$xml_file")
    for _t42_ev in ifattach ifdetach cdrom; do
        rc=0; PFCTX_EVENT_TYPE=$_t42_ev sh "$d/ContextOnly" || rc=$?
        [ "$rc" -eq 75 ] && grep -qx "type=$_t42_ev" "$PFCTX_EVENT_DIR"/ev.* || return 1
    done
    rc=0; PFCTX_EVENT_TYPE=queue_runner PFCTX_NO_ENQUEUE_ON_BUSY=1 sh "$d/ContextOnly" || rc=$?
    [ "$rc" -eq 75 ] \
        && [ "$(ls "$PFCTX_EVENT_DIR"/ev.* | wc -l)" -eq 3 ] \
        && [ "$(count_lines "$IFACE_LOG")" -eq 0 ] \
        && [ "$(file_md5 "$xml_file")" = "$xml_md5" ] \
        && grep -q 'pfSense is booting' "$LOG" || return 1
    # The boot run is not deferred and consumes the queued events.
    PFCTX_EVENT_TYPE=boot sh "$d/ContextOnly" || return 1
    [ "$(xsel '//interfaces/wan/ipaddr' "$xml_file")" = "198.51.100.5" ] \
        && ! ls "$PFCTX_EVENT_DIR"/ev.* >/dev/null 2>&1 || return 1
    # A manual run works while booting; after boot, events run normally.
    PFCTX_EVENT_TYPE=manual sh "$d/ContextOnly" || return 1
    rm -f "$PFCTX_BOOTING_FILE"
    PFCTX_EVENT_TYPE=ifattach sh "$d/ContextOnly"
}

# ---------------------------------------------------------------- 43
# Interfaces in overlapping subnets are applied as before but reported.
t43() {
    setup_sandbox t43
    add_iface vtnet0 "02:00:00:00:00:11" UP "" "" ""
    add_iface vtnet1 "02:00:00:00:00:22" UP "" "" ""
    add_iface vtnet2 "02:00:00:00:00:33" UP "" "" ""
    : > "$d/mnt/context.sh"
    for _t43_n in "0 11 198.51.100.5 255.255.255.0 wan" "1 22 10.20.1.15 255.255.255.0 lan" \
        "2 33 10.20.2.15 255.255.255.0 opt1"; do
        set -- $_t43_n
        printf 'ETH%s_MAC="02:00:00:00:00:%s"\nETH%s_IP="%s"\nETH%s_MASK="%s"\nETH%s_TYPE="%s"\n' \
            "$1" "$2" "$1" "$3" "$1" "$4" "$1" "$5" >> "$d/mnt/context.sh"
    done
    run_sandbox || return 1
    ! grep -q 'Overlapping subnets' "$LOG" || return 1
    # Same /24, then a /16 that contains the LAN /24.
    for _t43_c in '10.20.1.111 255.255.255.0' '10.20.200.1 255.255.0.0'; do
        set -- $_t43_c
        sed -i.bak -e "s/^ETH2_IP=.*/ETH2_IP=\"$1\"/" -e "s/^ETH2_MASK=.*/ETH2_MASK=\"$2\"/" "$d/mnt/context.sh" && rm -f "$d/mnt/context.sh".bak
        : > "$LOG"
        run_sandbox || return 1
        [ "$(grep -c 'Overlapping subnets' "$LOG")" -eq 1 ] \
            && grep 'Overlapping subnets' "$LOG" | grep -q "lan 10.20.1.15/24.*opt1 $1/" \
            && [ "$(xsel '//interfaces/opt1/ipaddr' "$xml_file")" = "$1" ] || return 1
    done
}

# ---------------------------------------------------------------- 44
# pfSense stubs for the pfcontext playback scripts: config functions act on the sandbox XML.
pfsense_stubs() {
    mkdir -p "$d/inc" "$d/bin"
    cat > "$d/inc/config.inc" <<'EOF'
<?php
function mock_xml($args) { $x = getenv('REAL_XML'); $f = getenv('MOCK_XML_FILE');
    return array((string)shell_exec(escapeshellarg($x) . " $args " . escapeshellarg($f) . " 2>/dev/null"), $x, $f); }
function mock_log($m) { file_put_contents(getenv('PHP_CALLS'), "$m\n", FILE_APPEND); }
function config_read_file($a = false) {}
function config_get_path($p, $default = null) {
    if ($p === 'cert') { $out = array(); list($n) = mock_xml("sel -t -v " . escapeshellarg("count(/pfsense/cert)"));
        for ($i = 1; $i <= (int)$n; $i++) { $c = array(); foreach (array('refid', 'descr', 'crt') as $k) {
            list($v) = mock_xml("sel -t -v " . escapeshellarg("/pfsense/cert[$i]/$k")); $c[$k] = $v; } $out[] = $c; }
        return $out; }
    list($n) = mock_xml("sel -t -v " . escapeshellarg("count(/pfsense/$p)"));
    if (trim($n) === '0') { return $default; }
    list($v) = mock_xml("sel -t -v " . escapeshellarg("/pfsense/$p")); return trim($v); }
function config_del_path($p) { list(, $x, $f) = mock_xml("sel -t -v 1");
    $p = preg_replace_callback('#^cert/(\d+)$#', function ($m) { return 'cert[' . ($m[1] + 1) . ']'; }, $p);
    exec(escapeshellarg($x) . " ed -L -d " . escapeshellarg("/pfsense/$p") . " " . escapeshellarg($f)); }
function config_set_path($p, $v) { config_del_path($p); list(, $x, $f) = mock_xml("sel -t -v 1");
    $parts = explode('/', $p); $leaf = array_pop($parts); $cur = '/pfsense';
    foreach ($parts as $part) {
        list($n) = mock_xml("sel -t -v " . escapeshellarg("count($cur/$part)"));
        if (trim($n) === '0') { exec(escapeshellarg($x) . " ed -L -s " . escapeshellarg($cur) . " -t elem -n $part " . escapeshellarg($f)); }
        $cur .= "/$part"; }
    exec(escapeshellarg($x) . " ed -L -s " . escapeshellarg($cur) . " -t elem -n $leaf -v " . escapeshellarg($v) . " " . escapeshellarg($f)); }
function write_config($m) { mock_log("write_config $m"); }
function filter_configure() { mock_log('filter_configure'); }
function cert_create_selfsigned() { if (getenv('MOCK_CERT_FAIL')) { return null; }
    list(, $x, $f) = mock_xml("sel -t -v 1");
    exec(escapeshellarg($x) . " ed -L -s /pfsense -t elem -n cert -s '/pfsense/cert[last()]' -t elem -n refid -v newref"
        . " -s '/pfsense/cert[last()]' -t elem -n descr -v 'GUI default (newref)' -s '/pfsense/cert[last()]' -t elem -n crt -v NEWCRT " . escapeshellarg($f));
    return array('refid' => 'newref'); }
function cert_in_use($ref) { return $ref === getenv('MOCK_CERT_IN_USE') || config_get_path('system/webgui/ssl-certref') === $ref; }
function services_dhcpd_configure($f = 'all') { mock_log("services_dhcpd_configure $f"); }
function send_event($e) { mock_log("send_event $e");
    $pid = getenv('PFCTX_SSHD_PID');
    if (config_get_path('system/ssh/enable') !== null) { file_put_contents($pid, getenv('MOCK_SSHD_LIVE_PID')); }
    else { @unlink($pid); } }
EOF
    for _ps_f in functions.inc filter.inc services.inc certs.inc system.inc pfsense-utils.inc; do : > "$d/inc/$_ps_f"; done
    cat > "$d/bin/pfSsh.php" <<EOF
#!/bin/sh
case "\${2:-}" in
    pfctxSshd|pfctxDhcpCleanup|pfctxGuiCert)
        [ -n "\${MOCK_PLAYBACK_FAIL:-}" ] && exit 0
        { printf '<?php\n'; cat "$SRC_DIR/etc/phpshellsessions/\$2"; } > "$d/inc/play.php"
        exec "$PHP_REAL" -d "include_path=$d/inc" "$d/inc/play.php" ;;
    *) exec "$MOCK_BIN/pfSsh.php" "\$@" ;;
esac
EOF
    chmod +x "$d/bin/pfSsh.php"
    export REAL_XML="$REAL_XMLSTARLET" PHP_CALLS="$d/php.calls" PFCTX_SSHD_PID="$d/sshd.pid"
    : > "$PHP_CALLS"
}
t44() {
    setup_sandbox t44
    pfsense_stubs
    unset MOCK_PLAYBACK_FAIL
    sed -i.bak "s|^PATH=.*|PATH=$d/bin:$MOCK_BIN:$T_SYS_PATH|" "$d/ContextOnly" && rm -f "$d/ContextOnly".bak
    sleep 60 & export MOCK_SSHD_LIVE_PID=$!
    t44_case() { if [ -n "$1" ]; then printf 'SSH_ENABLE="%s"\n' "$1" > "$d/mnt/context.sh"; else : > "$d/mnt/context.sh"; fi; : > "$PHP_CALLS"; }
    t44_xml() { xcount '//system/ssh/enable' "$xml_file"; }
    t44_ok=1
    # Unset and unrecognized values never touch SSH.
    t44_case ""; run_sandbox && [ "$(t44_xml)" -eq 0 ] && [ ! -s "$PHP_CALLS" ] || t44_ok=0
    t44_case "maybe"; run_sandbox && [ ! -s "$PHP_CALLS" ] && grep -q "Unrecognized SSH_ENABLE" "$LOG" || t44_ok=0
    # Enable once, then unchanged.
    t44_case "yes"; run_sandbox && [ "$(t44_xml)" -eq 1 ] && grep -q '^send_event service reload sshd' "$PHP_CALLS" \
        && grep -q '^filter_configure' "$PHP_CALLS" || t44_ok=0
    t44_case "YES"; run_sandbox && [ ! -s "$PHP_CALLS" ] || t44_ok=0
    # A failing pfSense call is an error, not success.
    t44_case "NO"; export MOCK_PLAYBACK_FAIL=1; rc=0; run_sandbox || rc=$?
    [ "$rc" -ne 0 ] && [ "$(t44_xml)" -eq 1 ] && grep -q 'Failed to disable SSH' "$LOG" || t44_ok=0
    unset MOCK_PLAYBACK_FAIL
    # Disable (the mock sshd listener receives SIGTERM), then unchanged.
    t44_case "0"; run_sandbox && [ "$(t44_xml)" -eq 0 ] && [ ! -e "$PFCTX_SSHD_PID" ] || t44_ok=0
    t44_case "NO"; run_sandbox && [ ! -s "$PHP_CALLS" ] || t44_ok=0
    kill "$MOCK_SSHD_LIVE_PID" 2>/dev/null || true
    [ "$t44_ok" -eq 1 ]
}

# ---------------------------------------------------------------- 45
# One-time cleanup of the installer default LAN DHCP server by queue-runner.
t45_xml() {
    "$REAL_XMLSTARLET" ed -L -d '//dhcpd' -s /pfsense -t elem -n dhcpd -s //dhcpd -t elem -n lan \
        -s //dhcpd/lan -t elem -n enable -s //dhcpd/lan -t elem -n range \
        -s //dhcpd/lan/range -t elem -n from -v "$1" -s //dhcpd/lan/range -t elem -n to -v "$2" "$xml_file"
    # Args $3/$4: DHCPv6 range start and router advertisement mode.
    "$REAL_XMLSTARLET" ed -L -d '//dhcpdv6' -s /pfsense -t elem -n dhcpdv6 -s //dhcpdv6 -t elem -n lan \
        -s //dhcpdv6/lan -t elem -n enable -s //dhcpdv6/lan -t elem -n range \
        -s //dhcpdv6/lan/range -t elem -n from -v "${3:-::1000}" -s //dhcpdv6/lan/range -t elem -n to -v ::2000 \
        -s //dhcpdv6/lan -t elem -n ramode -v "${4:-assist}" "$xml_file"
}
t45_run() {
    PFCTX_DHCP_PENDING="$d/dhcp.pending" PFCTX_DHCP_DONE="$d/dhcp.done" PFCTX_BOOTING_FILE="$d/booting" \
        PFCTX_DEVD_RELOAD_FILE="$d/devd.reload" PFCTX_RESIZE_LOCK="$d/resize.lock" sh "$d/modules/queue-runner.sh"
}
t45() {
    setup_sandbox t45
    pfsense_stubs
    unset MOCK_PLAYBACK_FAIL
    sed -i.bak "s|^PATH=.*|PATH=$d/bin:$MOCK_BIN:$T_SYS_PATH|" "$d/modules/queue-runner.sh" && rm -f "$d/modules/queue-runner.sh".bak
    t45_xml 192.168.1.100 192.168.1.199
    # Without a request nothing happens; during boot or on failure the request stays.
    t45_run && [ ! -s "$PHP_CALLS" ] || return 1
    : > "$d/dhcp.pending"; : > "$d/booting"
    t45_run && [ -f "$d/dhcp.pending" ] && [ ! -s "$PHP_CALLS" ] || return 1
    rm -f "$d/booting"
    export MOCK_PLAYBACK_FAIL=1
    t45_run; [ -f "$d/dhcp.pending" ] && [ ! -e "$d/dhcp.done" ] || return 1
    unset MOCK_PLAYBACK_FAIL
    t45_run && [ ! -e "$d/dhcp.pending" ] && [ -f "$d/dhcp.done" ] \
        && [ "$(xcount '//dhcpd/lan/enable' "$xml_file")" -eq 0 ] \
        && [ "$(xcount '//dhcpd/lan/range' "$xml_file")" -eq 0 ] \
        && [ "$(xcount '//dhcpdv6/lan/enable' "$xml_file")" -eq 0 ] \
        && [ "$(xcount '//dhcpdv6/lan/range' "$xml_file")" -eq 0 ] \
        && [ "$(xsel '//dhcpdv6/lan/ramode' "$xml_file")" = "disabled" ] \
        && [ "$(grep -c '^write_config' "$PHP_CALLS")" -eq 1 ] \
        && grep -q '^services_dhcpd_configure all' "$PHP_CALLS" || return 1
    # User-defined settings are left alone.
    t45_again() { rm -f "$d/dhcp.done"; : > "$d/dhcp.pending"; : > "$PHP_CALLS"; t45_run && [ ! -e "$d/dhcp.pending" ] && [ -f "$d/dhcp.done" ]; }
    t45_xml 10.0.0.10 10.0.0.20 ::5000; t45_again && [ ! -s "$PHP_CALLS" ] \
        && [ "$(xcount '//dhcpd/lan/enable' "$xml_file")" -eq 1 ] \
        && [ "$(xcount '//dhcpdv6/lan/enable' "$xml_file")" -eq 1 ] || return 1
    # Each protocol is judged on its own; a changed advertisement mode is user configuration.
    t45_xml 10.0.0.10 10.0.0.20; t45_again && [ "$(xcount '//dhcpd/lan/enable' "$xml_file")" -eq 1 ] \
        && [ "$(xcount '//dhcpdv6/lan/enable' "$xml_file")" -eq 0 ] || return 1
    t45_xml 192.168.1.100 192.168.1.199 ::1000 managed; t45_again \
        && [ "$(xcount '//dhcpd/lan/enable' "$xml_file")" -eq 0 ] \
        && [ "$(xcount '//dhcpdv6/lan/enable' "$xml_file")" -eq 1 ] \
        && [ "$(xsel '//dhcpdv6/lan/ramode' "$xml_file")" = "managed" ] \
        && grep -q '^services_dhcpd_configure inet' "$PHP_CALLS"
}

# ---------------------------------------------------------------- 46
# The web GUI certificate remembered at installation is replaced once, on a later boot.
t46_xml() {
    # Args: certificate description.
    "$REAL_XMLSTARLET" ed -L -d '/pfsense/cert' -d '//system/webgui' \
        -s '//system' -t elem -n webgui -s '//system/webgui' -t elem -n ssl-certref -v oldref \
        -s /pfsense -t elem -n cert -s '/pfsense/cert[last()]' -t elem -n refid -v oldref \
        -s '/pfsense/cert[last()]' -t elem -n descr -v "${1:-GUI default (oldref)}" \
        -s '/pfsense/cert[last()]' -t elem -n crt -v OLDCRT "$xml_file"
}
t46_run() {
    PFCTX_CERT_STATE="$d/cert.installed" PFCTX_CERT_HOLD="$d/cert.hold" PFCTX_BOOTING_FILE="$d/booting" \
        PFCTX_DHCP_PENDING="$d/no.dhcp" PFCTX_DEVD_RELOAD_FILE="$d/devd.reload" PFCTX_RESIZE_LOCK="$d/resize.lock" \
        sh "$d/modules/queue-runner.sh"
}
t46_ref() { xsel '//system/webgui/ssl-certref' "$xml_file"; }
t46_remember() { printf '%s' "$1" | sha256sum | awk '{print $1}' > "$d/cert.installed"; : > "$PHP_CALLS"; }
t46() {
    setup_sandbox t46
    pfsense_stubs
    unset MOCK_PLAYBACK_FAIL MOCK_CERT_FAIL MOCK_CERT_IN_USE
    sed -i.bak "s|^PATH=.*|PATH=$d/bin:$MOCK_BIN:$T_SYS_PATH|" "$d/modules/queue-runner.sh" && rm -f "$d/modules/queue-runner.sh".bak
    t46_xml; t46_remember OLDCRT
    # Same boot as the installation, or still booting: nothing happens.
    : > "$d/cert.hold"; t46_run && [ ! -s "$PHP_CALLS" ] && [ "$(t46_ref)" = oldref ] || return 1
    rm -f "$d/cert.hold"; : > "$d/booting"; t46_run && [ ! -s "$PHP_CALLS" ] || return 1
    rm -f "$d/booting"
    # A failure keeps the request for the next tick.
    export MOCK_CERT_FAIL=1; t46_run; [ -f "$d/cert.installed" ] && [ "$(t46_ref)" = oldref ] || return 1
    unset MOCK_CERT_FAIL
    # Next boot with the same certificate: replaced, old key removed, GUI restarted, once.
    : > "$PHP_CALLS"
    t46_run && [ "$(t46_ref)" = newref ] && [ ! -e "$d/cert.installed" ] \
        && [ "$(xcount '/pfsense/cert' "$xml_file")" -eq 1 ] && ! grep -q OLDCRT "$xml_file" \
        && grep -q '^send_event service restart webgui' "$PHP_CALLS" || return 1
    : > "$PHP_CALLS"; t46_run && [ ! -s "$PHP_CALLS" ] || return 1
    # A different or user-named certificate is kept and the request is dropped.
    t46_xml; t46_remember OTHERCRT
    t46_run && [ "$(t46_ref)" = oldref ] && [ ! -e "$d/cert.installed" ] && [ ! -s "$PHP_CALLS" ] || return 1
    t46_xml "My CA certificate"; t46_remember OLDCRT
    t46_run && [ "$(t46_ref)" = oldref ] && [ ! -e "$d/cert.installed" ] && [ ! -s "$PHP_CALLS" ] || return 1
    # An old certificate that something else uses is not deleted.
    t46_xml; t46_remember OLDCRT; export MOCK_CERT_IN_USE=oldref
    t46_run && [ "$(t46_ref)" = newref ] && [ "$(xcount '/pfsense/cert' "$xml_file")" -eq 2 ] \
        && grep -q 'still used elsewhere' "$LOG"
}








# ---------------------------------------------------------------- 47
# SSH host keys present at installation (or created on the image afterwards) are replaced
# once, on a later boot; other keys are kept and a failed generation changes nothing.
t47_run() {
    PFCTX_SSHKEY_STATE="$d/sshkeys.installed" PFCTX_SSH_DIR="$d/ssh" PFCTX_BOOT_EPOCH="$t47_boot" \
        PFCTX_CERT_STATE="$d/no.cert" PFCTX_CERT_HOLD="$d/cert.hold" PFCTX_BOOTING_FILE="$d/booting" \
        PFCTX_DHCP_PENDING="$d/no.dhcp" PFCTX_DEVD_RELOAD_FILE="$d/devd.reload" PFCTX_RESIZE_LOCK="$d/resize.lock" \
        sh "$d/modules/queue-runner.sh"
}
t47_key() { printf 'old-priv-%s\n' "$1" > "$d/ssh/ssh_host_$1_key"; printf 'old-pub-%s\n' "$1" > "$d/ssh/ssh_host_$1_key.pub"; touch -t 202001010000 "$d/ssh/ssh_host_$1_key.pub"; }
t47_old() { grep -q "^old-priv-$1\$" "$d/ssh/ssh_host_$1_key" && grep -q "^old-pub-$1\$" "$d/ssh/ssh_host_$1_key.pub"; }
t47_new() { grep -q "^new-priv-$1\$" "$d/ssh/ssh_host_$1_key" && grep -q "^new-pub-$1\$" "$d/ssh/ssh_host_$1_key.pub"; }
t47_rec() { printf '%s %s\n' "$1" "$(sha256sum < "$d/ssh/ssh_host_$1_key.pub" | awk '{print $1}')" >> "$d/sshkeys.installed"; }
t47() {
    setup_sandbox t47
    pfsense_stubs
    unset MOCK_KEYGEN_FAIL
    mkdir -p "$d/ssh"
    cat > "$d/bin/ssh-keygen" <<'EOS'
#!/bin/sh
type=""; out=""
while [ $# -gt 0 ]; do
    case "$1" in -t) type=$2; shift ;; -f) out=$2; shift ;; esac
    shift
done
[ "${MOCK_KEYGEN_FAIL:-}" != "$type" ] || exit 1
printf 'new-priv-%s\n' "$type" > "$out"; printf 'new-pub-%s\n' "$type" > "$out.pub"
EOS
    printf '#!/bin/sh\necho "pfSctl $*" >> "%s"\n' "$PHP_CALLS" > "$d/bin/pfSctl"
    chmod +x "$d/bin/ssh-keygen" "$d/bin/pfSctl"
    sed -i.bak "s|^PATH=.*|PATH=$d/bin:$MOCK_BIN:$T_SYS_PATH|" "$d/modules/queue-runner.sh" && rm -f "$d/modules/queue-runner.sh".bak
    t47_boot=$(($(date +%s) - 60))
    t47_key rsa; t47_key ed25519; : > "$d/sshkeys.installed"; t47_rec rsa; t47_rec ed25519; : > "$PHP_CALLS"
    # Same boot as the installation, or still booting: nothing happens.
    : > "$d/cert.hold"; t47_run && t47_old rsa && [ -f "$d/sshkeys.installed" ] || return 1
    rm -f "$d/cert.hold"; : > "$d/booting"; t47_run && t47_old rsa || return 1
    rm -f "$d/booting"
    # One failed generation leaves every old key and the request.
    export MOCK_KEYGEN_FAIL=ed25519; t47_run
    t47_old rsa && t47_old ed25519 && [ -f "$d/sshkeys.installed" ] && [ ! -s "$PHP_CALLS" ] || return 1
    unset MOCK_KEYGEN_FAIL
    [ -z "$(find "$d/ssh" -name '.pfctx.*')" ] || return 1
    # Next boot: both replaced once, no leftovers, Secure Shell reloaded.
    mkdir "$d/ssh/.pfctx.stale"; : > "$d/ssh/.pfctx.stale/ssh_host_rsa_key"
    t47_run && t47_new rsa && t47_new ed25519 && [ ! -e "$d/sshkeys.installed" ] \
        && [ -z "$(find "$d/ssh" -name '.pfctx.*')" ] \
        && grep -q '^pfSctl -c service reload sshd' "$PHP_CALLS" || return 1
    : > "$PHP_CALLS"; t47_run && [ ! -s "$PHP_CALLS" ] || return 1
    # A key changed after installation is kept.
    t47_key rsa; : > "$d/sshkeys.installed"; t47_rec rsa; printf 'old-pub-rsa\nimported\n' > "$d/ssh/ssh_host_rsa_key.pub"
    rm -f "$d/ssh/ssh_host_ed25519_key" "$d/ssh/ssh_host_ed25519_key.pub"
    t47_run && grep -q '^old-priv-rsa$' "$d/ssh/ssh_host_rsa_key" && [ ! -e "$d/sshkeys.installed" ] && [ ! -s "$PHP_CALLS" ] || return 1
    # No keys at installation: one created on the image is replaced, one of this boot is kept.
    t47_key rsa; t47_key ed25519; touch "$d/ssh/ssh_host_ed25519_key.pub"; : > "$d/sshkeys.installed"
    t47_run && t47_new rsa && t47_old ed25519 && [ ! -e "$d/sshkeys.installed" ]
}

# ---------------------------------------------------------------- 48-60
# WAN_IF / LAN_IF: the role is assigned to the NIC picked by ETHx_MAC.
t4x_nics() {
    add_iface vtnet0 "02:00:00:00:00:11" UP "" "" ""
    add_iface vtnet1 "02:00:00:00:00:22" UP "" "" ""
    add_iface vtnet2 "02:00:00:00:00:33" UP "" "" ""
}
# Context with three NICs (ETH0..ETH2); $1 holds extra lines placed before them.
t4x_ctx() {
    {
        printf '%s\n' "${1:-}"
        printf 'ETH0_MAC="02:00:00:00:00:11"\nETH0_IP="10.1.0.1"\nETH0_MASK="255.255.255.0"\n'
        printf 'ETH1_MAC="02:00:00:00:00:22"\nETH1_IP="10.1.1.1"\nETH1_MASK="255.255.255.0"\n'
        printf 'ETH2_MAC="02:00:00:00:00:33"\nETH2_IP="198.51.100.5"\nETH2_MASK="255.255.255.0"\n'
    } > "$d/mnt/context.sh"
}
# A rejected run changes neither config.xml nor any interface.
t4x_rejected() {
    _t4x_md5=$(file_md5 "$xml_file")
    if run_sandbox; then return 1; fi
    [ "$(file_md5 "$xml_file")" = "$_t4x_md5" ] && [ "$(count_lines "$IFACE_LOG")" -eq 0 ] \
        && grep -q "$1" "$LOG"
}

t48() {
    setup_sandbox t48
    t4x_nics
    t4x_ctx 'WAN_IF="ETH0"
LAN_IF="ETH1"'
    run_sandbox || return 1
    [ "$(xsel '//interfaces/wan/if' "$xml_file")" = "vtnet0" ] \
        && [ "$(xsel '//interfaces/lan/if' "$xml_file")" = "vtnet1" ] \
        && [ "$(xsel '//interfaces/opt1/if' "$xml_file")" = "vtnet2" ] \
        && [ "$(xsel '//interfaces/wan/spoofmac' "$xml_file")" = "02:00:00:00:00:11" ] || return 1
    # A second unchanged run does nothing.
    _t48_md5=$(file_md5 "$xml_file"); reset_counters
    run_sandbox || return 1
    [ "$(count_lines "$IFACE_LOG")" -eq 0 ] && [ "$(file_md5 "$xml_file")" = "$_t48_md5" ]
}

t49() {
    setup_sandbox t49
    t4x_nics
    t4x_ctx 'WAN_IF="ETH2"
LAN_IF="ETH0"'
    run_sandbox || return 1
    [ "$(xsel '//interfaces/wan/if' "$xml_file")" = "vtnet2" ] \
        && [ "$(xsel '//interfaces/lan/if' "$xml_file")" = "vtnet0" ] \
        && [ "$(xsel '//interfaces/opt1/if' "$xml_file")" = "vtnet1" ] || return 1
    # Swapping the variables swaps the roles; no role is lost or duplicated.
    t4x_ctx 'WAN_IF="ETH0"
LAN_IF="ETH2"'
    run_sandbox || return 1
    [ "$(xsel '//interfaces/wan/if' "$xml_file")" = "vtnet0" ] \
        && [ "$(xsel '//interfaces/lan/if' "$xml_file")" = "vtnet2" ] \
        && [ "$(xcount '//interfaces/wan' "$xml_file")" -eq 1 ] \
        && [ "$(xcount '//interfaces/lan' "$xml_file")" -eq 1 ]
}

t50() {
    setup_sandbox t50
    t4x_nics
    # ETH50 is the highest accepted index, ETH51 is rejected.
    {
        printf 'WAN_IF="ETH50"\nLAN_IF="ETH0"\n'
        printf 'ETH0_MAC="02:00:00:00:00:11"\nETH0_IP="10.1.0.1"\nETH0_MASK="255.255.255.0"\n'
        printf 'ETH50_MAC="02:00:00:00:00:33"\nETH50_IP="198.51.100.5"\nETH50_MASK="255.255.255.0"\n'
    } > "$d/mnt/context.sh"
    run_sandbox || return 1
    [ "$(xsel '//interfaces/wan/if' "$xml_file")" = "vtnet2" ] \
        && [ "$(xsel '//interfaces/lan/if' "$xml_file")" = "vtnet0" ] || return 1
    setup_sandbox t50b
    t4x_nics
    {
        printf 'WAN_IF="ETH51"\nLAN_IF="ETH0"\n'
        printf 'ETH0_MAC="02:00:00:00:00:11"\nETH0_IP="10.1.0.1"\nETH0_MASK="255.255.255.0"\n'
        printf 'ETH51_MAC="02:00:00:00:00:33"\nETH51_IP="198.51.100.5"\nETH51_MASK="255.255.255.0"\n'
    } > "$d/mnt/context.sh"
    # A wrong WAN_IF is ignored and the correct LAN_IF is still applied.
    run_sandbox || return 1
    grep -q "Invalid WAN_IF 'ETH51'.*ignored (invalid_wan_if)" "$LOG" \
        && [ "$(xsel '//interfaces/lan/if' "$xml_file")" = "vtnet0" ] \
        && [ "$(xsel '//interfaces/lan/ipaddr' "$xml_file")" = "10.1.0.1" ]
}

# A wrong WAN_IF / LAN_IF is ignored (logged), the run goes on and the other variable is applied.
t4x_ignored() {
    run_sandbox || return 1
    grep -q "$1" "$LOG"
}

t51_check_vals() {
    _t51_sb="$1"; shift
    for _t51_v in "$@"; do
        setup_sandbox "$_t51_sb"
        t4x_nics
        t4x_ctx "LAN_IF='$_t51_v'"
        t4x_ignored "Invalid LAN_IF.*ignored (invalid_lan_if)" || return 1
        [ "$(count_lines "$FORBIDDEN_OPS_LOG")" -eq 0 ] || return 1
    done
}

t51() {
    # Strict format (part 1/3): empty, lower case, sign, leading zeros, decimal, metacharacter.
    t51_check_vals t51 '' eth1 ETH-1 ETH01 ETH051 ETH1.5 'ETH1;x'
}

t103() {
    # Strict format (part 2/3): command sub, bare ETH, out-of-range, spaces, quotes.
    t51_check_vals t103 'x$(id)' ETH ETH100 'ETH1 ' ' ETH1' 'E T H1' '"ETH1"'
}

t104() {
    # Strict format (part 3/3): control/unicode/zero/plus chars; wrong LAN_IF keeps valid WAN_IF.
    t51_check_vals t104 "$(printf 'ETH1\r')" "$(printf 'ETH1\t')" 'ETH１' ETH00 'ETH+1' "$(printf 'ETH1\nx')" || return 1
    setup_sandbox t51b
    t4x_nics
    t4x_ctx 'WAN_IF="ETH2"
LAN_IF="eth1"'
    t4x_ignored "Invalid LAN_IF.*ignored" && [ "$(xsel '//interfaces/wan/if' "$xml_file")" = "vtnet2" ] \
        && [ "$(xsel '//interfaces/wan/ipaddr' "$xml_file")" = "198.51.100.5" ]
}

t52() {
    # WAN_IF without ETHx_MAC.
    setup_sandbox t52a; t4x_nics
    t4x_ctx 'WAN_IF="ETH3"'
    t4x_ignored "ETH3_MAC is not set.*ignored (missing_wan_if_mac)" || return 1
    # WAN_IF and LAN_IF select one NIC.
    setup_sandbox t52b; t4x_nics
    t4x_ctx 'WAN_IF="ETH1"
LAN_IF="ETH1"'
    t4x_rejected "both select ETH1" || return 1
    # The MAC of the selected NIC is declared twice in the context.
    setup_sandbox t52c; t4x_nics
    t4x_ctx 'WAN_IF="ETH2"
ETH3_MAC="02:00:00:00:00:33"'
    t4x_ignored "also declared for ETH3.*ignored (duplicate_wan_if_mac)" || return 1
    # The NIC is not present (it may still be attaching: retry later).
    setup_sandbox t52d; t4x_nics
    t4x_ctx 'LAN_IF="ETH4"
ETH4_MAC="02:00:00:00:00:99"'
    t4x_rejected "no interface has MAC 02:00:00:00:00:99" || return 1
    # A valid WAN_IF next to a broken LAN_IF: the WAN is applied, the LAN variable is ignored.
    setup_sandbox t52e; t4x_nics
    t4x_ctx 'WAN_IF="ETH0"
LAN_IF="ETH77"'
    t4x_ignored "Invalid LAN_IF 'ETH77'.*ignored" && [ "$(xsel '//interfaces/wan/if' "$xml_file")" = "vtnet0" ] \
        && [ "$(xsel '//interfaces/wan/ipaddr' "$xml_file")" = "10.1.0.1" ]
}

t53() {
    # A TYPE that contradicts WAN_IF is ignored with a warning.
    setup_sandbox t53; t4x_nics
    t4x_ctx 'WAN_IF="ETH1"
ETH0_TYPE="wan"'
    run_sandbox || return 1
    [ "$(xsel '//interfaces/wan/if' "$xml_file")" = "vtnet1" ] \
        && [ "$(xcount '//interfaces/wan' "$xml_file")" -eq 1 ] \
        && grep -q "TYPE 'wan' of vtnet0.*ignored" "$LOG" || return 1
    # Without WAN_IF/LAN_IF the TYPE keeps its previous meaning.
    setup_sandbox t53b; t4x_nics
    t4x_ctx 'ETH0_TYPE="wan"
ETH1_TYPE="lan"'
    run_sandbox || return 1
    [ "$(xsel '//interfaces/wan/if' "$xml_file")" = "vtnet0" ] \
        && [ "$(xsel '//interfaces/lan/if' "$xml_file")" = "vtnet1" ] \
        && ! grep -q "ignored" "$LOG"
}

t54() {
    # Realtek <-> VirtIO and a different NIC order keep the roles bound to the MAC.
    setup_sandbox t54
    add_iface re0 "02:00:00:00:00:11" UP "" "" ""
    add_iface re1 "02:00:00:00:00:22" UP "" "" ""
    t4x_ctx 'WAN_IF="ETH0"
LAN_IF="ETH1"'
    run_sandbox || return 1
    [ "$(xsel '//interfaces/wan/if' "$xml_file")" = "re0" ] || return 1
    rm -f "$MOCK_NET_DIR"/ifaces/*; : > "$MOCK_NET_DIR/if_order"
    add_iface vtnet0 "02:00:00:00:00:22" UP "" "" ""
    add_iface vtnet1 "02:00:00:00:00:11" UP "" "" ""
    run_sandbox || return 1
    [ "$(xsel '//interfaces/wan/if' "$xml_file")" = "vtnet1" ] \
        && [ "$(xsel '//interfaces/lan/if' "$xml_file")" = "vtnet0" ] \
        && [ "$(xsel '//interfaces/wan/spoofmac' "$xml_file")" = "02:00:00:00:00:11" ] \
        && [ "$(xcount '//interfaces/wan' "$xml_file")" -eq 1 ] \
        && [ "$(xcount '//interfaces/lan' "$xml_file")" -eq 1 ]
}

t55() {
    # A third adapter is added, then removed: WAN and LAN stay where they are.
    setup_sandbox t55
    add_iface vtnet0 "02:00:00:00:00:11" UP "" "" ""
    add_iface vtnet1 "02:00:00:00:00:22" UP "" "" ""
    {
        printf 'WAN_IF="ETH0"\nLAN_IF="ETH1"\n'
        printf 'ETH0_MAC="02:00:00:00:00:11"\nETH0_IP="198.51.100.5"\nETH0_MASK="255.255.255.0"\n'
        printf 'ETH1_MAC="02:00:00:00:00:22"\nETH1_IP="10.1.1.1"\nETH1_MASK="255.255.255.0"\n'
    } > "$d/mnt/context.sh"
    run_sandbox || return 1
    add_iface vtnet2 "02:00:00:00:00:33" UP "" "" ""
    printf 'ETH2_MAC="02:00:00:00:00:33"\nETH2_IP="10.1.2.1"\nETH2_MASK="255.255.255.0"\n' >> "$d/mnt/context.sh"
    run_sandbox || return 1
    [ "$(xsel '//interfaces/opt1/if' "$xml_file")" = "vtnet2" ] \
        && [ "$(xsel '//interfaces/wan/if' "$xml_file")" = "vtnet0" ] \
        && [ "$(xsel '//interfaces/lan/if' "$xml_file")" = "vtnet1" ] || return 1
    rm -f "$MOCK_NET_DIR/ifaces/vtnet2"; sed -i.bak '/^vtnet2$/d' "$MOCK_NET_DIR/if_order" && rm -f "$MOCK_NET_DIR/if_order".bak
    sed -i.bak '/^ETH2_/d' "$d/mnt/context.sh" && rm -f "$d/mnt/context.sh".bak
    run_sandbox || return 1
    [ "$(xsel '//interfaces/wan/if' "$xml_file")" = "vtnet0" ] \
        && [ "$(xsel '//interfaces/lan/if' "$xml_file")" = "vtnet1" ]
}

t56() {
    # With an applied spoofmac "ether" shows it and "hwaddr" keeps the real MAC: match the real one.
    setup_sandbox t56
    add_iface vtnet0 "02:00:00:00:00:aa" UP "" "" ""
    printf 'HW=02:00:00:00:00:11\n' >> "$MOCK_NET_DIR/ifaces/vtnet0"
    add_iface vtnet1 "02:00:00:00:00:22" UP "" "" ""
    t4x_ctx 'WAN_IF="ETH0"
LAN_IF="ETH1"'
    run_sandbox || return 1
    [ "$(xsel '//interfaces/wan/if' "$xml_file")" = "vtnet0" ] \
        && [ "$(xsel '//interfaces/wan/spoofmac' "$xml_file")" = "02:00:00:00:00:11" ] \
        && [ "$(sed -n 's/^MAC=//p' "$MOCK_NET_DIR/ifaces/vtnet0")" = "02:00:00:00:00:11" ] || return 1
    # The active address is already right: the next run touches nothing.
    reset_counters
    run_sandbox || return 1
    [ "$(count_lines "$IFACE_LOG")" -eq 0 ]
}

t57() {
    # A role cannot move to a NIC without IP/MASK; if config.xml already binds it there it is kept.
    setup_sandbox t57; t4x_nics
    "$REAL_XMLSTARLET" ed -L \
        -s "//interfaces" -t elem -n wan -v "" \
        -s "//interfaces/wan" -t elem -n if -v "vtnet0" \
        -s "//interfaces/wan" -t elem -n spoofmac -v "02:00:00:00:00:11" \
        -s "//interfaces/wan" -t elem -n ipaddr -v "10.1.0.1" \
        "$xml_file"
    {
        printf 'WAN_IF="ETH1"\nETH0_MAC="02:00:00:00:00:11"\nETH0_IP="10.1.0.1"\nETH0_MASK="255.255.255.0"\n'
        printf 'ETH1_MAC="02:00:00:00:00:22"\n'
    } > "$d/mnt/context.sh"
    t4x_rejected "has no IP/MASK" || return 1
    "$REAL_XMLSTARLET" ed -L -u "//interfaces/wan/if" -v vtnet1 -u "//interfaces/wan/spoofmac" -v "02:00:00:00:00:22" "$xml_file"
    run_sandbox || return 1
    [ "$(xsel '//interfaces/wan/if' "$xml_file")" = "vtnet1" ]
}

t58() {
    # A role held by a VLAN entry is not taken over.
    setup_sandbox t58; t4x_nics
    add_iface vlan0 "02:00:00:00:00:11" UP "VLAN10" "172.16.10.1" "255.255.255.0"
    "$REAL_XMLSTARLET" ed -L \
        -s "//interfaces" -t elem -n wan -v "" \
        -s "//interfaces/wan" -t elem -n if -v "vlan0" \
        -s "//interfaces/wan" -t elem -n ipaddr -v "172.16.10.1" \
        "$xml_file"
    t4x_ctx 'WAN_IF="ETH0"'
    t4x_rejected "held by an unmanaged interface entry"
}

t59() {
    # DNS servers of the NIC chosen by WAN_IF come first.
    setup_sandbox t59; t4x_nics
    t4x_ctx 'WAN_IF="ETH2"
ETH0_DNS="9.9.9.9"
ETH2_DNS="1.1.1.2"'
    run_sandbox || return 1
    [ "$(xsel '(//system/dnsserver)[1]' "$xml_file")" = "1.1.1.2" ]
}

t60() {
    _t60_c="$SRC_DIR/etc/context.d/ContextOnly"
    # No eval in the WAN_IF / LAN_IF helpers, all 51 indices spelled out.
    ! awk '/^_ctx_ifvar_index\(\)/,/^_ctx_if_fail\(\)/' "$_t60_c" | grep -v '^[[:space:]]*#' | grep -q 'eval' || return 1
    [ "$(awk '/^_ctx_eth_mac_of\(\)/,/^}/' "$_t60_c" | grep -c '^        [0-9][0-9]*) _cem_v=')" -eq 51 ] || return 1
    # A re-executed run must not inherit the previous context's WAN_IF / LAN_IF.
    grep -q 'for _cer_v in WAN_GATEWAY WAN_IF LAN_IF ' "$_t60_c"
}

t61() {
    # A TYPE that WAN_IF overrides must not cost the old LAN its role (and the mirror case).
    setup_sandbox t61; t4x_nics
    "$REAL_XMLSTARLET" ed -L \
        -s "//interfaces" -t elem -n lan -v "" \
        -s "//interfaces/lan" -t elem -n if -v "vtnet1" \
        -s "//interfaces/lan" -t elem -n spoofmac -v "02:00:00:00:00:22" \
        -s "//interfaces/lan" -t elem -n ipaddr -v "10.1.1.1" \
        "$xml_file"
    t4x_ctx 'WAN_IF="ETH0"
ETH0_TYPE="lan"'
    run_sandbox || return 1
    [ "$(xsel '//interfaces/wan/if' "$xml_file")" = "vtnet0" ] \
        && [ "$(xsel '//interfaces/lan/if' "$xml_file")" = "vtnet1" ] \
        && [ "$(xcount '//interfaces/lan' "$xml_file")" -eq 1 ] || return 1
    setup_sandbox t61b; t4x_nics
    "$REAL_XMLSTARLET" ed -L \
        -s "//interfaces" -t elem -n wan -v "" \
        -s "//interfaces/wan" -t elem -n if -v "vtnet0" \
        -s "//interfaces/wan" -t elem -n spoofmac -v "02:00:00:00:00:11" \
        -s "//interfaces/wan" -t elem -n ipaddr -v "10.1.0.1" \
        "$xml_file"
    t4x_ctx 'LAN_IF="ETH1"
ETH1_TYPE="wan"'
    run_sandbox || return 1
    [ "$(xsel '//interfaces/lan/if' "$xml_file")" = "vtnet1" ] \
        && [ "$(xsel '//interfaces/wan/if' "$xml_file")" = "vtnet0" ] \
        && [ "$(xcount '//interfaces/wan' "$xml_file")" -eq 1 ]
}

t62() {
    # The OPT number of a NIC that takes wan/lan from WAN_IF is not kept back: the displaced NIC gets opt1.
    setup_sandbox t62; t4x_nics
    t4x_ctx 'WAN_IF="ETH2"
ETH2_TYPE="opt1"'
    run_sandbox || return 1
    [ "$(xsel '//interfaces/wan/if' "$xml_file")" = "vtnet2" ] \
        && [ "$(xsel '//interfaces/opt1/if' "$xml_file")" = "vtnet0" ] \
        && [ "$(xcount '//interfaces/opt2' "$xml_file")" -eq 1 ] || return 1
    # The same for an OPT role the NIC held in config.xml before.
    setup_sandbox t62b; t4x_nics
    t4x_ctx 'ETH0_TYPE="wan"
ETH1_TYPE="lan"'
    run_sandbox || return 1
    [ "$(xsel '//interfaces/opt1/if' "$xml_file")" = "vtnet2" ] || return 1
    t4x_ctx 'WAN_IF="ETH2"
LAN_IF="ETH1"'
    run_sandbox || return 1
    [ "$(xsel '//interfaces/wan/if' "$xml_file")" = "vtnet2" ] \
        && [ "$(xsel '//interfaces/opt1/if' "$xml_file")" = "vtnet0" ] \
        && [ "$(xcount '//interfaces/opt2' "$xml_file")" -eq 0 ]
}

t63() {
    # Error classes: broken context values are PERMANENT, an absent NIC is retried.
    setup_sandbox t63a; t4x_nics
    t4x_ctx 'WAN_IF="ETH3"
ETH3_MAC="not-a-mac"'
    # A malformed MAC voids only that variable (logged), nothing is queued as a failure.
    t4x_ignored "is not a MAC address.*ignored (invalid_wan_if_mac)" && ! grep -rq 'error_class=PERMANENT' "$PFCTX_EVENT_DIR" 2>/dev/null || return 1
    setup_sandbox t63b; t4x_nics
    t4x_ctx 'LAN_IF="ETH4"
ETH4_MAC="02:00:00:00:00:99"'
    t4x_rejected "no interface has MAC" && grep -rq 'error_class=TRANSIENT' "$PFCTX_EVENT_DIR" || return 1
    # A valid WAN_IF next to a LAN_IF without NIC (may still attach): nothing changes, retry later.
    setup_sandbox t63c; t4x_nics
    t4x_ctx 'WAN_IF="ETH0"
LAN_IF="ETH4"
ETH4_MAC="02:00:00:00:00:99"'
    t4x_rejected "no interface has MAC" && [ "$(xcount '//interfaces/wan' "$xml_file")" -eq 0 ] || return 1
    # ETHERNETx_MAC is accepted when ETHx_MAC is not set.
    setup_sandbox t63d; t4x_nics
    {
        printf 'WAN_IF="ETH1"\nLAN_IF="ETH0"\n'
        printf 'ETHERNET0_MAC="02:00:00:00:00:11"\nETHERNET0_IP="10.1.0.1"\nETHERNET0_MASK="255.255.255.0"\n'
        printf 'ETHERNET1_MAC="02:00:00:00:00:22"\nETHERNET1_IP="198.51.100.5"\nETHERNET1_MASK="255.255.255.0"\n'
    } > "$d/mnt/context.sh"
    run_sandbox || return 1
    [ "$(xsel '//interfaces/wan/if' "$xml_file")" = "vtnet1" ] \
        && [ "$(xsel '//interfaces/lan/if' "$xml_file")" = "vtnet0" ]
}

t64() {
    # After WAN_IF moves the WAN, the gateway comes from the new WAN, not from the NIC still described as WAN.
    setup_sandbox t64
    add_iface vtnet0 "02:00:00:00:00:11" UP "WAN" "10.1.0.1" "255.255.255.0"
    add_iface vtnet1 "02:00:00:00:00:22" UP "" "" ""
    add_iface vtnet2 "02:00:00:00:00:33" UP "" "" ""
    "$REAL_XMLSTARLET" ed -L \
        -s "//interfaces" -t elem -n wan -v "" \
        -s "//interfaces/wan" -t elem -n if -v "vtnet0" \
        -s "//interfaces/wan" -t elem -n spoofmac -v "02:00:00:00:00:11" \
        -s "//interfaces/wan" -t elem -n ipaddr -v "10.1.0.1" \
        "$xml_file"
    t4x_ctx 'WAN_IF="ETH2"
ETH0_GATEWAY="10.1.0.254"
ETH2_GATEWAY="198.51.100.254"'
    run_sandbox || return 1
    [ "$(xsel '//interfaces/wan/if' "$xml_file")" = "vtnet2" ] \
        && [ "$(cur_default_gw)" = "198.51.100.254" ]
}


# ---- 0.5.02: early XML-only context (ContextOnly --early) ----
# Image without addresses: WAN has only if/descr/enable, no LAN.
t6x_none_image() {
    "$REAL_XMLSTARLET" ed -L \
        -s "//interfaces" -t elem -n wan -v "" \
        -s "//interfaces/wan" -t elem -n if -v "vtnet0" \
        -s "//interfaces/wan" -t elem -n descr -v "WAN" \
        -s "//interfaces/wan" -t elem -n enable -v "" \
        "$xml_file"
}
t6x_early_ctx() {
    {
        printf '%s\n' "${1:-}"
        printf 'WAN_IF="ETH0"\nLAN_IF="ETH1"\nSET_HOSTNAME="early-host"\nETH0_DNS="9.9.9.9"\n'
        printf 'ETH0_MAC="02:00:2e:08:4f:83"\nETH0_IP="46.8.79.131"\nETH0_MASK="255.255.255.0"\nETH0_GATEWAY="46.8.79.1"\n'
        printf 'ETH1_MAC="02:00:c0:a8:c9:24"\nETH1_IP="192.168.201.36"\nETH1_MASK="255.255.255.0"\n'
    } > "$d/mnt/context.sh"
}
t6x_early_nics() {
    add_iface vtnet0 "02:00:2e:08:4f:83" UP "" "" ""
    add_iface vtnet1 "02:00:c0:a8:c9:24" UP "" "" ""
}
# No live change of any kind happened.
t6x_no_live_ops() {
    [ "$(count_lines "$IFACE_LOG")" -eq 0 ] && [ "$(count_lines "$ROUTE_LOG")" -eq 0 ] \
        && [ "$(count_lines "$HOSTNAME_LOG")" -eq 0 ] && [ "$(count_lines "$CHANGEPASS_COUNT_FILE")" -eq 0 ] \
        && [ "$(count_lines "$RESTART_COUNT_FILE")" -eq 0 ] && [ "$(count_lines "$RELOAD_ALL_COUNT_FILE")" -eq 0 ] \
        && [ "$(count_lines "$RESOLV_WRITE_COUNT_FILE")" -eq 0 ] && [ "$(count_lines "$AUTH_KEYS_WRITE_COUNT_FILE")" -eq 0 ] \
        && [ "$(count_lines "$FORBIDDEN_OPS_LOG")" -eq 0 ] \
        && [ "$(cur_default_gw)" = "10.0.0.1" ] && [ "$(cur_hostname)" = "old-host" ] \
        && [ ! -e "$d/dns.pending" ] && [ ! -e "$d/pfcontext.dns.pending" ] && [ ! -e "$d/pfcontext.apply.pending" ] \
        && [ "$(ev_count -name 'ev.*' -o -name 'retry.*' -o -name 'failed.*')" -eq 0 ] \
        && [ ! -s "$d/firstboot" ] && [ ! -s "$PID" ]
}

t65() {
    # An image without addresses becomes WAN+LAN with addresses, WANGW, DNS and hostname by XML alone.
    setup_sandbox t65
    t6x_none_image
    t6x_early_nics
    t6x_early_ctx 'PASSWORD="Strong!Pass65"
SSH_PUBLIC_KEY="'"$SSH_TEST_KEY"'"'
    _t65_hash=$(xsel "//user[name='admin']/bcrypt-hash" "$xml_file")
    run_early || return 1
    [ "$(xsel '//interfaces/wan/if' "$xml_file")" = "vtnet0" ] \
        && [ "$(xsel '//interfaces/wan/ipaddr' "$xml_file")" = "46.8.79.131" ] \
        && [ "$(xsel '//interfaces/wan/subnet' "$xml_file")" = "24" ] \
        && [ "$(xsel '//interfaces/wan/spoofmac' "$xml_file")" = "02:00:2e:08:4f:83" ] \
        && [ "$(xsel '//interfaces/wan/gateway' "$xml_file")" = "WANGW" ] \
        && [ "$(xsel '//interfaces/lan/if' "$xml_file")" = "vtnet1" ] \
        && [ "$(xsel '//interfaces/lan/ipaddr' "$xml_file")" = "192.168.201.36" ] \
        && [ "$(xsel '//interfaces/lan/subnet' "$xml_file")" = "24" ] \
        && [ "$(xcount '//interfaces/lan/enable' "$xml_file")" -eq 1 ] \
        && [ "$(xsel "//gateways/gateway_item[name='WANGW']/gateway" "$xml_file")" = "46.8.79.1" ] \
        && [ "$(xsel '//gateways/defaultgw4' "$xml_file")" = "WANGW" ] \
        && [ "$(xsel '//system/hostname' "$xml_file")" = "early-host" ] \
        && [ "$(xsel '//system/dnsserver' "$xml_file")" = "9.9.9.9" ] || return 1
    t6x_no_live_ops || return 1
    grep -q "Early context finished" "$LOG" || return 1
    # Nothing but config.xml was touched by the password/SSH settings of the context.
    [ -n "$_t65_hash" ] && [ "$(xsel "//user[name='admin']/bcrypt-hash" "$xml_file")" = "$_t65_hash" ] \
        && [ "$(xcount '//authorizedkeys' "$xml_file")" -eq 0 ] || return 1
    # A second early run does not rewrite config.xml and adds no backup.
    _t65_md5=$(file_md5 "$xml_file")
    _t65_bk=$(find "$d/backup" -type f | wc -l | awk '{print $1}')
    run_early || return 1
    [ "$(file_md5 "$xml_file")" = "$_t65_md5" ] && t6x_no_live_ops \
        && [ "$(find "$d/backup" -type f | wc -l | awk '{print $1}')" -eq "$_t65_bk" ]
}

t66() {
    # After pfSense applied the early XML, the boot-service run finds the network unchanged
    # and only does the remaining work (password, SSH).
    setup_sandbox t66
    t6x_none_image
    t6x_early_nics
    t6x_early_ctx 'PASSWORD="Strong!Pass66"'
    run_early || return 1
    # What interfaces_configure/system_routing_configure would have done.
    add_iface vtnet0 "02:00:2e:08:4f:83" UP "WAN" "46.8.79.131" "255.255.255.0"
    add_iface vtnet1 "02:00:c0:a8:c9:24" UP "LAN" "192.168.201.36" "255.255.255.0"
    printf 'default\t46.8.79.1\twan\n' > "$MOCK_ROUTES_FILE"
    printf 'early-host\n' > "$MOCK_HOSTNAME_FILE"
    printf 'nameserver 9.9.9.9\n' > "$d/resolv.conf"
    reset_counters
    ( export PFCTX_EVENT_TYPE=boot; run_sandbox ) || return 1
    [ "$(count_lines "$IFACE_LOG")" -eq 0 ] && [ "$(count_lines "$ROUTE_LOG")" -eq 0 ] \
        && [ "$(count_lines "$RESTART_COUNT_FILE")" -eq 0 ] && [ "$(count_lines "$RELOAD_ALL_COUNT_FILE")" -eq 0 ] \
        && [ "$(count_lines "$HOSTNAME_LOG")" -eq 0 ] \
        && [ "$(count_lines "$CHANGEPASS_COUNT_FILE")" -eq 1 ] \
        && [ "$(xsel '//interfaces/wan/ipaddr' "$xml_file")" = "46.8.79.131" ] \
        && [ "$(xsel '//interfaces/lan/ipaddr' "$xml_file")" = "192.168.201.36" ]
}

t67() {
    # Invalid network context and a missing context device change nothing and queue nothing.
    setup_sandbox t67
    t6x_none_image
    t6x_early_nics
    _t67_md5=$(file_md5 "$xml_file")
    t6x_early_ctx ''
    # One NIC for both roles cannot be resolved: the run is refused whole.
    sed -i.bak 's/^WAN_IF=.*/WAN_IF="ETH1"/' "$d/mnt/context.sh"
    if run_early; then return 1; fi
    [ "$(file_md5 "$xml_file")" = "$_t67_md5" ] && t6x_no_live_ops || return 1
    t6x_early_ctx ''
    rm -f "$d/cd0"
    run_early || return 1
    [ "$(file_md5 "$xml_file")" = "$_t67_md5" ] && t6x_no_live_ops && grep -q "Early context skipped" "$LOG"
}

t68() {
    # Early mode is chosen only by the command line: context.sh cannot switch it off or on.
    setup_sandbox t68
    t6x_none_image
    t6x_early_nics
    t6x_early_ctx 'PASSWORD="Strong!Pass68"
_ctx_early=0
PFCTX_EARLY=0'
    run_early || return 1
    t6x_no_live_ops || return 1
    setup_sandbox t68b
    t6x_none_image
    t6x_early_nics
    t6x_early_ctx 'PASSWORD="Strong!Pass68"
_ctx_early=1'
    run_sandbox || return 1
    [ "$(count_lines "$IFACE_LOG")" -gt 0 ] && [ "$(count_lines "$CHANGEPASS_COUNT_FILE")" -eq 1 ]
}


t69() {
    # The clone of an image with a static WAN in another subnet (the case of 0.5.01): the early run
    # replaces address and gateway in config.xml only, so no live address change can drop the route.
    setup_sandbox t69
    add_iface vtnet0 "02:00:2e:08:4f:83" UP "WAN" "109.248.231.28" "255.255.255.0"
    add_iface vtnet1 "02:00:c0:a8:c9:24" UP "" "" ""
    printf 'default\t109.248.231.1\twan\n' > "$MOCK_ROUTES_FILE"
    "$REAL_XMLSTARLET" ed -L \
        -s "//interfaces" -t elem -n wan -v "" \
        -s "//interfaces/wan" -t elem -n if -v "vtnet0" \
        -s "//interfaces/wan" -t elem -n descr -v "WAN" \
        -s "//interfaces/wan" -t elem -n enable -v "" \
        -s "//interfaces/wan" -t elem -n ipaddr -v "109.248.231.28" \
        -s "//interfaces/wan" -t elem -n subnet -v "24" \
        -s "//interfaces/wan" -t elem -n gateway -v "WANGW" \
        -s "/pfsense" -t elem -n gateways -v "" \
        -s "//gateways" -t elem -n gateway_item -v "" \
        -s "//gateways/gateway_item" -t elem -n interface -v "wan" \
        -s "//gateways/gateway_item" -t elem -n gateway -v "109.248.231.1" \
        -s "//gateways/gateway_item" -t elem -n name -v "WANGW" \
        -s "//gateways" -t elem -n defaultgw4 -v "WANGW" \
        "$xml_file"
    t6x_early_ctx ''
    run_early || return 1
    [ "$(xsel '//interfaces/wan/ipaddr' "$xml_file")" = "46.8.79.131" ] \
        && [ "$(xsel "//gateways/gateway_item[name='WANGW']/gateway" "$xml_file")" = "46.8.79.1" ] \
        && [ "$(xcount "//gateways/gateway_item[name='WANGW']" "$xml_file")" -eq 1 ] \
        && [ "$(xsel '//interfaces/lan/ipaddr' "$xml_file")" = "192.168.201.36" ] \
        && [ "$(count_lines "$IFACE_LOG")" -eq 0 ] && [ "$(count_lines "$ROUTE_LOG")" -eq 0 ] \
        && [ "$(cur_default_gw)" = "109.248.231.1" ] \
        && [ "$(ev_count -name 'ev.*' -o -name 'retry.*' -o -name 'failed.*')" -eq 0 ] \
        && ! grep -q "Default route changed during ifconfig" "$LOG"
}

t70() {
    # Early mode trusts only its own successful mount: a failed mount or a foreign mount of the
    # mount point is skipped even though a valid context.sh sits there; a pending apply intent too.
    setup_sandbox t70
    t6x_none_image
    t6x_early_nics
    t6x_early_ctx ''
    _t70_md5=$(file_md5 "$xml_file")
    if ( export MOCK_MOUNT_FAIL=1; run_early ); then :; else return 1; fi
    [ "$(file_md5 "$xml_file")" = "$_t70_md5" ] && t6x_no_live_ops && grep -q "cannot mount" "$LOG" || return 1
    ( export MOCK_MOUNTED_LINE="/dev/other on $d/mnt (cd9660, local)"; run_early ) || return 1
    [ "$(file_md5 "$xml_file")" = "$_t70_md5" ] && t6x_no_live_ops && grep -q "already mounted by someone else" "$LOG" || return 1
    printf 'pending=1\n' > "$d/pfcontext.apply.pending"
    run_early || return 1
    [ "$(file_md5 "$xml_file")" = "$_t70_md5" ] && grep -q "apply intent is pending" "$LOG"
}

t71() {
    # A gateway outside the planned WAN subnet and a role that the plan would drop are refused
    # before any write; config.xml and the backup directory stay as they were.
    setup_sandbox t71
    t6x_none_image
    t6x_early_nics
    t6x_early_ctx ''
    sed -i.bak 's/^ETH0_GATEWAY=.*/ETH0_GATEWAY="192.0.2.1"/' "$d/mnt/context.sh"
    _t71_md5=$(file_md5 "$xml_file")
    _t71_bk=$(find "$d/backup" -type f | wc -l | awk '{print $1}')
    run_early && return 1
    [ "$(file_md5 "$xml_file")" = "$_t71_md5" ] && t6x_no_live_ops \
        && [ "$(find "$d/backup" -type f | wc -l | awk '{print $1}')" -eq "$_t71_bk" ] \
        && grep -q "not on-link" "$LOG" || return 1
    setup_sandbox t71b
    t6x_none_image
    "$REAL_XMLSTARLET" ed -L -s "//interfaces" -t elem -n opt1 -v "" -s "//interfaces/opt1" -t elem -n if -v "vtnet7" \
        -s "//interfaces/opt1" -t elem -n spoofmac -v "02:00:00:00:07:07" -s "//interfaces/opt1" -t elem -n ipaddr -v "10.7.0.1" \
        -s "//interfaces/opt1" -t elem -n subnet -v "24" "$xml_file"
    t6x_early_nics
    t6x_early_ctx ''
    _t71_md5=$(file_md5 "$xml_file")
    run_early && return 1
    [ "$(file_md5 "$xml_file")" = "$_t71_md5" ] && [ "$(xcount '//interfaces/opt1' "$xml_file")" -eq 1 ] && t6x_no_live_ops
}

t72() {
    # The WAN gateway that remains after the early run must be enabled and on-link: an inherited
    # off-link or disabled WANGW (no gateway in the context) stops the write.
    for _t72_mode in offlink disabled defaultgw; do
        setup_sandbox t72
        t6x_none_image
        t6x_early_nics
        "$REAL_XMLSTARLET" ed -L \
            -s "/pfsense" -t elem -n gateways -v "" \
            -s "//gateways" -t elem -n gateway_item -v "" \
            -s "//gateways/gateway_item" -t elem -n interface -v "wan" \
            -s "//gateways/gateway_item" -t elem -n gateway -v "$([ "$_t72_mode" = offlink ] && echo 192.0.2.1 || echo 46.8.79.1)" \
            -s "//gateways/gateway_item" -t elem -n name -v "WANGW" \
            "$xml_file"
        [ "$_t72_mode" != disabled ] || "$REAL_XMLSTARLET" ed -L -s "//gateways/gateway_item" -t elem -n disabled -v "" "$xml_file"
        "$REAL_XMLSTARLET" ed -L -s "//interfaces/wan" -t elem -n gateway -v WANGW "$xml_file"
        if [ "$_t72_mode" = defaultgw ]; then
            # WAN has an on-link gateway of its own, but the system default points off-link.
            "$REAL_XMLSTARLET" ed -L -u "//gateways/gateway_item/gateway" -v 46.8.79.1 \
                -s "//gateways" -t elem -n gateway_item -v "" \
                -s "//gateways/gateway_item[last()]" -t elem -n interface -v wan \
                -s "//gateways/gateway_item[last()]" -t elem -n gateway -v 192.0.2.1 \
                -s "//gateways/gateway_item[last()]" -t elem -n name -v WAN_OLD \
                -s "//gateways" -t elem -n defaultgw4 -v WAN_OLD "$xml_file"
        fi
        t6x_early_ctx ''
        sed -i.bak '/^ETH0_GATEWAY=/d;/^WAN_GATEWAY=/d' "$d/mnt/context.sh"
        _t72_md5=$(file_md5 "$xml_file")
        run_early && return 1
        [ "$(file_md5 "$xml_file")" = "$_t72_md5" ] && t6x_no_live_ops && grep -q "missing, disabled or not on-link" "$LOG" || return 1
    done
}

t73() {
    # Early mode: a wrong WAN_IF is ignored and the correct LAN_IF is written to config.xml.
    setup_sandbox t73
    t6x_none_image
    t6x_early_nics
    t6x_early_ctx ''
    sed -i.bak 's/^WAN_IF=.*/WAN_IF="eth0"/' "$d/mnt/context.sh"
    run_early || return 1
    grep -q "Invalid WAN_IF 'eth0'.*ignored (invalid_wan_if)" "$LOG" \
        && grep -q "Early context finished" "$LOG" \
        && [ "$(xsel '//interfaces/lan/if' "$xml_file")" = "vtnet1" ] \
        && [ "$(xsel '//interfaces/lan/ipaddr' "$xml_file")" = "192.168.201.36" ] \
        && [ "$(xsel '//interfaces/wan/if' "$xml_file")" = "vtnet0" ] \
        && [ "$(xsel '//interfaces/wan/ipaddr' "$xml_file")" = "46.8.79.131" ] \
        && t6x_no_live_ops
}

t74_setup() {
    # A configured pair: WAN on vtnet0 (ETH0), LAN on vtnet1 (ETH1), both with their MAC and address.
    setup_sandbox "$1"
    add_iface vtnet0 "02:00:00:00:00:11" UP "WAN" "10.1.0.1" "255.255.255.0"
    add_iface vtnet1 "02:00:00:00:00:22" UP "LAN" "10.1.1.1" "255.255.255.0"
    "$REAL_XMLSTARLET" ed -L \
        -s "//interfaces" -t elem -n wan -v "" \
        -s "//interfaces/wan" -t elem -n if -v vtnet0 -s "//interfaces/wan" -t elem -n descr -v WAN \
        -s "//interfaces/wan" -t elem -n enable -v "" -s "//interfaces/wan" -t elem -n spoofmac -v "02:00:00:00:00:11" \
        -s "//interfaces/wan" -t elem -n ipaddr -v 10.1.0.1 -s "//interfaces/wan" -t elem -n subnet -v 24 \
        -s "//interfaces" -t elem -n lan -v "" \
        -s "//interfaces/lan" -t elem -n if -v vtnet1 -s "//interfaces/lan" -t elem -n descr -v LAN \
        -s "//interfaces/lan" -t elem -n enable -v "" -s "//interfaces/lan" -t elem -n spoofmac -v "02:00:00:00:00:22" \
        -s "//interfaces/lan" -t elem -n ipaddr -v 10.1.1.1 -s "//interfaces/lan" -t elem -n subnet -v 24 \
        "$xml_file"
    {
        printf '%s\n' "$2"
        printf 'ETH0_MAC="02:00:00:00:00:11"\nETH0_IP="10.1.0.1"\nETH0_MASK="255.255.255.0"\n'
        printf 'ETH1_MAC="02:00:00:00:00:22"\nETH1_IP="10.1.1.1"\nETH1_MASK="255.255.255.0"\n'
    } > "$d/mnt/context.sh"
}

t74() {
    # A valid variable that takes the NIC of the role whose variable is ignored is a conflict:
    # refused whole, both roles stay (normal and early run; the other direction too).
    for _t74_ctx in 'WAN_IF="ETH1"
LAN_IF="eth0"' 'WAN_IF="eth1"
LAN_IF="ETH0"'; do
        for _t74_mode in run_sandbox run_early; do
            t74_setup t74 "$_t74_ctx"
            _t74_md5=$(file_md5 "$xml_file")
            if "$_t74_mode"; then return 1; fi
            [ "$(file_md5 "$xml_file")" = "$_t74_md5" ] && [ "$(count_lines "$IFACE_LOG")" -eq 0 ] \
                && [ "$(xsel '//interfaces/wan/if' "$xml_file")" = vtnet0 ] \
                && [ "$(xsel '//interfaces/lan/if' "$xml_file")" = vtnet1 ] \
                && grep -Eq "role would lose its NIC.*refusing to modify network assignments" "$LOG" || return 1
            if [ "$_t74_mode" = run_sandbox ]; then
                grep -rEq 'ignored_(wan|lan)_if_conflict' "$PFCTX_EVENT_DIR" || return 1
            fi
        done
    done
    # No conflict: the valid WAN_IF keeps its own NIC, the ignored LAN_IF leaves the LAN as it is.
    t74_setup t74b 'WAN_IF="ETH0"
LAN_IF="eth1"'
    sed -i.bak 's/^ETH0_IP=.*/ETH0_IP="10.1.0.2"/' "$d/mnt/context.sh"
    run_sandbox || return 1
    [ "$(xsel '//interfaces/wan/if' "$xml_file")" = vtnet0 ] && [ "$(xsel '//interfaces/wan/ipaddr' "$xml_file")" = 10.1.0.2 ] \
        && [ "$(xsel '//interfaces/lan/if' "$xml_file")" = vtnet1 ] \
        && [ "$(xsel '//interfaces/lan/ipaddr' "$xml_file")" = 10.1.1.1 ] && grep -q "Invalid LAN_IF 'eth1'.*ignored" "$LOG"
}

t75() {
    # Two roles must never end on one NIC: WAN_IF takes vtnet1 (the LAN NIC), LAN_IF is wrong, and a third
    # NIC with ETH2_TYPE=lan but no IP/MASK would only keep the lan role name. Refused before any live step.
    for _t75_mode in run_sandbox run_early; do
        t74_setup t75 'WAN_IF="ETH1"
LAN_IF="eth0"'
        add_iface vtnet2 "02:00:00:00:00:33" UP "" "" ""
        printf 'ETH2_MAC="02:00:00:00:00:33"\nETH2_TYPE="lan"\n' >> "$d/mnt/context.sh"
        _t75_md5=$(file_md5 "$xml_file")
        if "$_t75_mode"; then return 1; fi
        [ "$(file_md5 "$xml_file")" = "$_t75_md5" ] && [ "$(count_lines "$IFACE_LOG")" -eq 0 ] \
            && [ "$(xsel '//interfaces/wan/if' "$xml_file")" = vtnet0 ] \
            && [ "$(xsel '//interfaces/lan/if' "$xml_file")" = vtnet1 ] || return 1
        grep -q "Two roles would share one NIC" "$LOG" || return 1
        if [ "$_t75_mode" = run_sandbox ]; then
            grep -rq 'role_nic_conflict' "$PFCTX_EVENT_DIR" || return 1
        fi
    done
}

# Words of the single context.sh control-variable list in ContextOnly: the raw lines between the opening
# `readonly _pfctx_ctl_vars="` line and the closing `"` line of the SAVE block, one word per line, in the
# order of the file. Nothing is stripped: in POSIX sh a "#" inside double quotes is an ordinary word, so a
# comment inside the list stays a word and is rejected by _t76_static as "not a variable name".
# Args: $1 - ContextOnly path. Returns: 1 if the list is missing, unterminated or declared more than once.
_t76_names() {
    [ "$(grep -c '^readonly _pfctx_ctl_vars="$' "$1")" -eq 1 ] || return 1
    _t76_blk=$(sed -n '/^ *# --- BEGIN SAVE CONTROL VARS ---/,/^ *# --- END SAVE CONTROL VARS ---/p' "$1" \
        | sed -n '/^readonly _pfctx_ctl_vars="$/,/^"$/p')
    [ "$(printf '%s\n' "$_t76_blk" | tail -n 1)" = '"' ] || return 1
    printf '%s\n' "$_t76_blk" | sed -e '1d' -e '$d' | tr -s ' \t' '\n' | grep .
}

# Static part of t76: ContextOnly protects the context.sh control variables through ONE readonly list.
# Every word is a plain variable name (a stray "#" or quote fails here), no name repeats, the key names are
# in it, the list is assigned exactly once, and the file holds exactly two loops over _pfctx_pv, both of
# the anchored form `for _pfctx_pv in $_pfctx_ctl_vars; do` (a commented-out or hard-coded loop fails),
# one inside the SAVE block and one inside the RESTORE block, each with the default-IFS wrapper lines.
# Args: $1 - ContextOnly path. Returns: 0 if so, 1 otherwise.
# shellcheck disable=SC2016 # The patterns below are literal source text of ContextOnly, not expansions.
_t76_static() {
    _t76_s=$(_t76_names "$1") || return 1
    [ -n "$_t76_s" ] || return 1
    ! printf '%s\n' "$_t76_s" | grep -qv '^[A-Za-z_][A-Za-z0-9_]*$' || return 1
    [ -z "$(printf '%s\n' "$_t76_s" | sort | uniq -d)" ] || return 1
    for _t76_k in PATH XML_BASELINE_FILE XML_SYNC_FAILED CONTEXT_ERROR PFCTX_CONFIG_LOCK backup_xml_file PFCTX_FS PFCTX_RS; do
        printf '%s\n' "$_t76_s" | grep -qx "$_t76_k" || return 1
    done
    [ "$(grep -c '_pfctx_ctl_vars=' "$1")" -eq 1 ] || return 1
    [ "$(grep -c 'for _pfctx_pv in ' "$1")" -eq 2 ] || return 1
    [ "$(grep -c '^[[:space:]]*for _pfctx_pv in \$_pfctx_ctl_vars; do$' "$1")" -eq 2 ] || return 1
    for _t76_b in SAVE RESTORE; do
        _t76_blk=$(sed -n "/^ *# --- BEGIN $_t76_b CONTROL VARS ---/,/^ *# --- END $_t76_b CONTROL VARS ---/p" "$1" \
            | sed 's/^[[:space:]]*//')
        [ "$(printf '%s\n' "$_t76_blk" | grep -c '^for _pfctx_pv in \$_pfctx_ctl_vars; do$')" -eq 1 ] || return 1
        printf '%s\n' "$_t76_blk" | grep -Fxq 'IFS=$(printf '"' \\t\\n_'"'); IFS=${IFS%_}' || return 1
        printf '%s\n' "$_t76_blk" | grep -Fxq 'if [ "$_pfctx_ifs_set" = set ]; then IFS=$_pfctx_ifs_val; else unset IFS; fi' || return 1
    done
}

# Dynamic part of t76: run the real SAVE and RESTORE blocks of ContextOnly around a hostile "context.sh" and
# compare every protected variable afterwards. Half of the names are set before the save and half are unset;
# the hostile step overrides all of them (straight-line assignments: a loop there would depend on IFS) and
# then does one thing, selected by $2:
#   ifs_comma | ifs_empty | ifs_unset | ifs_name - leaves IFS as ",", "" , unset or "_" (the restore loop
#                                                  must still work and must hand that IFS back);
#   ro_assign | ro_unset - tries to assign or unset the list itself: the shell must stop (fail closed)
#                          or, if it goes on, still restore every variable.
# Args: $1 - ContextOnly path, $2 - variant. Returns: 0 if the variable states are as expected, 1 otherwise.
# shellcheck disable=SC2016 # The generated lines are literal shell text, not expansions.
_t76_run() {
    _t76_f="$TMPDIR_ROOT/t76.$2.$$.sh"
    _t76_names "$1" > "$_t76_f.names" || return 1
    {
        _t76_i=0
        while read -r _t76_n; do
            _t76_i=$((_t76_i + 1))
            [ "$_t76_n" = PATH ] && continue
            if [ $((_t76_i % 2)) -eq 0 ]; then printf '%s=orig_%s\n' "$_t76_n" "$_t76_n"; else printf 'unset %s\n' "$_t76_n"; fi
        done < "$_t76_f.names"
        printf '%s\n' '_t76_path0=$PATH'
        sed -n '/^ *# --- BEGIN SAVE CONTROL VARS ---/,/^ *# --- END SAVE CONTROL VARS ---/p' "$1"
        case "$2" in
            ifs_comma) printf '%s\n' 'IFS=,' ;;
            ifs_empty) printf '%s\n' 'IFS=' ;;
            ifs_unset) printf '%s\n' 'unset IFS' ;;
            ifs_name) printf '%s\n' 'IFS=_' ;;
            ro_assign) printf '%s\n' '_pfctx_ctl_vars=evil' 'echo ALIVE' ;;
            ro_unset) printf '%s\n' 'unset _pfctx_ctl_vars' 'echo ALIVE' ;;
        esac
        while read -r _t76_n; do
            printf '%s=evil_%s\n' "$_t76_n" "$_t76_n"
        done < "$_t76_f.names"
        sed -n '/^ *# --- BEGIN RESTORE CONTROL VARS ---/,/^ *# --- END RESTORE CONTROL VARS ---/p' "$1"
        _t76_i=0
        while read -r _t76_n; do
            _t76_i=$((_t76_i + 1))
            if [ "$_t76_n" = PATH ]; then
                printf '%s\n' '[ "$PATH" = "$_t76_path0" ] || echo BAD:PATH'
            elif [ $((_t76_i % 2)) -eq 0 ]; then
                printf '[ "${%s-UNSET}" = "orig_%s" ] || echo BAD:%s\n' "$_t76_n" "$_t76_n" "$_t76_n"
            else
                printf '[ -z "${%s+x}" ] || echo BAD:%s\n' "$_t76_n" "$_t76_n"
            fi
        done < "$_t76_f.names"
        case "$2" in
            ifs_comma) printf '%s\n' '[ "$IFS" = , ] || echo BAD:IFS' ;;
            ifs_empty) printf '%s\n' '[ "${IFS+set}" = set ] && [ -z "$IFS" ] || echo BAD:IFS' ;;
            ifs_unset) printf '%s\n' '[ -z "${IFS+x}" ] || echo BAD:IFS' ;;
            ifs_name) printf '%s\n' '[ "$IFS" = _ ] || echo BAD:IFS' ;;
        esac
        printf '%s\n' 'echo DONE'
    } > "$_t76_f"
    _t76_rc=0
    _t76_out=$(sh "$_t76_f" 2>/dev/null) || _t76_rc=$?
    rm -f "$_t76_f" "$_t76_f.names"
    ! printf '%s\n' "$_t76_out" | grep -q '^BAD:' || return 1
    if printf '%s\n' "$_t76_out" | grep -qx DONE; then
        [ "$_t76_rc" -eq 0 ]
        return
    fi
    # No DONE: only the fail-closed stop of the readonly list is acceptable, and only before ALIVE.
    case "$2" in
        ro_*) [ "$_t76_rc" -ne 0 ] && ! printf '%s\n' "$_t76_out" | grep -qx ALIVE ;;
        *) return 1 ;;
    esac
}

t76() {
    # One readonly list for save and restore: a name can no longer be saved but not restored (or the reverse),
    # context.sh cannot shorten the list, and a changed IFS cannot break the loops.
    _t76_static "$CONTEXT_ONLY" || return 1
    for _t76_v in ifs_comma ifs_empty ifs_unset ifs_name ro_assign ro_unset; do
        _t76_run "$CONTEXT_ONLY" "$_t76_v" || return 1
    done
}

t77() {
    # A rerun must drop every ETHx_*/ETHERNETx_* value of the previous context, and only those.
    _t77_f="$TMPDIR_ROOT/t77.rerun.$$.sh"
    awk '/^_ctx_exec_rerun\(\)/,/^}/' "$CONTEXT_ONLY" | sed 's/^[[:space:]]*exec[[:space:]].*$/    return 0/' > "$_t77_f"
    [ "$(grep -c '^_ctx_exec_rerun()' "$_t77_f")" -eq 1 ] || return 1
    ! grep -Eq '(^|[[:space:];])exec[[:space:]]' "$_t77_f" || return 1
    grep -q '^    return 0$' "$_t77_f" || return 1
    cat >> "$_t77_f" <<'T77EOF'
PFCTX_RERUN_COUNT=0
_t77_gone="ETH0_MAC ETH0_GATEWAY ETH12_DNS ETH50_IP ETHERNET0_MAC ETHERNET3_DNS ETHERNET7_TYPE WAN_IF LAN_IF WAN_GATEWAY"
# Names outside the ETH<digits>_ / ETHERNET<digits>_ pattern belong to someone else.
_t77_kept="ETH_NAME ETHFOO ETH1A_X ETHERNETX_1 NOTETH0_MAC ETH0 ETHERNET"
# One ETH<digits>_ and one ETHERNET<digits>_ value stay shell-local (not exported): only `set` sees them.
_t77_local="ETH12_DNS ETHERNET3_DNS"
# A parent environment may export these names; an assignment would keep that flag, so drop it first.
for _n in $_t77_local; do
    unset "$_n"
done
for _n in $_t77_gone $_t77_kept; do
    case " $_t77_local " in
        *" $_n "*) eval "$_n=v_$_n" ;;
        *) eval "$_n=v_$_n; export $_n" ;;
    esac
done
_ctx_exec_rerun manual
[ "$PFCTX_RERUN_COUNT" = 1 ] || exit 1
for _n in $_t77_gone; do
    eval "[ -z \"\${$_n+x}\" ]" || exit 2
done
for _n in $_t77_kept; do
    eval "[ \"\${$_n-UNSET}\" = \"v_$_n\" ]" || exit 3
done
set | grep -E '^(ETH|ETHERNET)[0-9]+_' && exit 4
[ -z "$(env | grep -E '^(ETH|ETHERNET)[0-9]+_')" ] || exit 5
exit 0
T77EOF
    sh "$_t77_f" > /dev/null 2>&1
    _t77_rc=$?
    rm -f "$_t77_f"
    return "$_t77_rc"
}

t78() {
    _t78_nl='
'
    # O2 TDD (H1): batched inventory and per-interface XML update deduplicate repeated child tags,
    # handle special-char <descr>, preserve unmanaged VLAN roles, stay idempotent on rerun, and
    # still refuse duplicate role elements before any live/XML change.
    setup_sandbox t78
    add_iface vtnet0 "02:00:00:00:00:11" UP "WAN" "10.0.0.10" "255.255.255.0"
    add_iface vtnet1 "02:00:00:00:00:aa" UP "LAN" "192.168.10.1" "255.255.255.0"
    # Seed wan + lan (with duplicate <ipaddr>/<enable>, missing <subnet>, uppercase <spoofmac>,
    # special-char <descr>) plus an unmanaged VLAN carrying WAN's MAC (must stay untouched).
    "$REAL_XMLSTARLET" ed -L -d "//interfaces/*" \
        -s "//interfaces" -t elem -n "wan" -v "" \
        -s "//interfaces/wan" -t elem -n "if" -v "vtnet0" \
        -s "//interfaces/wan" -t elem -n "descr" -v "WAN" \
        -s "//interfaces/wan" -t elem -n "enable" -v "" \
        -s "//interfaces/wan" -t elem -n "ipaddr" -v "10.0.0.10" \
        -s "//interfaces/wan" -t elem -n "subnet" -v "24" \
        -s "//interfaces/wan" -t elem -n "spoofmac" -v "02:00:00:00:00:11" \
        -s "//interfaces/wan" -t elem -n "blockpriv" -v "" \
        -s "//interfaces/wan" -t elem -n "blockbogons" -v "" \
        -s "//interfaces" -t elem -n "lan" -v "" \
        -s "//interfaces/lan" -t elem -n "if" -v "vtnet1" \
        -s "//interfaces/lan" -t elem -n "descr" -v "Old LAN &amp; Main (1)" \
        -s "//interfaces/lan" -t elem -n "enable" -v "" \
        -s "//interfaces/lan" -t elem -n "enable" -v "" \
        -s "//interfaces/lan" -t elem -n "ipaddr" -v "192.168.10.1" \
        -s "//interfaces/lan" -t elem -n "ipaddr" -v "192.168.10.99" \
        -s "//interfaces/lan" -t elem -n "spoofmac" -v "02:00:00:00:00:AA" \
        -s "//interfaces" -t elem -n "opt1" -v "" \
        -s "//interfaces/opt1" -t elem -n "if" -v "vtnet0.100" \
        -s "//interfaces/opt1" -t elem -n "descr" -v "Corp VLAN 100" \
        -s "//interfaces/opt1" -t elem -n "spoofmac" -v "02:00:00:00:00:11" \
        "$xml_file" || return 1
    cat > "$d/mnt/context.sh" <<'EOF'
ETH0_MAC="02:00:00:00:00:11"
ETH0_IP="10.0.0.10"
ETH0_MASK="255.255.255.0"
ETH0_TYPE="wan"
ETH1_MAC="02:00:00:00:00:aa"
ETH1_IP="10.201.0.25"
ETH1_MASK="255.255.255.128"
ETH1_TYPE="lan"
EOF
    run_sandbox || return 1
    [ "$(xcount '//interfaces/lan/ipaddr' "$xml_file")" -eq 1 ] \
        && [ "$(xsel '//interfaces/lan/ipaddr' "$xml_file")" = "10.201.0.25" ] \
        && [ "$(xcount '//interfaces/lan/subnet' "$xml_file")" -eq 1 ] \
        && [ "$(xsel '//interfaces/lan/subnet' "$xml_file")" = "25" ] \
        && [ "$(xcount '//interfaces/lan/enable' "$xml_file")" -eq 1 ] \
        && [ "$(xcount '//interfaces/lan/descr' "$xml_file")" -eq 1 ] \
        && [ "$(xsel '//interfaces/lan/descr' "$xml_file")" = "LAN" ] \
        && [ "$(xcount '//interfaces/lan/spoofmac' "$xml_file")" -eq 1 ] \
        && [ "$(xsel '//interfaces/lan/spoofmac' "$xml_file")" = "02:00:00:00:00:aa" ] \
        && [ "$(xsel '//interfaces/opt1/if' "$xml_file")" = "vtnet0.100" ] \
        && [ "$(xsel '//interfaces/opt1/descr' "$xml_file")" = "Corp VLAN 100" ] || return 1
    # Repeat run must be strictly idempotent (no XML rewrite, no reloads).
    _t78_md5=$(file_md5 "$xml_file")
    reset_counters
    run_sandbox || return 1
    [ "$(file_md5 "$xml_file")" = "$_t78_md5" ] \
        && [ "$(count_lines "$RESTART_COUNT_FILE")" -eq 0 ] \
        && [ "$(count_lines "$IFACE_LOG")" -eq 0 ] || return 1

    # Duplicate role element (<lan> twice) must be refused before any live or XML change.
    setup_sandbox t78dup
    add_iface vtnet0 "02:00:00:00:00:11" UP "WAN" "10.0.0.10" "255.255.255.0"
    add_iface vtnet1 "02:00:00:00:00:22" UP "LAN" "192.168.10.1" "255.255.255.0"
    "$REAL_XMLSTARLET" ed -L -d "//interfaces/*" \
        -s "//interfaces" -t elem -n "wan" -v "" \
        -s "//interfaces/wan" -t elem -n "if" -v "vtnet0" \
        -s "//interfaces/wan" -t elem -n "spoofmac" -v "02:00:00:00:00:11" \
        -s "//interfaces" -t elem -n "lan" -v "" \
        -s "//interfaces/lan[1]" -t elem -n "if" -v "vtnet1" \
        -s "//interfaces/lan[1]" -t elem -n "spoofmac" -v "02:00:00:00:00:22" \
        -s "//interfaces" -t elem -n "lan" -v "" \
        -s "//interfaces/lan[last()]" -t elem -n "if" -v "vtnet9" "$xml_file" || return 1
    _t78d_md5=$(file_md5 "$xml_file")
    cat > "$d/mnt/context.sh" <<'EOF'
ETH0_MAC="02:00:00:00:00:11"
ETH0_IP="10.0.0.10"
ETH0_MASK="255.255.255.0"
ETH0_TYPE="wan"
ETH1_MAC="02:00:00:00:00:22"
ETH1_IP="10.201.0.25"
ETH1_MASK="255.255.255.0"
ETH1_TYPE="lan"
EOF
    _t78d_rc=0; run_sandbox || _t78d_rc=$?
    [ "$_t78d_rc" -eq 1 ] && [ "$(file_md5 "$xml_file")" = "$_t78d_md5" ] \
        && [ "$(count_lines "$IFACE_LOG")" -eq 0 ] \
        && grep -q "Duplicate interface role 'lan'" "$LOG" || return 1

    # Empty <descr></descr>, trailing newline in <descr>WAN\n</descr>, and whitespace-padded
    # <ipaddr>/<subnet> must NOT be masked by fast-path and must be normalized in config.xml.
    setup_sandbox t78ws
    add_iface vtnet0 "02:00:00:00:00:11" UP "WAN" "10.0.0.10" "255.255.255.0"
    add_iface vtnet1 "02:00:00:00:00:22" UP "LAN" "10.201.0.25" "255.255.255.0"
    "$REAL_XMLSTARLET" ed -L -d "//interfaces/*" \
        -s "//interfaces" -t elem -n "wan" -v "" \
        -s "//interfaces/wan" -t elem -n "if" -v "vtnet0" \
        -s "//interfaces/wan" -t elem -n "descr" -v "WAN${_t78_nl}" \
        -s "//interfaces/wan" -t elem -n "enable" -v "" \
        -s "//interfaces/wan" -t elem -n "ipaddr" -v " 10.0.0.10 " \
        -s "//interfaces/wan" -t elem -n "subnet" -v " 24 " \
        -s "//interfaces/wan" -t elem -n "spoofmac" -v "02:00:00:00:00:11" \
        -s "//interfaces/wan" -t elem -n "blockpriv" -v "" \
        -s "//interfaces/wan" -t elem -n "blockbogons" -v "" \
        -s "//interfaces" -t elem -n "lan" -v "" \
        -s "//interfaces/lan" -t elem -n "if" -v "vtnet1" \
        -s "//interfaces/lan" -t elem -n "descr" -v "" \
        -s "//interfaces/lan" -t elem -n "enable" -v "" \
        -s "//interfaces/lan" -t elem -n "ipaddr" -v "10.201.0.25" \
        -s "//interfaces/lan" -t elem -n "subnet" -v "24" \
        -s "//interfaces/lan" -t elem -n "spoofmac" -v "02:00:00:00:00:22" \
        "$xml_file" || return 1
    cat > "$d/mnt/context.sh" <<'EOF'
ETH0_MAC="02:00:00:00:00:11"
ETH0_IP="10.0.0.10"
ETH0_MASK="255.255.255.0"
ETH0_TYPE="wan"
ETH1_MAC="02:00:00:00:00:22"
ETH1_IP="10.201.0.25"
ETH1_MASK="255.255.255.0"
ETH1_TYPE="lan"
EOF
    run_sandbox || return 1
    [ "$(xsel 'string-length(//interfaces/wan/descr)' "$xml_file")" = "3" ] \
        && [ "$(xsel '//interfaces/wan/descr' "$xml_file")" = "WAN" ] \
        && [ "$(xsel 'string-length(//interfaces/wan/ipaddr)' "$xml_file")" = "9" ] \
        && [ "$(xsel '//interfaces/wan/ipaddr' "$xml_file")" = "10.0.0.10" ] \
        && [ "$(xsel 'string-length(//interfaces/wan/subnet)' "$xml_file")" = "2" ] \
        && [ "$(xsel 'string-length(//interfaces/lan/descr)' "$xml_file")" = "3" ] \
        && [ "$(xsel '//interfaces/lan/descr' "$xml_file")" = "LAN" ] || return 1

    # Truncated xml sel output (rc=0) in H1a (no newline, and line-count mismatch) must fail closed.
    setup_sandbox t78th1a
    add_iface vtnet0 "02:00:00:00:00:11" UP "WAN" "10.0.0.10" "255.255.255.0"
    add_iface vtnet1 "02:00:00:00:00:22" UP "LAN" "10.201.0.25" "255.255.255.0"
    "$REAL_XMLSTARLET" ed -L -d "//interfaces/*" \
        -s "//interfaces" -t elem -n "wan" -v "" \
        -s "//interfaces/wan" -t elem -n "if" -v "vtnet0" \
        -s "//interfaces/wan" -t elem -n "spoofmac" -v "02:00:00:00:00:11" \
        -s "//interfaces" -t elem -n "lan" -v "" \
        -s "//interfaces/lan" -t elem -n "if" -v "vtnet1" \
        -s "//interfaces/lan" -t elem -n "spoofmac" -v "02:00:00:00:00:22" \
        "$xml_file" || return 1
    _t78a_md5=$(file_md5 "$xml_file")
    cat > "$d/mnt/context.sh" <<'EOF'
ETH0_MAC="02:00:00:00:00:11"
ETH0_IP="10.0.0.10"
ETH0_MASK="255.255.255.0"
ETH0_TYPE="wan"
ETH1_MAC="02:00:00:00:00:22"
ETH1_IP="10.201.0.99"
ETH1_MASK="255.255.255.0"
ETH1_TYPE="lan"
EOF
    _t78a_rc=0
    ( export MOCK_XML_SEL_TRUNC_MATCH="count(//interfaces/*)" MOCK_XML_SEL_TRUNC_OUT="2"; run_sandbox ) || _t78a_rc=$?
    [ "$_t78a_rc" -eq 1 ] && [ "$(file_md5 "$xml_file")" = "$_t78a_md5" ] \
        && [ "$(count_lines "$IFACE_LOG")" -eq 0 ] \
        && grep -q "Failed reading interface roles" "$LOG" || return 1

    : > "$LOG"
    _t78a2_rc=0
    ( export MOCK_XML_SEL_TRUNC_MATCH="count(//interfaces/*)" \
        MOCK_XML_SEL_TRUNC_OUT="2${_t78_nl}wan{FS}vtnet0{FS}02:00:00:00:00:11{FS}END"
        run_sandbox ) || _t78a2_rc=$?
    [ "$_t78a2_rc" -eq 1 ] && [ "$(file_md5 "$xml_file")" = "$_t78a_md5" ] \
        && [ "$(count_lines "$IFACE_LOG")" -eq 0 ] \
        && grep -q "Failed reading interface roles" "$LOG" || return 1

    # Truncated xml sel output ("0", rc=0) in H1b must fail closed and NEVER create a duplicate <lan>.
    setup_sandbox t78th1b
    add_iface vtnet0 "02:00:00:00:00:11" UP "WAN" "10.0.0.10" "255.255.255.0"
    add_iface vtnet1 "02:00:00:00:00:22" UP "LAN" "10.201.0.25" "255.255.255.0"
    "$REAL_XMLSTARLET" ed -L -d "//interfaces/*" \
        -s "//interfaces" -t elem -n "wan" -v "" \
        -s "//interfaces/wan" -t elem -n "if" -v "vtnet0" \
        -s "//interfaces/wan" -t elem -n "descr" -v "WAN" \
        -s "//interfaces/wan" -t elem -n "enable" -v "" \
        -s "//interfaces/wan" -t elem -n "ipaddr" -v "10.0.0.10" \
        -s "//interfaces/wan" -t elem -n "subnet" -v "24" \
        -s "//interfaces/wan" -t elem -n "spoofmac" -v "02:00:00:00:00:11" \
        -s "//interfaces" -t elem -n "lan" -v "" \
        -s "//interfaces/lan" -t elem -n "if" -v "vtnet1" \
        -s "//interfaces/lan" -t elem -n "descr" -v "LAN" \
        -s "//interfaces/lan" -t elem -n "enable" -v "" \
        -s "//interfaces/lan" -t elem -n "ipaddr" -v "10.201.0.25" \
        -s "//interfaces/lan" -t elem -n "subnet" -v "24" \
        -s "//interfaces/lan" -t elem -n "spoofmac" -v "02:00:00:00:00:22" \
        "$xml_file" || return 1
    _t78b_md5=$(file_md5 "$xml_file")
    cat > "$d/mnt/context.sh" <<'EOF'
ETH0_MAC="02:00:00:00:00:11"
ETH0_IP="10.0.0.10"
ETH0_MASK="255.255.255.0"
ETH0_TYPE="wan"
ETH1_MAC="02:00:00:00:00:22"
ETH1_IP="10.201.0.25"
ETH1_MASK="255.255.255.0"
ETH1_TYPE="lan"
EOF
    _t78b_rc=0
    ( export MOCK_XML_SEL_TRUNC_MATCH="count(//interfaces/lan)" MOCK_XML_SEL_TRUNC_OUT="0"; run_sandbox ) || _t78b_rc=$?
    [ "$_t78b_rc" -eq 1 ] && [ "$(xcount '//interfaces/lan' "$xml_file")" -eq 1 ] \
        && [ "$(file_md5 "$xml_file")" = "$_t78b_md5" ] \
        && grep -q "Unexpected XML interface count (err) for lan" "$LOG" || return 1

    # Former delimiter text is ordinary XML text now (internal delimiters are per-load random tokens):
    # unmanaged <opt5><if>vtnet0@PFCTX_F</if></opt5> must stay untouched (not split to "vtnet0" and deleted).
    setup_sandbox t78h1adelim
    add_iface vtnet0 "02:00:00:00:00:11" UP "WAN" "10.0.0.10" "255.255.255.0"
    add_iface vtnet1 "02:00:00:00:00:22" UP "LAN" "10.201.0.25" "255.255.255.0"
    "$REAL_XMLSTARLET" ed -L -d "//interfaces/*" \
        -s "//interfaces" -t elem -n "wan" -v "" \
        -s "//interfaces/wan" -t elem -n "if" -v "vtnet0" \
        -s "//interfaces/wan" -t elem -n "spoofmac" -v "02:00:00:00:00:11" \
        -s "//interfaces" -t elem -n "lan" -v "" \
        -s "//interfaces/lan" -t elem -n "if" -v "vtnet1" \
        -s "//interfaces/lan" -t elem -n "spoofmac" -v "02:00:00:00:00:22" \
        -s "//interfaces" -t elem -n "opt5" -v "" \
        -s "//interfaces/opt5" -t elem -n "if" -v "vtnet0@PFCTX_F" \
        -s "//interfaces/opt5" -t elem -n "descr" -v "Unmanaged Custom" \
        "$xml_file" || return 1
    cat > "$d/mnt/context.sh" <<'EOF'
ETH0_MAC="02:00:00:00:00:11"
ETH0_IP="10.0.0.10"
ETH0_MASK="255.255.255.0"
ETH0_TYPE="wan"
ETH1_MAC="02:00:00:00:00:22"
ETH1_IP="10.201.0.25"
ETH1_MASK="255.255.255.0"
ETH1_TYPE="lan"
EOF
    run_sandbox || return 1
    [ "$(xcount '//interfaces/opt5' "$xml_file")" -eq 1 ] \
        && [ "$(xsel '//interfaces/opt5/if' "$xml_file")" = "vtnet0@PFCTX_F" ] \
        && [ "$(xsel '//interfaces/opt5/descr' "$xml_file")" = "Unmanaged Custom" ] || return 1
    # A role line with extra delimiters (impossible in valid XML, only from a broken xml sel) fails closed.
    : > "$LOG"
    _t78x_md5=$(file_md5 "$xml_file")
    _t78x_rc=0
    ( export MOCK_XML_SEL_TRUNC_MATCH="count(//interfaces/*)" \
        MOCK_XML_SEL_TRUNC_OUT="1${_t78_nl}opt5{FS}vtnet0{FS}{FS}extra{FS}END"
        run_sandbox ) || _t78x_rc=$?
    [ "$_t78x_rc" -eq 1 ] && [ "$(xcount '//interfaces/opt5' "$xml_file")" -eq 1 ] \
        && [ "$(file_md5 "$xml_file")" = "$_t78x_md5" ] \
        && grep -q "Failed reading interface roles" "$LOG" || return 1

    # H1b: former delimiter text ("10.0.0.10@PFCTX_F", "LAN@PFCTX_F@old") is ordinary text now: values differ
    # from the plan and are all rewritten in config.xml (no field shift, no skipped update).
    setup_sandbox t78h1bdelim
    add_iface vtnet0 "02:00:00:00:00:11" UP "WAN" "10.0.0.10" "255.255.255.0"
    add_iface vtnet1 "02:00:00:00:00:22" UP "LAN" "10.201.0.25" "255.255.255.0"
    "$REAL_XMLSTARLET" ed -L -d "//interfaces/*" \
        -s "//interfaces" -t elem -n "wan" -v "" \
        -s "//interfaces/wan" -t elem -n "if" -v "vtnet0" \
        -s "//interfaces/wan" -t elem -n "descr" -v "WAN" \
        -s "//interfaces/wan" -t elem -n "enable" -v "" \
        -s "//interfaces/wan" -t elem -n "ipaddr" -v "10.0.0.10@PFCTX_F" \
        -s "//interfaces/wan" -t elem -n "subnet" -v "24@PFCTX_F" \
        -s "//interfaces/wan" -t elem -n "spoofmac" -v "02:00:00:00:00:11" \
        -s "//interfaces" -t elem -n "lan" -v "" \
        -s "//interfaces/lan" -t elem -n "if" -v "vtnet1" \
        -s "//interfaces/lan" -t elem -n "descr" -v "LAN@PFCTX_F@old" \
        -s "//interfaces/lan" -t elem -n "enable" -v "" \
        -s "//interfaces/lan" -t elem -n "ipaddr" -v "10.201.0.25" \
        -s "//interfaces/lan" -t elem -n "subnet" -v "24" \
        -s "//interfaces/lan" -t elem -n "spoofmac" -v "02:00:00:00:00:22" \
        "$xml_file" || return 1
    cat > "$d/mnt/context.sh" <<'EOF'
ETH0_MAC="02:00:00:00:00:11"
ETH0_IP="10.0.0.10"
ETH0_MASK="255.255.255.0"
ETH0_TYPE="wan"
ETH1_MAC="02:00:00:00:00:22"
ETH1_IP="10.201.0.25"
ETH1_MASK="255.255.255.0"
ETH1_TYPE="lan"
EOF
    run_sandbox || return 1
    [ "$(xsel '//interfaces/wan/ipaddr' "$xml_file")" = "10.0.0.10" ] \
        && [ "$(xsel '//interfaces/wan/subnet' "$xml_file")" = "24" ] \
        && [ "$(xsel '//interfaces/wan/descr' "$xml_file")" = "WAN" ] \
        && [ "$(xsel '//interfaces/lan/descr' "$xml_file")" = "LAN" ] || return 1

    # Extra FS delimiter in mocked H1b output (13 FS instead of 12) must fail closed (err).
    : > "$LOG"
    _t78h1be_md5=$(file_md5 "$xml_file")
    _t78h1be_rc=0
    ( export MOCK_XML_SEL_TRUNC_MATCH="count(//interfaces/lan)" \
        MOCK_XML_SEL_TRUNC_OUT="1{FS}1{FS}1{FS}1{FS}1{FS}1{FS}1{FS}vtnet1{FS}02:00:00:00:00:22{FS}10.201.0.25{FS}24{FS}LAN{FS}extra{FS}END"
        run_sandbox ) || _t78h1be_rc=$?
    [ "$_t78h1be_rc" -eq 1 ] && [ "$(file_md5 "$xml_file")" = "$_t78h1be_md5" ] \
        && grep -q "Unexpected XML interface count (err) for lan" "$LOG"
}

# ---------------------------------------------------------------- 79
# xmlstarlet 1.6.1 with libxml2 2.15 (pfSense CE 2.9.2) prints "&#xFFFD;" for a control character
# in xml sel output: the full run of t01 must still read roles, interfaces, gateway, DNS and pf
# flags through every batched xml sel; without random delimiters ContextOnly stops before changes.
t79() {
    export MOCK_XML_LIBXML215=1 XML_SEL_LOG="$TMPDIR_ROOT/t79.sel.log"
    : > "$XML_SEL_LOG"
    t01 t79 || return 1
    ! grep -q '\[ERROR\]' "$LOG" || return 1
    for _t79_xp in "normalize-space(spoofmac[1])" "count(//interfaces/lan/spoofmac)" \
        "normalize-space(//interfaces/wan/if[1])" "count(//pfsense/gateways)" \
        "count(//interfaces/*)" "count(//gateways/gateway_item[name='WANGW']/disabled)" \
        "count(//system/dnsallowoverride)" "-m //system/dnsserver" "count(//interfaces/wan/blockpriv)"; do
        grep -Fq -- "$_t79_xp" "$XML_SEL_LOG" || { echo "batched read not reached: $_t79_xp" >&2; return 1; }
    done

    # (b) od fails -> no delimiters -> net-state.sh is not loaded, nothing is changed
    unset MOCK_XML_LIBXML215
    setup_sandbox t79b
    add_iface vtnet0 "02:00:00:00:4f:83" UP "" "10.0.0.10" "255.255.255.0"
    echo "add" > "$PID"
    cat > "$d/mnt/context.sh" <<EOF
ETH0_MAC="02:00:00:00:4f:83"
ETH0_IP="198.18.79.131"
ETH0_MASK="255.255.255.0"
EOF
    _t79_md5=$(file_md5 "$xml_file")
    _t79_rc=0; ( export MOCK_OD_FAIL=1; run_sandbox ) || _t79_rc=$?
    [ "$_t79_rc" -ne 0 ] \
        && grep -q 'unable to load modules/net-state.sh' "$LOG" \
        && [ "$(count_lines "$IFACE_LOG")" -eq 0 ] \
        && [ "$(count_lines "$XML_ED_LOG")" -eq 0 ] \
        && [ "$(file_md5 "$xml_file")" = "$_t79_md5" ]
}

# ---------------------------------------------------------------- 80
# Bridges, cold boot without a member NIC: the other roles (LAN first) follow their MAC, the
# member role is kept and is never put on a NIC with another MAC (it keeps its old name while
# no NIC has it, otherwise it gets a free name of the same driver); its bridge stays as it is.
t80_xml() {
    # Args: if of opt1 (member, MAC 0c), if of opt2 (member, MAC 0d), if of lan (MAC 0e).
    cat > "$xml_file" <<EOF2
<?xml version="1.0"?>
<pfsense>
  <system><hostname>pfsense-test</hostname><domain>localdomain</domain></system>
  <interfaces>
    <wan><descr>WAN</descr><enable/><if>vtnet0</if><spoofmac>02:00:00:00:00:11</spoofmac></wan>
    <opt1><descr>OPT1</descr><enable/><if>$1</if><spoofmac>02:00:00:00:00:0c</spoofmac></opt1>
    <opt2><descr>OPT2</descr><enable/><if>$2</if><spoofmac>02:00:00:00:00:0d</spoofmac></opt2>
    <lan><descr>LAN</descr><enable/><if>$3</if><spoofmac>02:00:00:00:00:0e</spoofmac></lan>
    <opt3><descr>BRIDGE0</descr><enable/><if>bridge0</if></opt3>
  </interfaces>
  <bridges><bridged><members>opt1,opt2</members><descr>pfcontext BRIDGE0 #0123abcd</descr><bridgeif>bridge0</bridgeif><enablestp/><proto>rstp</proto><stp>opt1,opt2</stp></bridged></bridges>
</pfsense>
EOF2
}
t80() {
    # The NIC of opt1 (0c, was vtnet1) is gone: FreeBSD renumbered 0d to vtnet1 and 0e to vtnet2.
    for _t80_ctx in declared gone; do
        setup_sandbox "t80$_t80_ctx"
        add_iface vtnet0 "02:00:00:00:00:11" UP "" "" ""
        add_iface vtnet1 "02:00:00:00:00:0d" UP "" "" ""
        add_iface vtnet2 "02:00:00:00:00:0e" UP "" "" ""
        t80_xml vtnet1 vtnet2 vtnet3
        # The context still declares 0c, or no longer does (a removable OPTn of pfcontext).
        if [ "$_t80_ctx" = declared ]; then t40_ctx 11 0c 0d 0e; else t40_ctx 11 0d 0e; fi
        _t80_br=$("$REAL_XMLSTARLET" sel -t -c '/pfsense/bridges' -c '/pfsense/interfaces/opt3' "$xml_file" | tr -d ' \n')
        t38_run || return 1
        # shellcheck disable=SC2015 # the echo only names the failed step before return 1.
        [ "$(t40_roles)" = "wan=vtnet0 opt1=vtnet3 opt2=vtnet1 lan=vtnet2 opt3=bridge0 " ] \
            && [ "$("$REAL_XMLSTARLET" sel -t -c '/pfsense/bridges' -c '/pfsense/interfaces/opt3' "$xml_file" | tr -d ' \n')" = "$_t80_br" ] \
            && [ "$(xsel '//interfaces/opt1/spoofmac' "$xml_file")" = "02:00:00:00:00:0c" ] \
            && grep -q '\[iface-remap\] \[RES:CHANGED\].*lan:vtnet3->vtnet2' "$LOG" \
            && grep -q '\[WARN\].*opt1.*02:00:00:00:00:0c' "$LOG" || { echo "park: $_t80_ctx"; return 1; }
        # (xml ed indents the file: the bridge is compared without white space.)
        # Repeated boot: nothing more to change.
        xml_md5=$(file_md5 "$xml_file")
        t38_run && [ "$(file_md5 "$xml_file")" = "$xml_md5" ] || { echo "repeat: $_t80_ctx"; return 1; }
    done
    # The member NIC was the last one: no NIC took its name, so it is kept; LAN is still fixed.
    setup_sandbox t80b
    add_iface vtnet0 "02:00:00:00:00:11" UP "" "" ""
    add_iface vtnet1 "02:00:00:00:00:0d" UP "" "" ""
    add_iface vtnet2 "02:00:00:00:00:0e" UP "" "" ""
    t80_xml vtnet5 vtnet1 vtnet9
    t40_ctx 11 0c 0d 0e
    t38_run || return 1
    [ "$(t40_roles)" = "wan=vtnet0 opt1=vtnet5 opt2=vtnet1 lan=vtnet2 opt3=bridge0 " ] || { echo "keep"; return 1; }
    # A member whose NIC is present follows its MAC like any role.
    setup_sandbox t80c
    add_iface vtnet0 "02:00:00:00:00:11" UP "" "" ""
    add_iface vtnet1 "02:00:00:00:00:0c" UP "" "" ""
    add_iface vtnet2 "02:00:00:00:00:0d" UP "" "" ""
    add_iface vtnet3 "02:00:00:00:00:0e" UP "" "" ""
    t80_xml vtnet2 vtnet3 vtnet1
    t40_ctx 11 0c 0d 0e
    t38_run || return 1
    [ "$(t40_roles)" = "wan=vtnet0 opt1=vtnet1 opt2=vtnet2 lan=vtnet3 opt3=bridge0 " ] || { echo "present"; return 1; }
}

# ---------------------------------------------------------------- 81
# A member of a hand-made bridge without spoofmac (its MAC is unknown) does not cancel a proven
# move of LAN: when that move takes its device name, the member gets a free name of the same
# driver (never another NIC), with a warning; no NIC is ever assigned to two roles. Without a
# free name the whole repair is refused. A member whose name nobody takes is left as it is.
t81_xml() {
    # Args: if of opt1 (member without spoofmac), if of lan (MAC 0e).
    cat > "$xml_file" <<EOF2
<?xml version="1.0"?>
<pfsense>
  <system><hostname>pfsense-test</hostname><domain>localdomain</domain></system>
  <interfaces>
    <wan><descr>WAN</descr><enable/><if>vtnet0</if><spoofmac>02:00:00:00:00:11</spoofmac></wan>
    <opt1><descr>DMZ1</descr><enable/><if>$1</if></opt1>
    <opt2><descr>DMZ2</descr><enable/><if>vtnet1</if><spoofmac>02:00:00:00:00:0d</spoofmac></opt2>
    <lan><descr>LAN</descr><enable/><if>$2</if><spoofmac>02:00:00:00:00:0e</spoofmac></lan>
    <opt3><descr>MYBR</descr><enable/><if>bridge0</if></opt3>
  </interfaces>
  <bridges><bridged><members>opt1,opt2</members><descr>my bridge</descr><bridgeif>bridge0</bridgeif></bridged></bridges>
</pfsense>
EOF2
}
# No physical device name is used by two roles. Returns: 0 if unique.
t81_unique() {
    [ -z "$("$REAL_XMLSTARLET" sel -t -m '/pfsense/interfaces/*[not(starts-with(if,"bridge"))]' -v if -n "$xml_file" | awk 'NF && seen[$0]++')" ]
}
t81() {
    setup_sandbox t81
    add_iface vtnet0 "02:00:00:00:00:11" UP "" "" ""
    add_iface vtnet1 "02:00:00:00:00:0d" UP "" "" ""
    add_iface vtnet2 "02:00:00:00:00:0e" UP "" "" ""
    t81_xml vtnet2 vtnet3
    t40_ctx 11 0d 0e
    t38_run || return 1
    # shellcheck disable=SC2015 # the echo only names the failed step before return 1.
    [ "$(t40_roles)" = "wan=vtnet0 opt1=vtnet3 opt2=vtnet1 lan=vtnet2 opt3=bridge0 " ] && t81_unique \
        && grep -q '\[WARN\].*opt1.*no spoofmac.*vtnet2.*vtnet3' "$LOG" \
        && grep -q 'lan:vtnet3->vtnet2' "$LOG" || { echo "moved"; return 1; }
    # Nobody takes its name: it stays, LAN still moves.
    setup_sandbox t81k
    add_iface vtnet0 "02:00:00:00:00:11" UP "" "" ""
    add_iface vtnet1 "02:00:00:00:00:0d" UP "" "" ""
    add_iface vtnet2 "02:00:00:00:00:0e" UP "" "" ""
    t81_xml vtnet7 vtnet5
    t40_ctx 11 0d 0e
    t38_run || return 1
    # shellcheck disable=SC2015 # the echo only names the failed step before return 1.
    [ "$(t40_roles)" = "wan=vtnet0 opt1=vtnet7 opt2=vtnet1 lan=vtnet2 opt3=bridge0 " ] && t81_unique \
        && grep -q '\[WARN\].*opt1.*no spoofmac.*left on vtnet7' "$LOG" || { echo "kept"; return 1; }
    # No free name of the driver (vtnet0..vtnet63 all exist): the whole repair is refused.
    setup_sandbox t81n
    add_iface vtnet0 "02:00:00:00:00:11" UP "" "" ""
    add_iface vtnet1 "02:00:00:00:00:0d" UP "" "" ""
    add_iface vtnet2 "02:00:00:00:00:0e" UP "" "" ""
    _t81_k=3
    while [ "$_t81_k" -le 63 ]; do
        add_iface "vtnet$_t81_k" "$(printf '02:00:00:00:01:%02x' "$_t81_k")" UP "" "" ""
        _t81_k=$((_t81_k + 1))
    done
    t81_xml vtnet2 vtnet3
    t40_ctx 11 0d 0e
    # shellcheck disable=SC2015 # the echo only names the failed step before return 1.
    t39_unchanged && grep -q '\[RES:SKIPPED\].*no free device name.*opt1' "$LOG" || { echo "nofree"; return 1; }
}

run_case 1  "Полная идемпотентность повторного неизменённого контекста" t01
run_case 2  "Идемпотентность с WebGUI-форматированием и дополнительными тегами XML" t02
run_case 3  "Неизменный контекст при наличии net.pid без пересборки и рестарта" t03
run_case 4  "Совместное присутствие ETHx и ETHERNETx без дублирования ролей" t04
run_case 5  "Дублирование MAC в контексте и сохранение виртуального VLAN" t05
run_case 6  "Драйверонезависимое сопоставление MAC и смена имени NIC без net.pid" t06
run_case 7  "Смена IP и маски без net.pid при неизменном description" t07
run_case 8  "Смена роли и обмен ролей wan<->lan без net.pid" t08
run_case 9  "Обнаружение расхождения runtime и XML независимо от net.pid" t09
run_case 10 "Восстановление согласованности после SIGKILL при отсутствии net.pid" t10
run_case 11 "Исправление только description без перезапуска служб (context.tar 15:00:54)" t11
run_case 12 "Сохранение сторонних интерфейсов, VLAN, DHCP, VIP и extra-тегов" t12
run_case 13 "Отсутствие ETH*/ETHERNET* при наличии net.pid не удаляет WAN/LAN" t13
run_case 14 "Удаление отключённого управляемого NIC без затирания сторонних интерфейсов" t14
run_case 15 "Идемпотентность PFCTL=NO/YES и pfctlcontext.pid" t15
run_case 16 "Совместные RC_RELOAD_ALL=YES и RC_RELOAD_IFACE=YES без двойного restartallwan" t16
run_case 17 "Идемпотентность addsshkey.sh без лишних временных файлов" t17
run_case 18 "Граничные случаи DNS (1 DNS, ETHERNET0_DNS, отсутствие тегов в XML)" t18
run_case 19 "Отклонение невалидного IP/непрерывной маски до вызовов ifconfig/route" t19
run_case 20 "Приоритет ETHx_GATEWAY над ETHERNETx_GATEWAY при определении шлюза" t20
run_case 21 "D-01: fail-closed при сбое или пустом списке ifconfig -l без удаления WAN/LAN" t21
run_case 22 "D-01: сохранение WAN/LAN при пустом TYPE и fail-closed при сбое ifconfig <iface>" t22
run_case 23 "D-12: отказ при симлинках CONTEXT_FILE и AUTHORIZED_KEYS_FILE" t23
run_case 24 "D-07: SSH после UNCHANGED не наследует primary-sync intent" t24
run_case 25 "D-07: SIGKILL после SSH XML commit сохраняет cache intent" t25
run_case 26 "D-07: cron completes an interrupted SSH authorized_keys write" t26
run_case 27 "D-07: восстановление SSH сохраняет более новое удаление ключа" t27
run_case 28 "ND-02: два ключа переживают смену пароля и повторный запуск после перезагрузки" t28
run_case 29 "A1: синхронизация интерфейсов не меняет чужие <enable>/<descr>" t29
run_case 30 "A3: явный optN зарезервирован от интерфейса без TYPE" t30
run_case 31 "A2: нераспознанный TYPE даёт предупреждение и свободный optN" t31
run_case 32 "A4: назначения на виртуальных интерфейсах не удаляются по spoofmac" t32
run_case 33 "A5: дубль роли отклоняет запуск до изменений" t33
run_case 34 "Сторонняя роль opt08 не ломает нумерацию OPT" t34
run_case 35 "A7: аварийный лог без lock.sh показывает установленную версию" t35
run_case 36 "OPT закреплён за MAC: удаление оставляет пропуск, новая карта занимает его" t36
run_case 37 "OPT не сдвигается новой картой и переименованием устройства" t37
run_case 38 "1.6: имена устройств в config.xml исправляются по аппаратному MAC до загрузки" t38
run_case 39 "1.6: при неоднозначности config.xml не меняется и загрузка не прерывается" t39
run_case 40 "1.6: роли карт, удалённых при выключенной ВМ, убираются до загрузки" t40
run_case 41 "1.6: без подтверждения удаления карты и для чужих ролей ничего не удаляется" t41
run_case 42 "Во время загрузки pfSense запуски по событиям только ставятся в очередь" t42
run_case 43 "Пересекающиеся подсети интерфейсов отмечаются предупреждением" t43
run_case 44 "SSH_ENABLE включает и выключает SSH штатными средствами pfSense" t44
run_case 45 "Одноразовое отключение стандартного DHCP LAN после установки" t45
run_case 46 "Сертификат веб-интерфейса, запомненный при установке, заменяется один раз при следующей загрузке" t46
run_case 47 "SSH-ключи хоста, имевшиеся при установке, заменяются один раз при следующей загрузке" t47
run_case 48 "WAN_IF=ETH0 и LAN_IF=ETH1: роли по ETHx_MAC и идемпотентный повтор" t48
run_case 49 "Произвольные WAN_IF/LAN_IF и обмен ролей без потери и дублей" t49
run_case 50 "Границы WAN_IF: ETH50 принят, ETH51 игнорируется, верный LAN_IF применяется" t50
run_case 51 "Некорректные значения WAN_IF/LAN_IF (часть 1/3) строго отклоняются как переменная" t51
run_case 103 "Некорректные значения WAN_IF/LAN_IF (часть 2/3) строго отклоняются как переменная" t103
run_case 104 "Некорректные значения WAN_IF/LAN_IF (часть 3/3) строго отклоняются, верная пара применяется" t104
run_case 52 "WAN_IF/LAN_IF: нет MAC и дубль MAC игнорируются, одна карта на две роли и нет карты останавливают запуск" t52
run_case 53 "TYPE, противоречащий WAN_IF, игнорируется; без WAN_IF/LAN_IF TYPE работает как раньше" t53
run_case 54 "Смена Realtek<->VirtIO и порядка карт сохраняет роли по MAC" t54
run_case 55 "Добавление и удаление адаптера не сдвигает WAN/LAN" t55
run_case 56 "Сопоставление по hwaddr при применённом spoofmac" t56
run_case 57 "Роль на карту без IP/MASK переносится только при привязке в config.xml" t57
run_case 58 "Роль, занятая неуправляемой записью, не перехватывается WAN_IF" t58
run_case 59 "DNS карты из WAN_IF идёт первым" t59
run_case 60 "Статика: без eval, 51 индекс, WAN_IF/LAN_IF сбрасываются при rerun" t60
run_case 61 "TYPE, перекрытый WAN_IF/LAN_IF, не отнимает роль у старой карты" t61
run_case 62 "OPT карты, ушедшей в wan/lan по WAN_IF, не бронируется: вытесненная получает opt1" t62
run_case 63 "Классы ошибок WAN_IF/LAN_IF, формат MAC и запасной ETHERNETx_MAC" t63
run_case 64 "Шлюз берётся с нового WAN после переназначения WAN_IF" t64
run_case 65 "0.5.02: ранний режим по образу без адресов пишет роли, адреса, WANGW, DNS и имя хоста только в XML" t65
run_case 66 "0.5.02: после раннего XML штатный запуск не меняет сеть и делает остальное" t66
run_case 67 "0.5.02: неверный контекст и отсутствие носителя не меняют ничего и не ставят события" t67
run_case 68 "0.5.02: ранний режим задаётся только аргументом, context.sh его не переключает" t68
run_case 69 "0.5.02: клон образа со статическим WAN другой подсети получает адрес и шлюз только в XML, маршрут не затрагивается" t69
run_case 70 "0.5.02: ранний режим пропускает неудачный или чужой mount и отложенное применение" t70
run_case 71 "0.5.02: шлюз вне подсети WAN и удаление роли отклоняются до записи" t71
run_case 72 "0.5.02: унаследованный выключенный или внешний по подсети шлюз WAN останавливает ранний режим" t72
run_case 73 "0.5.03: ранний режим игнорирует неверный WAN_IF и записывает верный LAN_IF" t73
run_case 74 "0.5.03: верная переменная не вытесняет роль с игнорируемой переменной: конфликт отклоняется, без конфликта применяется" t74
run_case 75 "0.5.03: две роли на одной NIC (в том числе через TYPE без адреса) отклоняются до живых шагов" t75
run_case 76 "Список служебных переменных ContextOnly: один readonly-список для сохранения и восстановления; IFS и подмена списка в context.sh не ломают защиту" t76
run_case 77 "Повторный запуск сбрасывает ETHx_*/ETHERNETx_* и WAN_IF/LAN_IF/WAN_GATEWAY, чужие имена не трогает" t77
run_case 78 "O2 (H1): пакетное обновление NIC с дублями тегов, спецсимволами descr, сохранением VLAN и отказом на дубле ролей" t78
run_case 79 "libxml2 2.15: управляющий символ в выводе xml sel заменён на &#xFFFD;, все пакетные чтения работают; без случайных разделителей отказ до изменений" t79
run_case 80 "Мосты: холодная загрузка без карты участника - LAN и прочие роли по MAC, роль участника не занимает чужую карту" t80
run_case 81 "Мосты: ручной участник без spoofmac остаётся как есть и не отменяет перенос LAN" t81

# ---------------------------------------------------------------- 82-84: own VIP on a removed optN (stage 10)
t82_xml() {
    cat > "$xml_file" <<EOF
<?xml version="1.0"?>
<pfsense>
  <system><hostname>pfsense-test</hostname><domain>localdomain</domain></system>
  <interfaces>
    <wan><descr>WAN</descr><enable/><if>vtnet0</if><spoofmac>02:00:00:00:00:11</spoofmac></wan>
    <lan><descr>LAN</descr><enable/><if>vtnet1</if><spoofmac>02:00:00:00:00:22</spoofmac></lan>
    <opt2><descr>OPT2</descr><enable/><if>re2</if><spoofmac>02:00:00:00:00:15</spoofmac></opt2>
  </interfaces>
  ${1:-}
</pfsense>
EOF
}

t82_own_vip() {
    cat <<'EOF'
  <virtualip>
    <vip>
      <mode>ipalias</mode>
      <interface>opt2</interface>
      <uniqid>abcdef0123456</uniqid>
      <descr>pfcontext ETH3_ALIAS0 #0123abcd</descr>
      <type>single</type>
      <subnet>192.0.2.10</subnet>
      <subnet_bits>24</subnet_bits>
    </vip>
  </virtualip>
EOF
}

t82_foreign_vip() {
    cat <<'EOF'
  <virtualip>
    <vip>
      <mode>carp</mode>
      <interface>opt2</interface>
      <uniqid>abcdef0123456</uniqid>
      <descr>pfcontext ETH3_ALIAS0 #0123abcd</descr>
      <type>single</type>
      <subnet>192.0.2.10</subnet>
      <subnet_bits>24</subnet_bits>
    </vip>
  </virtualip>
EOF
}

t82_nics() {
    setup_sandbox "$1"
    add_iface vtnet0 "02:00:00:00:00:11" UP "" "" ""
    add_iface vtnet1 "02:00:00:00:00:22" UP "" "" ""
    t40_ctx 11 22
}

# A vanished optN with an own VIP is kept and the skip is logged.
t82() {
    t82_nics t82 || return 1
    t82_xml "$(t82_own_vip)"
    _before=$(file_md5 "$xml_file")
    t38_run || return 1
    [ "$(file_md5 "$xml_file")" = "$_before" ] \
        && [ "$(xcount '//interfaces/opt2' "$xml_file")" -eq 1 ] \
        && [ "$(xcount '//virtualip/vip' "$xml_file")" -eq 1 ] \
        && grep -q '\[WARN\].*\[iface-remap\].*own VIP.*opt2.*not removed' "$LOG"
}

# A foreign VIP and no VIP keep the previous removal behaviour.
t83() {
    t82_nics t83f || return 1
    t82_xml "$(t82_foreign_vip)"
    t38_run || return 1
    [ "$(xcount '//interfaces/opt2' "$xml_file")" -eq 0 ] \
        && [ "$(xcount '//virtualip/vip' "$xml_file")" -eq 1 ] \
        && grep -q 'removed opt2' "$LOG" || return 1
    t82_nics t83n || return 1
    t82_xml ""
    t38_run || return 1
    [ "$(xcount '//interfaces/opt2' "$xml_file")" -eq 0 ] \
        && grep -q 'removed opt2' "$LOG"
}

# An unreadable own VIP list (rc=1 or missing function) removes no role.
t84() {
    t82_nics t84rc || return 1
    t82_xml "$(t82_own_vip)"
    printf 'pfctx_own_vips() { return 1; }\n' >> "$d/modules/lock.sh"
    t38_run || return 1
    [ "$(xcount '//interfaces/opt2' "$xml_file")" -eq 1 ] \
        && grep -q '\[WARN\].*\[iface-remap\].*cannot read own VIPs.*opt2.*not removed' "$LOG" || return 1
    t82_nics t84missing || return 1
    t82_xml "$(t82_own_vip)"
    printf 'unset -f pfctx_own_vips 2>/dev/null || true\n' >> "$d/modules/lock.sh"
    t38_run || return 1
    [ "$(xcount '//interfaces/opt2' "$xml_file")" -eq 1 ] \
        && grep -q '\[WARN\].*\[iface-remap\].*cannot read own VIPs.*opt2.*not removed' "$LOG"
}

run_case 82 "VIP: optN со своим VIP не удаляется при пропаже NIC, пропуск пишется в журнал" t82
run_case 83 "VIP: чужой VIP и отсутствие VIP не меняют прежнее удаление optN" t83
run_case 84 "VIP: ошибка чтения своих VIP не удаляет роли" t84

# ---------------------------------------------------------------- 85-89: parked own-VIP roles (r2)
t85_custom() {
    cat > "$xml_file" <<EOF
<?xml version="1.0"?>
<pfsense>
  <system><hostname>pfsense-test</hostname><domain>localdomain</domain></system>
  <interfaces>
$1
  </interfaces>
  ${2:-}
</pfsense>
EOF
}

t85_vip_on() {
    cat <<EOF
  <virtualip>
    <vip>
      <mode>ipalias</mode>
      <interface>${1:-opt2}</interface>
      <uniqid>abcdef0123456</uniqid>
      <descr>pfcontext ETH3_ALIAS0 #0123abcd</descr>
      <type>single</type>
      <subnet>192.0.2.10</subnet>
      <subnet_bits>24</subnet_bits>
    </vip>
  </virtualip>
EOF
}

# (a) own VIP role (opt1, old vtnet1) parked; opt2 follows its MAC from vtnet2 to vtnet1.
t85() {
    setup_sandbox t85
    add_iface vtnet0 "02:00:00:00:00:11" UP "" "" ""
    add_iface vtnet1 "02:00:00:00:00:13" UP "" "" ""
    t40_ctx 11 13
    t85_custom '    <wan><descr>WAN</descr><enable/><if>vtnet0</if><spoofmac>02:00:00:00:00:11</spoofmac></wan>
    <opt1><descr>OPT1</descr><enable/><if>vtnet1</if><spoofmac>02:00:00:00:00:12</spoofmac></opt1>
    <opt2><descr>OPT2</descr><enable/><if>vtnet2</if><spoofmac>02:00:00:00:00:13</spoofmac></opt2>' "$(t85_vip_on opt1)"
    t38_run || return 1
    [ "$(t40_roles)" = "wan=vtnet0 opt1=vtnet2 opt2=vtnet1 " ] \
        && [ "$(xcount '//virtualip/vip' "$xml_file")" -eq 1 ] \
        && grep -q '\[WARN\].*\[iface-remap\].*own VIP.*opt1.*vtnet2' "$LOG"
}

# (b) own VIP role (opt1, old vtnet1) parked; LAN takes vtnet1, opt2 follows to vtnet2, opt1 to vtnet3.
t86() {
    setup_sandbox t86
    add_iface vtnet0 "02:00:00:00:00:11" UP "" "" ""
    add_iface vtnet1 "02:00:00:00:00:22" UP "" "" ""
    add_iface vtnet2 "02:00:00:00:00:13" UP "" "" ""
    t40_ctx 11 22 13
    t85_custom '    <wan><descr>WAN</descr><enable/><if>vtnet0</if><spoofmac>02:00:00:00:00:11</spoofmac></wan>
    <opt1><descr>OPT1</descr><enable/><if>vtnet1</if><spoofmac>02:00:00:00:00:12</spoofmac></opt1>
    <lan><descr>LAN</descr><enable/><if>vtnet2</if><spoofmac>02:00:00:00:00:22</spoofmac></lan>
    <opt2><descr>OPT2</descr><enable/><if>vtnet3</if><spoofmac>02:00:00:00:00:13</spoofmac></opt2>' "$(t85_vip_on opt1)"
    t38_run || return 1
    [ "$(t40_roles)" = "wan=vtnet0 opt1=vtnet3 lan=vtnet1 opt2=vtnet2 " ] \
        && [ "$(xcount '//virtualip/vip' "$xml_file")" -eq 1 ] \
        && grep -q '\[WARN\].*\[iface-remap\].*own VIP.*opt1.*vtnet3' "$LOG"
}

# (c) old device name is used by a NIC without a role: own VIP role moves to a free name.
t87() {
    setup_sandbox t87
    add_iface vtnet0 "02:00:00:00:00:11" UP "" "" ""
    add_iface vtnet1 "02:00:00:00:00:99" UP "" "" ""
    t40_ctx 11 99
    t85_custom '    <wan><descr>WAN</descr><enable/><if>vtnet0</if><spoofmac>02:00:00:00:00:11</spoofmac></wan>
    <opt1><descr>OPT1</descr><enable/><if>vtnet1</if><spoofmac>02:00:00:00:00:12</spoofmac></opt1>' "$(t85_vip_on opt1)"
    t38_run || return 1
    [ "$(t40_roles)" = "wan=vtnet0 opt1=vtnet2 " ] \
        && [ "$(xcount '//virtualip/vip' "$xml_file")" -eq 1 ] \
        && grep -q '\[WARN\].*\[iface-remap\].*own VIP.*opt1.*vtnet2' "$LOG"
}

# No VIP: pfctx_own_vips is never called, so a broken/missing function does not block optN removal.
t88() {
    t82_nics t88 || return 1
    t82_xml ""
    printf 'unset -f pfctx_own_vips 2>/dev/null || true\n' >> "$d/modules/lock.sh"
    t38_run || return 1
    [ "$(xcount '//interfaces/opt2' "$xml_file")" -eq 0 ] \
        && grep -q 'removed opt2' "$LOG" \
        && ! grep -q 'cannot read own VIPs' "$LOG"
}

# VIP present + own VIP read error: the role is parked, other roles are repaired.
t89() {
    setup_sandbox t89
    add_iface vtnet0 "02:00:00:00:00:11" UP "" "" ""
    add_iface vtnet1 "02:00:00:00:00:13" UP "" "" ""
    t40_ctx 11 13
    t85_custom '    <wan><descr>WAN</descr><enable/><if>vtnet0</if><spoofmac>02:00:00:00:00:11</spoofmac></wan>
    <opt1><descr>OPT1</descr><enable/><if>vtnet1</if><spoofmac>02:00:00:00:00:12</spoofmac></opt1>
    <opt2><descr>OPT2</descr><enable/><if>vtnet2</if><spoofmac>02:00:00:00:00:13</spoofmac></opt2>' "$(t85_vip_on opt1)"
    printf 'pfctx_own_vips() { return 1; }\n' >> "$d/modules/lock.sh"
    t38_run || return 1
    [ "$(t40_roles)" = "wan=vtnet0 opt1=vtnet2 opt2=vtnet1 " ] \
        && [ "$(xcount '//virtualip/vip' "$xml_file")" -eq 1 ] \
        && grep -q '\[WARN\].*\[iface-remap\].*cannot read own VIPs.*opt1.*vtnet2' "$LOG"
}

run_case 85 "VIP: opt1 со своим VIP пропал, opt2 vtnet2->vtnet1; opt1 паркуется на свободное имя" t85
run_case 86 "VIP: тот же сдвиг с LAN; LAN занимает vtnet1, opt2 vtnet2, opt1 vtnet3" t86
run_case 87 "VIP: старое имя opt1 занято NIC без роли; opt1 паркуется на свободное имя" t87
run_case 88 "VIP: без VIP и без pfctx_own_vips optN удаляется как раньше" t88
run_case 89 "VIP: есть VIP и ошибка чтения; opt1 паркуется, opt2 чинится" t89

# ---- 0.8.2 (issue #4): orphaned physical roles on clone with different NIC model ----
# Helper: write XML with roles whose devices are missing and spoofmac is empty (as after golden-image --all).
t90_xml() {
    cat > "$xml_file" <<EOF
<?xml version="1.0"?>
<pfsense>
  <system><hostname>pfsense-test</hostname><domain>localdomain</domain></system>
  <interfaces>
$1
  </interfaces>
  <gateways/>
</pfsense>
EOF
}
t90_ctx() {
    printf '%s\n' "$1" > "$d/mnt/context.sh"
}

# t90: Realtek (re0) -> VirtIO (vtnet0) and back (vtnet0 -> re0) with WAN_IF / LAN_IF / TYPE in --early and normal run.
t90() {
    # (a) re0 -> vtnet0 with WAN_IF=ETH0: --early then normal run (idempotent), preserving blockpriv/blockbogons/enable.
    setup_sandbox t90a
    add_iface vtnet0 "02:00:aa:bb:cc:01" UP "" "" ""
    t90_xml '    <wan><descr>WAN</descr><enable/><if>re0</if><blockpriv/><blockbogons/></wan>'
    t90_ctx 'NETWORK="YES"
WAN_IF="ETH0"
ETH0_MAC="02:00:aa:bb:cc:01"
ETH0_IP="198.51.100.10"
ETH0_MASK="255.255.255.0"
ETH0_GATEWAY="198.51.100.1"'
    run_early || return 1
    [ "$(xsel '//interfaces/wan/if' "$xml_file")" = "vtnet0" ] || return 1
    [ "$(xsel '//interfaces/wan/ipaddr' "$xml_file")" = "198.51.100.10" ] || return 1
    [ "$(xsel '//interfaces/wan/spoofmac' "$xml_file")" = "02:00:aa:bb:cc:01" ] || return 1
    [ "$(xcount '//interfaces/wan/blockpriv' "$xml_file")" -eq 1 ] || return 1
    [ "$(xcount '//interfaces/wan/blockbogons' "$xml_file")" -eq 1 ] || return 1
    [ "$(xcount '//interfaces/wan/enable' "$xml_file")" -eq 1 ] || return 1
    _h1=$(file_md5 "$xml_file")
    run_sandbox || return 1
    [ "$(file_md5 "$xml_file")" = "$_h1" ] || return 1

    # (b) Reverse: vtnet0 -> re0 with ETH0_TYPE=wan, plus LAN_IF=ETH1 moving orphaned lan (vtnet1 -> re1).
    setup_sandbox t90b
    add_iface re0 "02:00:aa:bb:cc:02" UP "" "" ""
    add_iface re1 "02:00:aa:bb:cc:03" UP "" "" ""
    t90_xml '    <wan><descr>WAN</descr><enable/><if>vtnet0</if><blockpriv/></wan>
    <lan><descr>LAN</descr><enable/><if>vtnet1</if></lan>'
    t90_ctx 'NETWORK="YES"
ETH0_MAC="02:00:aa:bb:cc:02"
ETH0_TYPE="wan"
ETH0_IP="198.51.100.20"
ETH0_MASK="255.255.255.0"
LAN_IF="ETH1"
ETH1_MAC="02:00:aa:bb:cc:03"
ETH1_IP="10.20.30.1"
ETH1_MASK="255.255.255.0"'
    run_early || return 1
    [ "$(xsel '//interfaces/wan/if' "$xml_file")" = "re0" ] || return 1
    [ "$(xsel '//interfaces/lan/if' "$xml_file")" = "re1" ] || return 1
    [ "$(xcount '//interfaces/wan/blockpriv' "$xml_file")" -eq 1 ] || return 1
    _h2=$(file_md5 "$xml_file")
    run_sandbox || return 1
    [ "$(file_md5 "$xml_file")" = "$_h2" ]
}

# t91: Without WAN_IF/LAN_IF/TYPE: auto-adopt ONLY on prepared image (manifest present, firstboot absent) with 1 orphaned role and 1 free NIC.
t91() {
    # (a) Prepared image (manifest exists, no firstboot): 1 orphaned wan (re0) + 1 free vtnet0 -> moves in --early, idempotent on normal run.
    setup_sandbox t91a
    rm -f "$d/firstboot"
    printf 'version=0.8.1\n' > "$d/golden-image.manifest"
    add_iface vtnet0 "02:00:aa:bb:cc:11" UP "" "" ""
    t90_xml '    <wan><descr>WAN</descr><enable/><if>re0</if><blockpriv/></wan>'
    t90_ctx 'NETWORK="YES"
ETH0_MAC="02:00:aa:bb:cc:11"
ETH0_IP="198.51.100.30"
ETH0_MASK="255.255.255.0"'
    run_early || return 1
    [ "$(xsel '//interfaces/wan/if' "$xml_file")" = "vtnet0" ] || return 1
    [ "$(xsel '//interfaces/wan/ipaddr' "$xml_file")" = "198.51.100.30" ] || return 1
    [ "$(xcount '//interfaces/wan/blockpriv' "$xml_file")" -eq 1 ] || return 1
    _h1=$(file_md5 "$xml_file")
    run_sandbox || return 1
    [ "$(file_md5 "$xml_file")" = "$_h1" ] || return 1

    # (b) Ordinary VM (no manifest) with missing re0 and no WAN_IF/TYPE: wan stays on re0 with WARN naming role, device, WAN_IF/LAN_IF.
    setup_sandbox t91b
    rm -f "$d/firstboot" "$d/golden-image.manifest"
    add_iface vtnet0 "02:00:aa:bb:cc:12" UP "" "" ""
    t90_xml '    <wan><descr>WAN</descr><enable/><if>re0</if></wan>'
    t90_ctx 'NETWORK="YES"
ETH0_MAC="02:00:aa:bb:cc:12"
ETH0_IP="198.51.100.31"
ETH0_MASK="255.255.255.0"'
    run_sandbox || return 1
    [ "$(xsel '//interfaces/wan/if' "$xml_file")" = "re0" ] || return 1
    grep -q '\[WARN\].*wan.*re0.*WAN_IF' "$LOG" || return 1

    # (c) Manifest exists BUT firstboot already exists: NOT a first-boot clone -> wan stays on re0 with WARN.
    setup_sandbox t91c
    : > "$d/firstboot"
    printf 'version=0.8.1\n' > "$d/golden-image.manifest"
    add_iface vtnet0 "02:00:aa:bb:cc:13" UP "" "" ""
    t90_xml '    <wan><descr>WAN</descr><enable/><if>re0</if></wan>'
    t90_ctx 'NETWORK="YES"
ETH0_MAC="02:00:aa:bb:cc:13"
ETH0_IP="198.51.100.32"
ETH0_MASK="255.255.255.0"'
    run_sandbox || return 1
    [ "$(xsel '//interfaces/wan/if' "$xml_file")" = "re0" ] || return 1
    grep -q '\[WARN\].*wan.*re0.*WAN_IF' "$LOG"
}

# t92: Two-role template (wan=re0, lan=re1) on 1-NIC clone (vtnet0).
t92() {
    # (a) Explicit WAN_IF=ETH0: wan moves to vtnet0 in --early and normal run; orphaned lan stays on re1 with WARN (does not block wan).
    setup_sandbox t92a
    rm -f "$d/firstboot"
    printf 'version=0.8.1\n' > "$d/golden-image.manifest"
    add_iface vtnet0 "02:00:aa:bb:cc:21" UP "" "" ""
    t90_xml '    <wan><descr>WAN</descr><enable/><if>re0</if></wan>
    <lan><descr>LAN</descr><enable/><if>re1</if></lan>'
    t90_ctx 'NETWORK="YES"
WAN_IF="ETH0"
ETH0_MAC="02:00:aa:bb:cc:21"
ETH0_IP="198.51.100.40"
ETH0_MASK="255.255.255.0"'
    run_early || return 1
    [ "$(xsel '//interfaces/wan/if' "$xml_file")" = "vtnet0" ] || return 1
    [ "$(xsel '//interfaces/lan/if' "$xml_file")" = "re1" ] || return 1
    grep -q '\[WARN\].*lan.*re1.*WAN_IF' "$LOG" || return 1
    _h1=$(file_md5 "$xml_file")
    run_sandbox || return 1
    [ "$(file_md5 "$xml_file")" = "$_h1" ] || return 1

    # (b) Prepared image WITHOUT WAN_IF/LAN_IF/TYPE: 2 orphaned roles != 1 -> neither moves, both warn.
    setup_sandbox t92b
    rm -f "$d/firstboot"
    printf 'version=0.8.1\n' > "$d/golden-image.manifest"
    add_iface vtnet0 "02:00:aa:bb:cc:22" UP "" "" ""
    t90_xml '    <wan><descr>WAN</descr><enable/><if>re0</if></wan>
    <lan><descr>LAN</descr><enable/><if>re1</if></lan>'
    t90_ctx 'NETWORK="YES"
ETH0_MAC="02:00:aa:bb:cc:22"
ETH0_IP="198.51.100.41"
ETH0_MASK="255.255.255.0"'
    run_sandbox || return 1
    [ "$(xsel '//interfaces/wan/if' "$xml_file")" = "re0" ] || return 1
    [ "$(xsel '//interfaces/lan/if' "$xml_file")" = "re1" ] || return 1
    grep -q '\[WARN\].*wan.*re0.*WAN_IF' "$LOG" \
        && grep -q '\[WARN\].*lan.*re1.*WAN_IF' "$LOG"
}

# t93: VLAN on missing parent (re0.100) stays unmanaged (refused by WAN_IF, not auto-adopted on prepared image).
t93() {
    # (a) WAN_IF=ETH0 refused with wan_if_role_unmanaged.
    setup_sandbox t93a
    rm -f "$d/firstboot"
    printf 'version=0.8.1\n' > "$d/golden-image.manifest"
    add_iface vtnet0 "02:00:aa:bb:cc:31" UP "" "" ""
    t90_xml '    <wan><descr>WAN</descr><enable/><if>re0.100</if></wan>'
    t90_ctx 'NETWORK="YES"
WAN_IF="ETH0"
ETH0_MAC="02:00:aa:bb:cc:31"
ETH0_IP="198.51.100.50"
ETH0_MASK="255.255.255.0"'
    run_early && return 1
    [ "$(xsel '//interfaces/wan/if' "$xml_file")" = "re0.100" ] || return 1
    grep -q 'role wan is held by an unmanaged interface entry' "$LOG" || return 1

    # (b) Prepared image without WAN_IF: VLAN wan stays on re0.100, never auto-adopted.
    setup_sandbox t93b
    rm -f "$d/firstboot"
    printf 'version=0.8.1\n' > "$d/golden-image.manifest"
    add_iface vtnet0 "02:00:aa:bb:cc:32" UP "" "" ""
    t90_xml '    <wan><descr>WAN</descr><enable/><if>re0.100</if></wan>'
    t90_ctx 'NETWORK="YES"
ETH0_MAC="02:00:aa:bb:cc:32"
ETH0_IP="198.51.100.51"
ETH0_MASK="255.255.255.0"'
    run_sandbox || return 1
    [ "$(xsel '//interfaces/wan/if' "$xml_file")" = "re0.100" ]
}

run_case 90 "issue #4: re0->vtnet0 и vtnet0->re0 с WAN_IF/LAN_IF/TYPE в --early и обычном запуске" t90
run_case 91 "issue #4: без WAN_IF/TYPE перенос только на образе (manifest есть, firstboot нет) при 1+1" t91
run_case 92 "issue #4: шаблон WAN+LAN на клоне с 1 картой: WAN переносится, LAN остаётся с WARN" t92
run_case 93 "issue #4: VLAN на отсутствующем родителе остаётся чужим (отказ WAN_IF, нет автопереноса)" t93

# t94: End-to-end from pfcontext-golden-image --all (re0 template) to first ContextOnly --early on vtnet0 clone.
t94() {
    setup_sandbox t94
    mkdir -p "$d/gi_ssh" "$d/gi_root/.ssh" "$d/gi_logs/nginx" "$d/gi_vardb" "$d/gi_run"
    _crt_b64=$(printf '%s' "-----BEGIN CERTIFICATE-----T94-----END CERTIFICATE-----" | base64 | tr -d '\n')
    _old_hash='$2y$10$abcdefghijklmnopqrstuuK5Rr4mAmKQmTfBu1eQXqJ0nYKPyU2eO'
    cat > "$xml_file" <<EOF
<?xml version="1.0"?>
<pfsense>
  <system>
    <hostname>template-host</hostname>
    <domain>localdomain</domain>
    <user>
      <name>admin</name>
      <bcrypt-hash>${_old_hash}</bcrypt-hash>
      <uid>0</uid>
    </user>
    <webgui><ssl-certref>abc94</ssl-certref></webgui>
  </system>
  <interfaces>
    <wan>
      <descr>WAN</descr>
      <enable/>
      <if>re0</if>
      <ipaddr>192.0.2.99</ipaddr>
      <subnet>24</subnet>
      <spoofmac>02:00:11:22:33:44</spoofmac>
      <blockpriv/>
    </wan>
  </interfaces>
  <gateways/>
  <revision><time>1</time><description>admin@10.0.0.1</description><username>admin</username></revision>
  <cert><refid>abc94</refid><descr><![CDATA[GUI default (94)]]></descr><crt>${_crt_b64}</crt><prv>PRIV94</prv></cert>
</pfsense>
EOF
    printf '%s' "$_crt_b64" | "$MOCK_BIN/sha256sum" | awk '{print $1}' > "$d/webgui.cert.installed"
    : > "$d/sshkeys.installed"
    : > "$d/gi_run/hold"
    : > "$d/firstboot"
    printf '#!/bin/sh\nexit 0\n' > "$MOCK_BIN/pkg"
    printf '#!/bin/sh\nexit 0\n' > "$MOCK_BIN/shutdown"
    printf '#!/bin/sh\necho 0\n' > "$MOCK_BIN/id"
    chmod +x "$MOCK_BIN/pkg" "$MOCK_BIN/shutdown" "$MOCK_BIN/id"
    # Step 1: Run pfcontext-golden-image --all on the re0 template.
    (
        export PATH="$MOCK_BIN:$T_SYS_PATH"
        export PFCTX_MODULES_DIR="$d/modules" PFCTX_STATE_DIR="$d" PFCTX_XML_FILE="$xml_file" \
            PFCTX_LOG="$LOG" PFCTX_LOG_DIR="$d/gi_logs" PFCTX_VARDB_DIR="$d/gi_vardb" \
            PFCTX_RULES_DEBUG_OLD="$d/rules.debug.old" PFCTX_SSH_DIR="$d/gi_ssh" \
            PFCTX_ROOT_HOME="$d/gi_root" PFCTX_CERT_STATE="$d/webgui.cert.installed" \
            PFCTX_SSHKEY_STATE="$d/sshkeys.installed" PFCTX_CERT_HOLD="$d/gi_run/hold" \
            PFCTX_FIRSTBOOT_FLAG="$d/firstboot" PFCTX_LOGLEVEL_FILE="$d/loglevel" \
            PFCTX_RUN_LOCK="$PFCTX_RUN_LOCK" PFCTX_RESIZE_LOCK="$PFCTX_RESIZE_LOCK" \
            PFCTX_EVENT_DIR="$PFCTX_EVENT_DIR" PFCTX_PKG_BUSY_FILE="$d/pkg.busy" \
            PFCTX_APPLY_PENDING_FILE="$d/apply.pending" PFCTX_DNS_PENDING_FILE="$d/dns.pending" \
            PFCTX_CONFIG_LOCK="$PFCTX_CONFIG_LOCK" PFCTX_CONFIG_CACHE="$PFCTX_CONFIG_CACHE" \
            PFCTX_BACKUP_DIR="$d/backup"
        sh "$SRC_DIR/usr/local/sbin/pfcontext-golden-image" --all --keep-admin-password --no-poweroff --yes >/dev/null 2>&1
    ) || { rm -f "$MOCK_BIN/id"; return 1; }
    rm -f "$MOCK_BIN/id"
    # Verify --all kept <if>re0</if>, cleared spoofmac/ipaddr, wrote manifest, removed firstboot.
    [ "$(xsel '//interfaces/wan/if' "$xml_file")" = "re0" ] \
        && [ -z "$(xsel '//interfaces/wan/spoofmac' "$xml_file")" ] \
        && [ -z "$(xsel '//interfaces/wan/ipaddr' "$xml_file")" ] \
        && [ -f "$d/golden-image.manifest" ] && [ ! -e "$d/firstboot" ] || return 1
    # Step 2: Clone boots with vtnet0 (no WAN_IF): auto-adopted in --early using manifest!
    add_iface vtnet0 "02:00:aa:bb:cc:94" UP "" "" ""
    t90_ctx 'NETWORK="YES"
ETH0_MAC="02:00:aa:bb:cc:94"
ETH0_IP="198.51.100.94"
ETH0_MASK="255.255.255.0"'
    run_early || return 1
    [ "$(xsel '//interfaces/wan/if' "$xml_file")" = "vtnet0" ] \
        && [ "$(xsel '//interfaces/wan/ipaddr' "$xml_file")" = "198.51.100.94" ] \
        && [ "$(xsel '//interfaces/wan/spoofmac' "$xml_file")" = "02:00:aa:bb:cc:94" ] \
        && [ "$(xcount '//interfaces/wan/blockpriv' "$xml_file")" -eq 1 ]
}

run_case 94 "issue #4: сквозной путь от pfcontext-golden-image --all (re0) до первого ContextOnly --early (vtnet0)" t94

# t95: fix082 r3 (Dushnila review r2): bridge member TYPE still reserves optN (matching dbcbb73)
# for both accepted BRIDGE0 members and saved-bridge _br_reserved_macs, while bridge members do not
# count as free NICs for prepared-image orphaned-role auto-adoption.
t95() {
    # (a) Accepted BRIDGE0=ETH1,ETH2 with ETH1_TYPE=opt1 and non-bridge ETH3 -> ETH3 must get opt2 (not opt1).
    setup_sandbox t95a
    add_iface vtnet0 "02:00:aa:bb:cc:50" UP "" "" ""
    add_iface vtnet1 "02:00:aa:bb:cc:51" UP "" "" ""
    add_iface vtnet2 "02:00:aa:bb:cc:52" UP "" "" ""
    add_iface vtnet3 "02:00:aa:bb:cc:53" UP "" "" ""
    t90_xml '    <wan><descr>WAN</descr><enable/><if>vtnet0</if><spoofmac>02:00:aa:bb:cc:50</spoofmac><ipaddr>192.0.2.10</ipaddr><subnet>24</subnet></wan>'
    t90_ctx 'NETWORK="YES"
ETH0_MAC="02:00:aa:bb:cc:50"
ETH0_IP="192.0.2.10"
ETH0_MASK="255.255.255.0"
ETH1_MAC="02:00:aa:bb:cc:51"
ETH1_TYPE="opt1"
ETH2_MAC="02:00:aa:bb:cc:52"
ETH3_MAC="02:00:aa:bb:cc:53"
ETH3_IP="198.51.100.53"
ETH3_MASK="255.255.255.0"
BRIDGE0="ETH1,ETH2"'
    run_early || return 1
    [ "$(xsel '//interfaces/opt2/if' "$xml_file")" = "vtnet3" ] \
        && [ "$(xsel '//interfaces/opt1/if' "$xml_file")" != "vtnet3" ] \
        || { echo "t95a ETH3 got opt1=$(xsel '//interfaces/opt1/if' "$xml_file") opt2=$(xsel '//interfaces/opt2/if' "$xml_file")"; return 1; }

    # (b) Saved bridge (_br_reserved_macs): ETH1 is reserved by an existing bridge and has ETH1_TYPE=opt1;
    #     non-bridge ETH3 must get opt2 (not opt1).
    setup_sandbox t95b
    add_iface vtnet0 "02:00:aa:bb:cc:60" UP "" "" ""
    add_iface vtnet1 "02:00:aa:bb:cc:61" UP "" "" ""
    add_iface vtnet2 "02:00:aa:bb:cc:62" UP "" "" ""
    add_iface vtnet3 "02:00:aa:bb:cc:63" UP "" "" ""
    cat > "$xml_file" <<'EOF'
<?xml version="1.0"?>
<pfsense>
  <system><hostname>pfsense-test</hostname><domain>localdomain</domain></system>
  <interfaces>
    <wan><descr>WAN</descr><enable/><if>vtnet0</if><spoofmac>02:00:aa:bb:cc:60</spoofmac><ipaddr>192.0.2.10</ipaddr><subnet>24</subnet></wan>
    <opt10><descr>OPT10</descr><enable/><if>vtnet1</if><spoofmac>02:00:aa:bb:cc:61</spoofmac></opt10>
    <opt11><descr>OPT11</descr><enable/><if>vtnet2</if><spoofmac>02:00:aa:bb:cc:62</spoofmac></opt11>
    <opt12><descr>BRIDGE0</descr><enable/><if>bridge0</if></opt12>
  </interfaces>
  <bridges>
    <bridged><members>opt10,opt11</members><descr>pfcontext BRIDGE0 #aabbccdd</descr><bridgeif>bridge0</bridgeif></bridged>
  </bridges>
  <gateways/>
</pfsense>
EOF
    printf '0\tbridge0\topt12\t02:00:aa:bb:cc:61,02:00:aa:bb:cc:62\tconfirmed\taabbccdd\n' > "$d/bridges"
    t90_ctx 'NETWORK="YES"
ETH0_MAC="02:00:aa:bb:cc:60"
ETH0_IP="192.0.2.10"
ETH0_MASK="255.255.255.0"
ETH1_MAC="02:00:aa:bb:cc:61"
ETH1_TYPE="opt1"
ETH2_MAC="02:00:aa:bb:cc:62"
ETH3_MAC="02:00:aa:bb:cc:63"
ETH3_IP="198.51.100.63"
ETH3_MASK="255.255.255.0"'
    run_early || return 1
    [ "$(xsel '//interfaces/opt2/if' "$xml_file")" = "vtnet3" ] \
        && [ "$(xsel '//interfaces/opt1/if' "$xml_file")" != "vtnet3" ] \
        || { echo "t95b ETH3 got opt1=$(xsel '//interfaces/opt1/if' "$xml_file") opt2=$(xsel '//interfaces/opt2/if' "$xml_file")"; return 1; }

    # (c) Prepared image with orphaned wan (re0), BRIDGE0=ETH1,ETH2, and 1 free NIC ETH0 (vtnet0) without WAN_IF:
    #     bridge members do not interfere with 1+1 auto-adoption of orphaned wan onto vtnet0.
    setup_sandbox t95c
    rm -f "$d/firstboot"
    printf 'version=0.8.1\n' > "$d/golden-image.manifest"
    add_iface vtnet0 "02:00:aa:bb:cc:70" UP "" "" ""
    add_iface vtnet1 "02:00:aa:bb:cc:71" UP "" "" ""
    add_iface vtnet2 "02:00:aa:bb:cc:72" UP "" "" ""
    t90_xml '    <wan><descr>WAN</descr><enable/><if>re0</if><blockpriv/></wan>'
    t90_ctx 'NETWORK="YES"
ETH0_MAC="02:00:aa:bb:cc:70"
ETH0_IP="192.0.2.70"
ETH0_MASK="255.255.255.0"
ETH1_MAC="02:00:aa:bb:cc:71"
ETH2_MAC="02:00:aa:bb:cc:72"
BRIDGE0="ETH1,ETH2"'
    run_early || return 1
    [ "$(xsel '//interfaces/wan/if' "$xml_file")" = "vtnet0" ] \
        && [ "$(xsel '//interfaces/wan/ipaddr' "$xml_file")" = "192.0.2.70" ] \
        || { echo "t95c wan not auto-adopted: wan=$(xsel '//interfaces/wan/if' "$xml_file")"; return 1; }
    return 0
}

run_case 95 "fix082 r3: TYPE участника моста (нового и сохранённого) резервирует optN, не мешая автопереносу wan" t95

# ---------------------------------------------------------------- 96
# keys082: bounded run-lock wait for _qr_dhcp_cleanup, _qr_gui_cert, _qr_ssh_keys:
# (a) lock held ~1s then released -> all 3 complete in one run;
# (b) lock held longer than budget -> state kept, rc=0, INFO logged, total wait bounded, next run completes all 3;
# (c) no work (or cert.hold/booting) while lock held -> zero wait;
# (d) lock error (symlink PFCTX_RUN_LOCK, rc=3) -> ERROR logged, state kept, rc!=0.
t96_setup() {
    setup_sandbox "$1"
    pfsense_stubs
    unset MOCK_PLAYBACK_FAIL MOCK_CERT_FAIL MOCK_CERT_IN_USE MOCK_KEYGEN_FAIL
    mkdir -p "$d/ssh"
    cat > "$d/bin/ssh-keygen" <<'EOS'
#!/bin/sh
type=""; out=""
while [ $# -gt 0 ]; do
    case "$1" in -t) type=$2; shift ;; -f) out=$2; shift ;; esac
    shift
done
printf 'new-priv-%s\n' "$type" > "$out"; printf 'new-pub-%s\n' "$type" > "$out.pub"
EOS
    printf '#!/bin/sh\necho "pfSctl $*" >> "%s"\n' "$PHP_CALLS" > "$d/bin/pfSctl"
    chmod +x "$d/bin/ssh-keygen" "$d/bin/pfSctl"
    sed -i.bak "s|^PATH=.*|PATH=$d/bin:$MOCK_BIN:$T_SYS_PATH|" "$d/modules/queue-runner.sh" && rm -f "$d/modules/queue-runner.sh".bak
    t47_boot=$(($(date +%s) - 60))
}
t96_seed_all() {
    t45_xml 192.168.1.100 192.168.1.199
    rm -f "$d/dhcp.done"
    : > "$d/dhcp.pending"
    t46_xml; t46_remember OLDCRT
    rm -f "$d/sshkeys.installed"
    t47_key rsa; t47_key ed25519; : > "$d/sshkeys.installed"; t47_rec rsa; t47_rec ed25519
    rm -f "$d/cert.hold" "$d/booting"
    : > "$PHP_CALLS"
}
t96_run() {
    PFCTX_DHCP_PENDING="$d/dhcp.pending" PFCTX_DHCP_DONE="$d/dhcp.done" \
        PFCTX_CERT_STATE="$d/cert.installed" PFCTX_CERT_HOLD="$d/cert.hold" \
        PFCTX_SSHKEY_STATE="$d/sshkeys.installed" PFCTX_SSH_DIR="$d/ssh" PFCTX_BOOT_EPOCH="$t47_boot" \
        PFCTX_BOOTING_FILE="$d/booting" PFCTX_DEVD_RELOAD_FILE="$d/devd.reload" \
        PFCTX_PKG_BUSY_FILE="$d/pkg.busy" \
        PFCTX_RESIZE_LOCK="$d/resize.lock" PFCTX_QR_MAINT_LOCK_WAIT="${1:-3}" \
        sh "$d/modules/queue-runner.sh"
}
t96() {
    # (a) Lock held for 1s then released -> DHCP cleanup, GUI cert and SSH keys all complete in one run.
    t96_setup t96a
    t96_seed_all
    t_lock_hold "$PFCTX_RUN_LOCK" sh -c ': > "$1"; sleep 1' _ "$d/lock_ready" &
    _hpid=$!
    _w=0; while [ ! -f "$d/lock_ready" ] && [ "$_w" -lt 40 ]; do sleep 0.05; _w=$((_w + 1)); done
    t96_run 5 || { wait "$_hpid" 2>/dev/null || true; echo "t96a qr failed"; return 1; }
    wait "$_hpid" 2>/dev/null || true
    [ ! -e "$d/dhcp.pending" ] && [ -f "$d/dhcp.done" ] \
        && [ ! -e "$d/cert.installed" ] && [ "$(t46_ref)" = "newref" ] \
        && [ ! -e "$d/sshkeys.installed" ] && t47_new rsa && t47_new ed25519 \
        || { echo "t96a not all tasks completed after 1s lock release"; return 1; }

    # (b) Lock held longer than budget (2s budget): state kept, rc=0, INFO logged, total time bounded (2..5s),
    #     then next run with free lock completes all 3.
    t96_setup t96b
    t96_seed_all
    : > "$LOG"
    t_lock_hold "$PFCTX_RUN_LOCK" sh -c ': > "$1"; while [ ! -f "$2" ]; do sleep 0.1; done' _ "$d/lock_ready" "$d/lock_stop" &
    _hpid=$!
    _w=0; while [ ! -f "$d/lock_ready" ] && [ "$_w" -lt 40 ]; do sleep 0.05; _w=$((_w + 1)); done
    _t0=$(date +%s)
    t96_run 1; _rc=$?
    _t1=$(date +%s)
    _dt=$((_t1 - _t0))
    : > "$d/lock_stop"
    wait "$_hpid" 2>/dev/null || true
    [ "$_rc" -eq 0 ] \
        && [ -f "$d/dhcp.pending" ] && [ -f "$d/cert.installed" ] && [ -f "$d/sshkeys.installed" ] \
        && [ "$_dt" -ge 2 ] && [ "$_dt" -le 12 ] \
        && grep -q '\[INFO\].*queue-runner\.sh.*run lock.*busy' "$LOG" \
        || { echo "t96b timeout check failed: rc=$_rc dt=${_dt}s"; return 1; }
    # Next run without lock contention completes all 3.
    t96_run 5 || { echo "t96b follow-up failed"; return 1; }
    [ ! -e "$d/dhcp.pending" ] && [ ! -e "$d/cert.installed" ] && [ ! -e "$d/sshkeys.installed" ] \
        || { echo "t96b follow-up did not complete all 3"; return 1; }

    # (c) No work pending while lock is held -> no waiting (finishes in <= 1s).
    t96_setup t96c
    rm -f "$d/dhcp.pending" "$d/cert.installed" "$d/sshkeys.installed"
    t_lock_hold "$PFCTX_RUN_LOCK" sh -c ': > "$1"; while [ ! -f "$2" ]; do sleep 0.1; done' _ "$d/lock_ready" "$d/lock_stop" &
    _hpid=$!
    _w=0; while [ ! -f "$d/lock_ready" ] && [ "$_w" -lt 40 ]; do sleep 0.05; _w=$((_w + 1)); done
    _t0=$(date +%s)
    t96_run 5; _rc=$?
    _t1=$(date +%s)
    _dt=$((_t1 - _t0))
    : > "$d/lock_stop"
    wait "$_hpid" 2>/dev/null || true
    [ "$_rc" -eq 0 ] && [ "$_dt" -le 2 ] || { echo "t96c waited with no work: rc=$_rc dt=${_dt}s"; return 1; }

    # (d) Lock error (symlink PFCTX_RUN_LOCK -> rc=3): ERROR logged, state preserved, rc!=0.
    t96_setup t96d
    t96_seed_all
    rm -f "$PFCTX_RUN_LOCK"
    ln -s "$d/nonexistent_target" "$PFCTX_RUN_LOCK"
    : > "$LOG"
    _rc=0
    t96_run 2 || _rc=$?
    [ "$_rc" -ne 0 ] \
        && [ -f "$d/dhcp.pending" ] && [ -f "$d/cert.installed" ] && [ -f "$d/sshkeys.installed" ] \
        && grep -q '\[ERROR\].*queue-runner\.sh.*run lock' "$LOG" \
        || { echo "t96d lock error not reported: rc=$_rc"; return 1; }
    return 0
}

# ---------------------------------------------------------------- 97
# keys082: real pfctl_off and queue-runner.sh launched simultaneously, repeated 5 times.
t97() {
    t96_setup t97
    cp "$SRC_DIR/etc/context.d/modules/pfctl_off" "$d/modules/pfctl_off"
    chmod +x "$d/modules/pfctl_off"
    sed -i.bak "s|^export PATH=.*|export PATH=$d/bin:$MOCK_BIN:$T_SYS_PATH|" "$d/modules/pfctl_off" && rm -f "$d/modules/pfctl_off".bak
    # Mock pfctl that takes ~0.2s while pfctl_off holds PFCTX_RUN_LOCK (reproducing real VM race).
    cat > "$d/bin/pfctl" <<'EOS'
#!/bin/sh
sleep 0.2
echo "Status: Disabled for 0 days 00:01:00"
exit 0
EOS
    chmod +x "$d/bin/pfctl"
    : > "$d/pfctl.pid"
    _iter=1
    while [ "$_iter" -le 5 ]; do
        t96_seed_all
        # Start pfctl_off slightly ahead (or simultaneously) to exercise the exact race window.
        PFCTX_PF_PID_FILE="$d/pfctl.pid" PFCTX_MODULES_DIR="$d/modules" \
            PFCTX_PKG_BUSY_FILE="$d/pkg.busy" sh "$d/modules/pfctl_off" >/dev/null 2>&1 &
        _ppid=$!
        t96_run 5 >/dev/null 2>&1 &
        _qpid=$!
        wait "$_ppid"; _prc=$?
        wait "$_qpid"; _qrc=$?
        [ "$_prc" -eq 0 ] && [ "$_qrc" -eq 0 ] \
            && [ ! -e "$d/dhcp.pending" ] && [ ! -e "$d/cert.installed" ] && [ ! -e "$d/sshkeys.installed" ] \
            && [ "$(t46_ref)" = "newref" ] && t47_new rsa && t47_new ed25519 \
            || { echo "t97 iter=$_iter failed: prc=$_prc qrc=$_qrc"; return 1; }
        _iter=$((_iter + 1))
    done
    return 0
}

run_case 96 "keys082: ожидание run lock для DHCP/GUI cert/SSH keys (1s, таймаут, без работы, ошибка rc=3)" t96
run_case 97 "keys082: одновременный запуск pfctl_off и queue-runner.sh (5 повторов)" t97

# ---------------------------------------------------------------- 98
# keys082 r2: post-lock re-checks (pkg busy, cert.hold, state file vanished while waiting)
# and strict 3s cap on PFCTX_QR_MAINT_LOCK_WAIT (60, leading zeros, huge number, garbage).
t98() {
    # (a) pkg.busy appears while waiting for run lock -> lock released, no work done, state kept, rc=0.
    t96_setup t98a
    t96_seed_all
    rm -f "$d/pkg.busy"
    t_lock_hold "$PFCTX_RUN_LOCK" sh -c '
        : > "$1"
        sleep 0.6
        printf "created_at=%s\n" "$(date +%s)" > "$2"
        sleep 0.2
    ' _ "$d/lock_ready" "$d/pkg.busy" &
    _hpid=$!
    _w=0; while [ ! -f "$d/lock_ready" ] && [ "$_w" -lt 40 ]; do sleep 0.05; _w=$((_w + 1)); done
    t96_run 3; _rc=$?
    wait "$_hpid" 2>/dev/null || true
    [ "$_rc" -eq 0 ] && [ ! -s "$PHP_CALLS" ] \
        && [ -f "$d/dhcp.pending" ] && [ -f "$d/cert.installed" ] && [ -f "$d/sshkeys.installed" ] \
        && [ "$(t46_ref)" = "oldref" ] && t47_old rsa && t47_old ed25519 \
        || { echo "t98a pkg.busy during wait was not re-checked: rc=$_rc"; return 1; }

    # (b) cert.hold appears while waiting for run lock -> cert & ssh skip (state kept), dhcp still runs.
    t96_setup t98b
    t96_seed_all
    t_lock_hold "$PFCTX_RUN_LOCK" sh -c '
        : > "$1"
        sleep 0.6
        : > "$2"
        sleep 0.2
    ' _ "$d/lock_ready" "$d/cert.hold" &
    _hpid=$!
    _w=0; while [ ! -f "$d/lock_ready" ] && [ "$_w" -lt 40 ]; do sleep 0.05; _w=$((_w + 1)); done
    t96_run 3; _rc=$?
    wait "$_hpid" 2>/dev/null || true
    [ "$_rc" -eq 0 ] \
        && [ ! -e "$d/dhcp.pending" ] && [ -f "$d/dhcp.done" ] \
        && [ -f "$d/cert.installed" ] && [ "$(t46_ref)" = "oldref" ] \
        && [ -f "$d/sshkeys.installed" ] && t47_old rsa && t47_old ed25519 \
        || { echo "t98b cert.hold during wait was not re-checked: rc=$_rc"; return 1; }

    # (c) State files vanish while waiting for run lock (processed by another run) -> no-op, rc=0, no ERROR.
    t96_setup t98c
    t96_seed_all
    : > "$LOG"
    t_lock_hold "$PFCTX_RUN_LOCK" sh -c '
        : > "$1"
        sleep 0.6
        rm -f "$2" "$3" "$4"
        sleep 0.2
    ' _ "$d/lock_ready" "$d/dhcp.pending" "$d/cert.installed" "$d/sshkeys.installed" &
    _hpid=$!
    _w=0; while [ ! -f "$d/lock_ready" ] && [ "$_w" -lt 40 ]; do sleep 0.05; _w=$((_w + 1)); done
    t96_run 3; _rc=$?
    wait "$_hpid" 2>/dev/null || true
    [ "$_rc" -eq 0 ] && [ ! -s "$PHP_CALLS" ] \
        && [ "$(t46_ref)" = "oldref" ] && t47_old rsa && t47_old ed25519 \
        && ! grep -q '\[ERROR\]' "$LOG" \
        || { echo "t98c vanished state file during wait was not re-checked: rc=$_rc"; return 1; }

    # (d) Exact timeout passed to pfctx_flock_acquire: 1 -> 1; 60, 4, 03, huge number, garbage and unset -> 3.
    t96_setup t98d_exact
    cat >> "$d/modules/lock.sh" <<'EOS'
pfctx_flock_acquire() {
    printf '%s\n' "$2" >> "${PFCTX_ACQUIRE_TO_LOG:-/dev/null}"
    return 2
}
EOS
    rm -f "$d/cert.installed" "$d/sshkeys.installed" "$d/dhcp.done" "$d/booting" "$d/pkg.busy"
    : > "$d/dhcp.pending"
    for _spec in "1:1" "60:3" "4:3" "03:3" "0099999999999999999999999:3" "abc:3" "UNSET:3"; do
        _val="${_spec%%:*}"
        _exp="${_spec#*:}"
        : > "$d/acquire_to.log"
        if [ "$_val" = "UNSET" ]; then
            (
                unset PFCTX_QR_MAINT_LOCK_WAIT
                PFCTX_ACQUIRE_TO_LOG="$d/acquire_to.log" \
                    PFCTX_DHCP_PENDING="$d/dhcp.pending" PFCTX_DHCP_DONE="$d/dhcp.done" \
                    PFCTX_CERT_STATE="$d/no.cert" PFCTX_CERT_HOLD="$d/cert.hold" \
                    PFCTX_SSHKEY_STATE="$d/no.ssh" PFCTX_SSH_DIR="$d/ssh" PFCTX_BOOT_EPOCH="$t47_boot" \
                    PFCTX_BOOTING_FILE="$d/booting" PFCTX_DEVD_RELOAD_FILE="$d/devd.reload" \
                    PFCTX_PKG_BUSY_FILE="$d/pkg.busy" PFCTX_RESIZE_LOCK="$d/resize.lock" \
                    sh "$d/modules/queue-runner.sh"
            ); _rc=$?
        else
            PFCTX_ACQUIRE_TO_LOG="$d/acquire_to.log" t96_run "$_val"; _rc=$?
        fi
        _got=$(tr -d '\n' < "$d/acquire_to.log")
        [ "$_rc" -eq 0 ] && [ "$_got" = "$_exp" ] \
            || { echo "t98d val=$_val expected timeout=$_exp got=$_got rc=$_rc"; return 1; }
    done
    # Wide hang-protection check with real lock held and PFCTX_QR_MAINT_LOCK_WAIT=60.
    t96_setup t98d_hang
    rm -f "$d/cert.installed" "$d/sshkeys.installed" "$d/dhcp.done" "$d/booting" "$d/pkg.busy"
    : > "$d/dhcp.pending"
    t_lock_hold "$PFCTX_RUN_LOCK" sh -c ': > "$1"; while [ ! -f "$2" ]; do sleep 0.1; done' _ "$d/lock_ready" "$d/lock_stop" &
    _hpid=$!
    _w=0; while [ ! -f "$d/lock_ready" ] && [ "$_w" -lt 40 ]; do sleep 0.05; _w=$((_w + 1)); done
    _t0=$(date +%s)
    t96_run 60; _rc=$?
    _t1=$(date +%s)
    _dt=$((_t1 - _t0))
    : > "$d/lock_stop"
    wait "$_hpid" 2>/dev/null || true
    [ "$_rc" -eq 0 ] && [ -f "$d/dhcp.pending" ] && [ "$_dt" -le 12 ] \
        || { echo "t98d hang check failed: rc=$_rc dt=${_dt}s"; return 1; }
    return 0
}

run_case 98 "keys082 r2: перепроверка условий после блокировки (pkg.busy, cert.hold, исчез файл) и лимит 3с" t98

# ---------------------------------------------------------------- 99-100
# Issue #6: action hints on WAN_IF/LAN_IF refusals and INFO CHANGED log line on role removal.
t99() {
    # (a) wan_if_nic_missing: TRANSIENT, reason=wan_if_nic_missing, non-zero rc, action hint present.
    setup_sandbox t99a; t4x_nics
    t4x_ctx 'WAN_IF="ETH4"
ETH4_MAC="02:00:00:00:00:99"'
    t4x_rejected "WAN_IF=ETH4: no interface has MAC 02:00:00:00:00:99; refusing to modify network assignments; remove WAN_IF from the context or point it at an existing NIC" \
        && grep -rq 'error_class=TRANSIENT' "$PFCTX_EVENT_DIR" \
        && grep -rq 'reason=wan_if_nic_missing' "$PFCTX_EVENT_DIR" \
        || { echo "t99a wan_if_nic_missing failed"; return 1; }

    # (b) lan_if_nic_missing: TRANSIENT, reason=lan_if_nic_missing, non-zero rc, action hint present.
    setup_sandbox t99b; t4x_nics
    t4x_ctx 'LAN_IF="ETH4"
ETH4_MAC="02:00:00:00:00:99"'
    t4x_rejected "LAN_IF=ETH4: no interface has MAC 02:00:00:00:00:99; refusing to modify network assignments; remove LAN_IF from the context or point it at an existing NIC" \
        && grep -rq 'error_class=TRANSIENT' "$PFCTX_EVENT_DIR" \
        && grep -rq 'reason=lan_if_nic_missing' "$PFCTX_EVENT_DIR" \
        || { echo "t99b lan_if_nic_missing failed"; return 1; }

    # (c) duplicate_wan_lan_if: PERMANENT, reason=duplicate_wan_lan_if, non-zero rc, action hint present.
    setup_sandbox t99c; t4x_nics
    t4x_ctx 'WAN_IF="ETH1"
LAN_IF="ETH1"'
    t4x_rejected "WAN_IF and LAN_IF both select ETH1; refusing to modify network assignments; point WAN_IF and LAN_IF at different ETHx or remove one of them" \
        && grep -rq 'error_class=PERMANENT' "$PFCTX_EVENT_DIR" \
        && grep -rq 'reason=duplicate_wan_lan_if' "$PFCTX_EVENT_DIR" \
        || { echo "t99c duplicate_wan_lan_if failed"; return 1; }

    # (d) ignored_lan_if_conflict and ignored_wan_if_conflict: PERMANENT, unchanged reason/rc, action hint present.
    t74_setup t99d_lan 'WAN_IF="ETH1"
LAN_IF="eth0"'
    t4x_rejected "refusing to modify network assignments; fix or remove WAN_IF/LAN_IF from the context (the lan role stays unchanged)" \
        && grep -rq 'error_class=PERMANENT' "$PFCTX_EVENT_DIR" \
        && grep -rq 'reason=ignored_lan_if_conflict' "$PFCTX_EVENT_DIR" \
        || { echo "t99d ignored_lan_if_conflict failed"; return 1; }

    t74_setup t99d_wan 'WAN_IF="eth1"
LAN_IF="ETH0"'
    t4x_rejected "refusing to modify network assignments; fix or remove WAN_IF/LAN_IF from the context (the wan role stays unchanged)" \
        && grep -rq 'error_class=PERMANENT' "$PFCTX_EVENT_DIR" \
        && grep -rq 'reason=ignored_wan_if_conflict' "$PFCTX_EVENT_DIR" \
        || { echo "t99d ignored_wan_if_conflict failed"; return 1; }
    return 0
}

t100() {
    # (a) Removing lan and opt1 with static addresses logs one INFO CHANGED line each (role, device, addr/mask, reason);
    #     kept role (wan) is not logged; idle rerun logs no Removed line.
    setup_sandbox t100a; t4x_nics
    t4x_ctx 'WAN_IF="ETH0"
LAN_IF="ETH1"'
    run_sandbox || { echo "t100a seed failed"; return 1; }
    [ "$(xcount '//interfaces/wan' "$xml_file")" -eq 1 ] \
        && [ "$(xcount '//interfaces/lan' "$xml_file")" -eq 1 ] \
        && [ "$(xcount '//interfaces/opt1' "$xml_file")" -eq 1 ] \
        || { echo "t100a seed xml missing roles"; return 1; }

    # Detach vtnet1 and vtnet2 and remove them from context (keep only wan).
    remove_iface vtnet1
    remove_iface vtnet2
    cat > "$d/mnt/context.sh" <<'EOF'
WAN_IF="ETH0"
ETH0_MAC="02:00:00:00:00:11"
ETH0_IP="10.1.0.1"
ETH0_MASK="255.255.255.0"
EOF
    : > "$LOG"
    run_sandbox || { echo "t100a removal run failed"; return 1; }
    [ "$(xcount '//interfaces/wan' "$xml_file")" -eq 1 ] \
        && [ "$(xcount '//interfaces/lan' "$xml_file")" -eq 0 ] \
        && [ "$(xcount '//interfaces/opt1' "$xml_file")" -eq 0 ] \
        || { echo "t100a roles not removed"; return 1; }
    [ "$(grep -c '\[INFO\].*CHANGED.*Removed vtnet1 → lan (10\.1\.1\.1/24; role not in context plan)' "$LOG")" -eq 1 ] \
        && [ "$(grep -c '\[INFO\].*CHANGED.*Removed vtnet2 → opt1 (198\.51\.100\.5/24; role not in context plan)' "$LOG")" -eq 1 ] \
        && ! grep -q 'Removed .* → wan' "$LOG" \
        || { echo "t100a missing or wrong Removed log lines: $(grep 'Removed ' "$LOG")"; return 1; }

    # Idle rerun: roles are already gone -> no Removed line logged.
    : > "$LOG"
    run_sandbox || { echo "t100a idle rerun failed"; return 1; }
    ! grep -q 'Removed ' "$LOG" \
        || { echo "t100a idle rerun unexpectedly logged Removed"; return 1; }

    # (b) Removing lan (dhcp) and opt1 (empty ipaddr) logs "no address".
    setup_sandbox t100b
    add_iface vtnet0 "02:00:00:00:00:11" UP "" "" ""
    xml ed -L \
        -s "//interfaces" -t elem -n wan -v "" \
        -s "//interfaces/wan" -t elem -n if -v vtnet0 -s "//interfaces/wan" -t elem -n descr -v WAN \
        -s "//interfaces/wan" -t elem -n enable -v "" -s "//interfaces/wan" -t elem -n spoofmac -v "02:00:00:00:00:11" \
        -s "//interfaces/wan" -t elem -n ipaddr -v 10.1.0.1 -s "//interfaces/wan" -t elem -n subnet -v 24 \
        -s "//interfaces" -t elem -n lan -v "" \
        -s "//interfaces/lan" -t elem -n if -v vtnet1 -s "//interfaces/lan" -t elem -n descr -v LAN \
        -s "//interfaces/lan" -t elem -n enable -v "" -s "//interfaces/lan" -t elem -n spoofmac -v "02:00:00:00:00:22" \
        -s "//interfaces/lan" -t elem -n ipaddr -v dhcp \
        -s "//interfaces" -t elem -n opt1 -v "" \
        -s "//interfaces/opt1" -t elem -n if -v vtnet2 -s "//interfaces/opt1" -t elem -n descr -v OPT1 \
        -s "//interfaces/opt1" -t elem -n enable -v "" -s "//interfaces/opt1" -t elem -n spoofmac -v "02:00:00:00:00:33" \
        "$xml_file"
    cat > "$d/mnt/context.sh" <<'EOF'
WAN_IF="ETH0"
ETH0_MAC="02:00:00:00:00:11"
ETH0_IP="10.1.0.1"
ETH0_MASK="255.255.255.0"
EOF
    : > "$LOG"
    run_sandbox || { echo "t100b no-address removal failed"; return 1; }
    [ "$(xcount '//interfaces/wan' "$xml_file")" -eq 1 ] \
        && [ "$(xcount '//interfaces/lan' "$xml_file")" -eq 0 ] \
        && [ "$(xcount '//interfaces/opt1' "$xml_file")" -eq 0 ] \
        && [ "$(grep -c '\[INFO\].*CHANGED.*Removed vtnet1 → lan (no address; role not in context plan)' "$LOG")" -eq 1 ] \
        && [ "$(grep -c '\[INFO\].*CHANGED.*Removed vtnet2 → opt1 (no address; role not in context plan)' "$LOG")" -eq 1 ] \
        && ! grep -q 'Removed .* → wan' "$LOG" \
        || { echo "t100b bad no-address Removed log lines: $(grep 'Removed ' "$LOG")"; return 1; }

    # (c) Mid-run NIC detach logs reason "NIC detached during this run".
    setup_sandbox t100c; t4x_nics
    t4x_ctx 'WAN_IF="ETH0"
LAN_IF="ETH1"'
    run_sandbox || { echo "t100c seed failed"; return 1; }
    # Change ETH0_IP so live-apply runs ifconfig on vtnet0, then simulate vtnet2 detaching mid-run.
    sed -i.bak 's/^ETH0_IP=.*/ETH0_IP="10.1.0.2"/' "$d/mnt/context.sh"
    mkdir -p "$d/fail_bin"
    sed "s|^PATH=|PATH=$d/fail_bin:|" "$d/ContextOnly" > "$d/ContextOnly.fail"
    chmod +x "$d/ContextOnly.fail"
    cat > "$d/fail_bin/ifconfig" <<EOF
#!/bin/sh
case " \$* " in
    *" vtnet0 "*" 10.1.0.2 "*) : > "$d/detach_vtnet2" ;;
esac
if [ -f "$d/detach_vtnet2" ]; then
    if [ "\${1:-}" = "-l" ]; then
        "$MOCK_BIN/ifconfig" -l | tr ' ' '\n' | grep -vx 'vtnet2' | tr '\n' ' '
        printf '\n'
        exit 0
    fi
    if [ "\${1:-}" = "vtnet2" ]; then
        echo "ifconfig: interface vtnet2 does not exist" >&2
        exit 1
    fi
fi
exec "$MOCK_BIN/ifconfig" "\$@"
EOF
    chmod +x "$d/fail_bin/ifconfig"
    : > "$LOG"
    sh "$d/ContextOnly.fail" >/dev/null 2>&1 || { echo "t100c mid-run detach run failed: $(cat "$LOG")"; return 1; }
    [ "$(xcount '//interfaces/opt1' "$xml_file")" -eq 0 ] \
        && [ "$(grep -c '\[INFO\].*CHANGED.*Removed vtnet2 → opt1 (198\.51\.100\.5/24; NIC detached during this run)' "$LOG")" -eq 1 ] \
        && ! grep -Eq 'Removed .* → (wan|lan)' "$LOG" \
        || { echo "t100c mid-run detach Removed log failed: $(grep 'Removed ' "$LOG")"; return 1; }
    return 0
}

run_case 99 "issue6: action hints on wan/lan_if_nic_missing, duplicate_wan_lan_if, ignored_*_if_conflict" t99
run_case 100 "issue6: INFO CHANGED log on role removal (lan/optN with & without addr, idle rerun, mid-run detach)" t100

t101() {
    # (a) IPv6 in ipaddrv6/subnetv6, dual-stack IPv4+IPv6, track6/dhcp6 -> no address,
    #     colon IPv6 in ipaddr, and non-numeric subnetv6 -> no /mask.
    setup_sandbox t101a
    add_iface vtnet0 "02:00:00:00:00:11" UP "" "" ""
    xml ed -L \
        -s "//interfaces" -t elem -n wan -v "" \
        -s "//interfaces/wan" -t elem -n if -v vtnet0 -s "//interfaces/wan" -t elem -n descr -v WAN \
        -s "//interfaces/wan" -t elem -n enable -v "" -s "//interfaces/wan" -t elem -n spoofmac -v "02:00:00:00:00:11" \
        -s "//interfaces/wan" -t elem -n ipaddr -v 10.1.0.1 -s "//interfaces/wan" -t elem -n subnet -v 24 \
        -s "//interfaces" -t elem -n lan -v "" \
        -s "//interfaces/lan" -t elem -n if -v vtnet1 -s "//interfaces/lan" -t elem -n descr -v LAN \
        -s "//interfaces/lan" -t elem -n enable -v "" -s "//interfaces/lan" -t elem -n spoofmac -v "02:00:00:00:00:22" \
        -s "//interfaces/lan" -t elem -n ipaddrv6 -v "2001:db8::1" -s "//interfaces/lan" -t elem -n subnetv6 -v 64 \
        -s "//interfaces" -t elem -n opt1 -v "" \
        -s "//interfaces/opt1" -t elem -n if -v vtnet2 -s "//interfaces/opt1" -t elem -n descr -v OPT1 \
        -s "//interfaces/opt1" -t elem -n enable -v "" -s "//interfaces/opt1" -t elem -n spoofmac -v "02:00:00:00:00:33" \
        -s "//interfaces/opt1" -t elem -n ipaddr -v 10.1.2.1 -s "//interfaces/opt1" -t elem -n subnet -v 24 \
        -s "//interfaces/opt1" -t elem -n ipaddrv6 -v "2001:db8::2" -s "//interfaces/opt1" -t elem -n subnetv6 -v 64 \
        -s "//interfaces" -t elem -n opt2 -v "" \
        -s "//interfaces/opt2" -t elem -n if -v vtnet3 -s "//interfaces/opt2" -t elem -n descr -v OPT2 \
        -s "//interfaces/opt2" -t elem -n enable -v "" -s "//interfaces/opt2" -t elem -n spoofmac -v "02:00:00:00:00:44" \
        -s "//interfaces/opt2" -t elem -n ipaddrv6 -v track6 \
        -s "//interfaces" -t elem -n opt3 -v "" \
        -s "//interfaces/opt3" -t elem -n if -v vtnet4 -s "//interfaces/opt3" -t elem -n descr -v OPT3 \
        -s "//interfaces/opt3" -t elem -n enable -v "" -s "//interfaces/opt3" -t elem -n spoofmac -v "02:00:00:00:00:55" \
        -s "//interfaces/opt3" -t elem -n ipaddr -v dhcp -s "//interfaces/opt3" -t elem -n ipaddrv6 -v dhcp6 \
        -s "//interfaces" -t elem -n opt4 -v "" \
        -s "//interfaces/opt4" -t elem -n if -v vtnet5 -s "//interfaces/opt4" -t elem -n descr -v OPT4 \
        -s "//interfaces/opt4" -t elem -n enable -v "" -s "//interfaces/opt4" -t elem -n spoofmac -v "02:00:00:00:00:66" \
        -s "//interfaces/opt4" -t elem -n ipaddr -v "2001:db8::5" -s "//interfaces/opt4" -t elem -n subnet -v 64 \
        -s "//interfaces" -t elem -n opt5 -v "" \
        -s "//interfaces/opt5" -t elem -n if -v vtnet6 -s "//interfaces/opt5" -t elem -n descr -v OPT5 \
        -s "//interfaces/opt5" -t elem -n enable -v "" -s "//interfaces/opt5" -t elem -n spoofmac -v "02:00:00:00:00:77" \
        -s "//interfaces/opt5" -t elem -n ipaddrv6 -v "2001:db8::6" -s "//interfaces/opt5" -t elem -n subnetv6 -v bad \
        "$xml_file"
    cat > "$d/mnt/context.sh" <<'EOF'
WAN_IF="ETH0"
ETH0_MAC="02:00:00:00:00:11"
ETH0_IP="10.1.0.1"
ETH0_MASK="255.255.255.0"
EOF
    : > "$LOG"
    run_sandbox || { echo "t101a ipv6 run failed"; return 1; }
    [ "$(xcount '//interfaces/lan' "$xml_file")" -eq 0 ] \
        && [ "$(xcount '//interfaces/opt1' "$xml_file")" -eq 0 ] \
        && [ "$(xcount '//interfaces/opt2' "$xml_file")" -eq 0 ] \
        && [ "$(xcount '//interfaces/opt3' "$xml_file")" -eq 0 ] \
        && [ "$(xcount '//interfaces/opt4' "$xml_file")" -eq 0 ] \
        && [ "$(xcount '//interfaces/opt5' "$xml_file")" -eq 0 ] \
        && [ "$(grep -c '\[INFO\].*CHANGED.*Removed vtnet1 → lan (2001:db8::1/64; role not in context plan)' "$LOG")" -eq 1 ] \
        && [ "$(grep -c '\[INFO\].*CHANGED.*Removed vtnet2 → opt1 (10\.1\.2\.1/24, 2001:db8::2/64; role not in context plan)' "$LOG")" -eq 1 ] \
        && [ "$(grep -c '\[INFO\].*CHANGED.*Removed vtnet3 → opt2 (no address; role not in context plan)' "$LOG")" -eq 1 ] \
        && [ "$(grep -c '\[INFO\].*CHANGED.*Removed vtnet4 → opt3 (no address; role not in context plan)' "$LOG")" -eq 1 ] \
        && [ "$(grep -c '\[INFO\].*CHANGED.*Removed vtnet5 → opt4 (2001:db8::5/64; role not in context plan)' "$LOG")" -eq 1 ] \
        && [ "$(grep -c '\[INFO\].*CHANGED.*Removed vtnet6 → opt5 (2001:db8::6; role not in context plan)' "$LOG")" -eq 1 ] \
        || { echo "t101a bad ipv6 Removed lines: $(grep 'Removed ' "$LOG")"; return 1; }

    # (b) Empty subnet and non-numeric subnet (abc, 24x) -> address without /mask, no run error.
    setup_sandbox t101b
    add_iface vtnet0 "02:00:00:00:00:11" UP "" "" ""
    xml ed -L \
        -s "//interfaces" -t elem -n wan -v "" \
        -s "//interfaces/wan" -t elem -n if -v vtnet0 -s "//interfaces/wan" -t elem -n descr -v WAN \
        -s "//interfaces/wan" -t elem -n enable -v "" -s "//interfaces/wan" -t elem -n spoofmac -v "02:00:00:00:00:11" \
        -s "//interfaces/wan" -t elem -n ipaddr -v 10.1.0.1 -s "//interfaces/wan" -t elem -n subnet -v 24 \
        -s "//interfaces" -t elem -n lan -v "" \
        -s "//interfaces/lan" -t elem -n if -v vtnet1 -s "//interfaces/lan" -t elem -n descr -v LAN \
        -s "//interfaces/lan" -t elem -n enable -v "" -s "//interfaces/lan" -t elem -n spoofmac -v "02:00:00:00:00:22" \
        -s "//interfaces/lan" -t elem -n ipaddr -v 10.1.1.1 \
        -s "//interfaces" -t elem -n opt1 -v "" \
        -s "//interfaces/opt1" -t elem -n if -v vtnet2 -s "//interfaces/opt1" -t elem -n descr -v OPT1 \
        -s "//interfaces/opt1" -t elem -n enable -v "" -s "//interfaces/opt1" -t elem -n spoofmac -v "02:00:00:00:00:33" \
        -s "//interfaces/opt1" -t elem -n ipaddr -v 10.1.2.1 -s "//interfaces/opt1" -t elem -n subnet -v abc \
        -s "//interfaces" -t elem -n opt2 -v "" \
        -s "//interfaces/opt2" -t elem -n if -v vtnet3 -s "//interfaces/opt2" -t elem -n descr -v OPT2 \
        -s "//interfaces/opt2" -t elem -n enable -v "" -s "//interfaces/opt2" -t elem -n spoofmac -v "02:00:00:00:00:44" \
        -s "//interfaces/opt2" -t elem -n ipaddr -v 10.1.3.1 -s "//interfaces/opt2" -t elem -n subnet -v 24x \
        "$xml_file"
    cat > "$d/mnt/context.sh" <<'EOF'
WAN_IF="ETH0"
ETH0_MAC="02:00:00:00:00:11"
ETH0_IP="10.1.0.1"
ETH0_MASK="255.255.255.0"
EOF
    : > "$LOG"
    run_sandbox || { echo "t101b subnet edge run failed"; return 1; }
    [ "$(grep -c '\[INFO\].*CHANGED.*Removed vtnet1 → lan (10\.1\.1\.1; role not in context plan)' "$LOG")" -eq 1 ] \
        && [ "$(grep -c '\[INFO\].*CHANGED.*Removed vtnet2 → opt1 (10\.1\.2\.1; role not in context plan)' "$LOG")" -eq 1 ] \
        && [ "$(grep -c '\[INFO\].*CHANGED.*Removed vtnet3 → opt2 (10\.1\.3\.1; role not in context plan)' "$LOG")" -eq 1 ] \
        || { echo "t101b bad subnet edge Removed lines: $(grep 'Removed ' "$LOG")"; return 1; }

    # (c) Hex-only tokens without dot/colon (dead, face) plus dhcp and none -> "no address".
    setup_sandbox t101c
    add_iface vtnet0 "02:00:00:00:00:11" UP "" "" ""
    xml ed -L \
        -s "//interfaces" -t elem -n wan -v "" \
        -s "//interfaces/wan" -t elem -n if -v vtnet0 -s "//interfaces/wan" -t elem -n descr -v WAN \
        -s "//interfaces/wan" -t elem -n enable -v "" -s "//interfaces/wan" -t elem -n spoofmac -v "02:00:00:00:00:11" \
        -s "//interfaces/wan" -t elem -n ipaddr -v 10.1.0.1 -s "//interfaces/wan" -t elem -n subnet -v 24 \
        -s "//interfaces" -t elem -n lan -v "" \
        -s "//interfaces/lan" -t elem -n if -v vtnet1 -s "//interfaces/lan" -t elem -n descr -v LAN \
        -s "//interfaces/lan" -t elem -n enable -v "" -s "//interfaces/lan" -t elem -n spoofmac -v "02:00:00:00:00:22" \
        -s "//interfaces/lan" -t elem -n ipaddr -v dead -s "//interfaces/lan" -t elem -n subnet -v 24 \
        -s "//interfaces" -t elem -n opt1 -v "" \
        -s "//interfaces/opt1" -t elem -n if -v vtnet2 -s "//interfaces/opt1" -t elem -n descr -v OPT1 \
        -s "//interfaces/opt1" -t elem -n enable -v "" -s "//interfaces/opt1" -t elem -n spoofmac -v "02:00:00:00:00:33" \
        -s "//interfaces/opt1" -t elem -n ipaddr -v face -s "//interfaces/opt1" -t elem -n subnet -v 24 \
        -s "//interfaces" -t elem -n opt2 -v "" \
        -s "//interfaces/opt2" -t elem -n if -v vtnet3 -s "//interfaces/opt2" -t elem -n descr -v OPT2 \
        -s "//interfaces/opt2" -t elem -n enable -v "" -s "//interfaces/opt2" -t elem -n spoofmac -v "02:00:00:00:00:44" \
        -s "//interfaces/opt2" -t elem -n ipaddr -v dhcp -s "//interfaces/opt2" -t elem -n subnet -v 24 \
        -s "//interfaces" -t elem -n opt3 -v "" \
        -s "//interfaces/opt3" -t elem -n if -v vtnet4 -s "//interfaces/opt3" -t elem -n descr -v OPT3 \
        -s "//interfaces/opt3" -t elem -n enable -v "" -s "//interfaces/opt3" -t elem -n spoofmac -v "02:00:00:00:00:55" \
        -s "//interfaces/opt3" -t elem -n ipaddr -v none -s "//interfaces/opt3" -t elem -n subnet -v 24 \
        "$xml_file"
    cat > "$d/mnt/context.sh" <<'EOF'
WAN_IF="ETH0"
ETH0_MAC="02:00:00:00:00:11"
ETH0_IP="10.1.0.1"
ETH0_MASK="255.255.255.0"
EOF
    : > "$LOG"
    run_sandbox || { echo "t101c non-ip tokens run failed"; return 1; }
    [ "$(grep -c '\[INFO\].*CHANGED.*Removed vtnet1 → lan (no address; role not in context plan)' "$LOG")" -eq 1 ] \
        && [ "$(grep -c '\[INFO\].*CHANGED.*Removed vtnet2 → opt1 (no address; role not in context plan)' "$LOG")" -eq 1 ] \
        && [ "$(grep -c '\[INFO\].*CHANGED.*Removed vtnet3 → opt2 (no address; role not in context plan)' "$LOG")" -eq 1 ] \
        && [ "$(grep -c '\[INFO\].*CHANGED.*Removed vtnet4 → opt3 (no address; role not in context plan)' "$LOG")" -eq 1 ] \
        || { echo "t101c bad non-ip Removed lines: $(grep 'Removed ' "$LOG")"; return 1; }

    # (d) xml ed -d failure -> no Removed line, ERROR logged, run fails.
    setup_sandbox t101d
    add_iface vtnet0 "02:00:00:00:00:11" UP "" "" ""
    xml ed -L \
        -s "//interfaces" -t elem -n wan -v "" \
        -s "//interfaces/wan" -t elem -n if -v vtnet0 -s "//interfaces/wan" -t elem -n descr -v WAN \
        -s "//interfaces/wan" -t elem -n enable -v "" -s "//interfaces/wan" -t elem -n spoofmac -v "02:00:00:00:00:11" \
        -s "//interfaces/wan" -t elem -n ipaddr -v 10.1.0.1 -s "//interfaces/wan" -t elem -n subnet -v 24 \
        -s "//interfaces" -t elem -n lan -v "" \
        -s "//interfaces/lan" -t elem -n if -v vtnet1 -s "//interfaces/lan" -t elem -n descr -v LAN \
        -s "//interfaces/lan" -t elem -n enable -v "" -s "//interfaces/lan" -t elem -n spoofmac -v "02:00:00:00:00:22" \
        -s "//interfaces/lan" -t elem -n ipaddr -v 10.1.1.1 -s "//interfaces/lan" -t elem -n subnet -v 24 \
        "$xml_file"
    cat > "$d/mnt/context.sh" <<'EOF'
WAN_IF="ETH0"
ETH0_MAC="02:00:00:00:00:11"
ETH0_IP="10.1.0.1"
ETH0_MASK="255.255.255.0"
EOF
    mkdir -p "$d/fail_bin"
    sed "s|^PATH=|PATH=$d/fail_bin:|" "$d/ContextOnly" > "$d/ContextOnly.fail"
    chmod +x "$d/ContextOnly.fail"
    cat > "$d/fail_bin/xml" <<EOF
#!/bin/sh
case " \$* " in
    *" ed -L -d //interfaces/lan "*) exit 1 ;;
esac
exec "$MOCK_BIN/xml" "\$@"
EOF
    chmod +x "$d/fail_bin/xml"
    : > "$LOG"
    if sh "$d/ContextOnly.fail" >/dev/null 2>&1; then
        echo "t101d expected failure on xml ed -d error"; return 1
    fi
    grep -q '\[ERROR\].*Failed removing stale managed interface lan' "$LOG" \
        && ! grep -q 'Removed ' "$LOG" \
        && [ "$(xcount '//interfaces/lan' "$xml_file")" -eq 1 ] \
        || { echo "t101d bad xml ed failure handling"; return 1; }

    # (e) Early mode: role is not removed, no Removed line, WARN logged as before.
    setup_sandbox t101e
    add_iface vtnet0 "02:00:00:00:00:11" UP "" "" ""
    xml ed -L \
        -s "//interfaces" -t elem -n wan -v "" \
        -s "//interfaces/wan" -t elem -n if -v vtnet0 -s "//interfaces/wan" -t elem -n descr -v WAN \
        -s "//interfaces/wan" -t elem -n enable -v "" -s "//interfaces/wan" -t elem -n spoofmac -v "02:00:00:00:00:11" \
        -s "//interfaces/wan" -t elem -n ipaddr -v 10.1.0.1 -s "//interfaces/wan" -t elem -n subnet -v 24 \
        -s "//interfaces" -t elem -n lan -v "" \
        -s "//interfaces/lan" -t elem -n if -v vtnet1 -s "//interfaces/lan" -t elem -n descr -v LAN \
        -s "//interfaces/lan" -t elem -n enable -v "" -s "//interfaces/lan" -t elem -n spoofmac -v "02:00:00:00:00:22" \
        -s "//interfaces/lan" -t elem -n ipaddr -v 10.1.1.1 -s "//interfaces/lan" -t elem -n subnet -v 24 \
        "$xml_file"
    cat > "$d/mnt/context.sh" <<'EOF'
WAN_IF="ETH0"
ETH0_MAC="02:00:00:00:00:11"
ETH0_IP="10.1.0.1"
ETH0_MASK="255.255.255.0"
EOF
    : > "$LOG"
    if run_early >/dev/null 2>&1; then
        echo "t101e expected failure in --early mode"; return 1
    fi
    grep -q '\[WARN\].*Early context refuses to remove role lan; nothing is written' "$LOG" \
        && ! grep -q 'Removed ' "$LOG" \
        && [ "$(xcount '//interfaces/lan' "$xml_file")" -eq 1 ] \
        || { echo "t101e bad early-mode handling"; return 1; }
    return 0
}

run_case 101 "issue6 r2: role removal edge cases (IPv6, empty/non-numeric subnet, dead/face/dhcp/none, xml ed fail, --early)" t101

t102() {
    # (a) Renaming opt1 -> opt6 on the same NIC (vtnet2) logs one INFO CHANGED Renamed line and no Removed line.
    setup_sandbox t102a; t4x_nics
    t4x_ctx 'WAN_IF="ETH0"
LAN_IF="ETH1"'
    run_sandbox || { echo "t102a seed failed"; return 1; }
    [ "$(xsel '//interfaces/opt1/if' "$xml_file")" = "vtnet2" ] \
        || { echo "t102a seed missing opt1 on vtnet2"; return 1; }

    t4x_ctx 'WAN_IF="ETH0"
LAN_IF="ETH1"
ETH2_TYPE="opt6"'
    : > "$LOG"
    run_sandbox || { echo "t102a rename run failed"; return 1; }
    [ "$(xcount '//interfaces/opt1' "$xml_file")" -eq 0 ] \
        && [ "$(xsel '//interfaces/opt6/if' "$xml_file")" = "vtnet2" ] \
        && [ "$(grep -c '\[INFO\].*CHANGED.*Renamed vtnet2: opt1 → opt6 (198\.51\.100\.5/24)' "$LOG")" -eq 1 ] \
        && ! grep -q 'Removed ' "$LOG" \
        || { echo "t102a bad rename log: $(grep -E 'Renamed|Removed' "$LOG")"; return 1; }

    # (b) Idle rerun after rename logs neither Renamed nor Removed.
    : > "$LOG"
    run_sandbox || { echo "t102b idle rerun failed"; return 1; }
    ! grep -Eq 'Renamed |Removed ' "$LOG" \
        || { echo "t102b idle rerun unexpectedly logged rename/remove"; return 1; }

    # (c) Swapping roles of two NICs (wan <-> lan) removes no role and logs neither Renamed nor Removed.
    t4x_ctx 'WAN_IF="ETH1"
LAN_IF="ETH0"
ETH2_TYPE="opt6"'
    : > "$LOG"
    run_sandbox || { echo "t102c role swap failed"; return 1; }
    [ "$(xsel '//interfaces/wan/if' "$xml_file")" = "vtnet1" ] \
        && [ "$(xsel '//interfaces/lan/if' "$xml_file")" = "vtnet0" ] \
        && ! grep -Eq 'Renamed |Removed ' "$LOG" \
        || { echo "t102c swap unexpectedly logged rename/remove: $(grep -E 'Renamed|Removed' "$LOG")"; return 1; }

    # (d) Rename planned (opt6 -> opt8 on vtnet2) when vtnet2 detaches mid-run -> Removed, NOT Renamed.
    t4x_ctx 'WAN_IF="ETH1"
LAN_IF="ETH0"
ETH2_TYPE="opt8"'
    sed -i.bak 's/^ETH1_IP=.*/ETH1_IP="10.1.1.2"/' "$d/mnt/context.sh"
    mkdir -p "$d/fail_bin"
    sed "s|^PATH=|PATH=$d/fail_bin:|" "$d/ContextOnly" > "$d/ContextOnly.fail"
    chmod +x "$d/ContextOnly.fail"
    cat > "$d/fail_bin/ifconfig" <<EOF
#!/bin/sh
case " \$* " in
    *" vtnet1 "*" 10.1.1.2 "*) : > "$d/detach_vtnet2" ;;
esac
if [ -f "$d/detach_vtnet2" ]; then
    if [ "\${1:-}" = "-l" ]; then
        "$MOCK_BIN/ifconfig" -l | tr ' ' '\n' | grep -vx 'vtnet2' | tr '\n' ' '
        printf '\n'
        exit 0
    fi
    if [ "\${1:-}" = "vtnet2" ]; then
        echo "ifconfig: interface vtnet2 does not exist" >&2
        exit 1
    fi
fi
exec "$MOCK_BIN/ifconfig" "\$@"
EOF
    chmod +x "$d/fail_bin/ifconfig"
    : > "$LOG"
    sh "$d/ContextOnly.fail" >/dev/null 2>&1 || { echo "t102d mid-run detach rename failed"; return 1; }
    [ "$(xcount '//interfaces/opt6' "$xml_file")" -eq 0 ] \
        && [ "$(xcount '//interfaces/opt8' "$xml_file")" -eq 0 ] \
        && [ "$(grep -c '\[INFO\].*CHANGED.*Removed vtnet2 → opt6 (198\.51\.100\.5/24; NIC detached during this run)' "$LOG")" -eq 1 ] \
        && ! grep -q 'Renamed ' "$LOG" \
        || { echo "t102d bad detached-rename log: $(grep -E 'Renamed|Removed' "$LOG")"; return 1; }

    # (e) Chain shift of two NICs (opt1 -> opt2 on vtnet2, opt2 -> opt3 on vtnet3):
    #     Intentional limitation: Renamed is logged once per removed XML role node. Here opt1 leaves
    #     config.xml -> 1 Renamed line (vtnet2: opt1 -> opt2); opt2 stays in config.xml (reassigned
    #     in place) -> no Renamed line for vtnet3 (vtnet3 is still logged by description/interface
    #     update); 0 Removed lines.
    setup_sandbox t102e; t4x_nics
    add_iface vtnet3 "02:00:00:00:00:44" UP "" "" ""
    cat > "$d/mnt/context.sh" <<'EOF'
WAN_IF="ETH0"
LAN_IF="ETH1"
ETH0_MAC="02:00:00:00:00:11"
ETH0_IP="10.1.0.1"
ETH0_MASK="255.255.255.0"
ETH1_MAC="02:00:00:00:00:22"
ETH1_IP="10.1.1.1"
ETH1_MASK="255.255.255.0"
ETH2_MAC="02:00:00:00:00:33"
ETH2_IP="198.51.100.5"
ETH2_MASK="255.255.255.0"
ETH2_TYPE="opt1"
ETH3_MAC="02:00:00:00:00:44"
ETH3_IP="198.51.100.6"
ETH3_MASK="255.255.255.0"
ETH3_TYPE="opt2"
EOF
    run_sandbox || { echo "t102e seed failed"; return 1; }
    [ "$(xsel '//interfaces/opt1/if' "$xml_file")" = "vtnet2" ] \
        && [ "$(xsel '//interfaces/opt2/if' "$xml_file")" = "vtnet3" ] \
        || { echo "t102e seed missing opt1/opt2"; return 1; }

    sed -i.bak 's/^ETH2_TYPE="opt1"/ETH2_TYPE="opt2"/; s/^ETH3_TYPE="opt2"/ETH3_TYPE="opt3"/' "$d/mnt/context.sh"
    : > "$LOG"
    run_sandbox || { echo "t102e chain shift failed"; return 1; }
    [ "$(xcount '//interfaces/opt1' "$xml_file")" -eq 0 ] \
        && [ "$(xsel '//interfaces/opt2/if' "$xml_file")" = "vtnet2" ] \
        && [ "$(xsel '//interfaces/opt3/if' "$xml_file")" = "vtnet3" ] \
        && [ "$(grep -c '\[INFO\].*CHANGED.*Renamed vtnet2: opt1 → opt2 (198\.51\.100\.5/24)' "$LOG")" -eq 1 ] \
        && [ "$(grep -c 'Renamed ' "$LOG")" -eq 1 ] \
        && ! grep -q 'Removed ' "$LOG" \
        || { echo "t102e bad chain-shift log: $(grep -E 'Renamed|Removed' "$LOG")"; return 1; }

    # (f) NIC A (vtnet2: opt6 -> opt8) stays while NIC B (vtnet3: planned opt6) detaches mid-run:
    #     _detached_midrun_roles holds opt6 (for vtnet3), but vtnet2 stays under opt8 ->
    #     must log "Renamed vtnet2: opt6 → opt8" (NOT "Removed vtnet2 → opt6"), and
    #     "Removed vtnet3 → opt7 (...; NIC detached during this run)".
    setup_sandbox t102f; t4x_nics
    add_iface vtnet3 "02:00:00:00:00:44" UP "" "" ""
    cat > "$d/mnt/context.sh" <<'EOF'
WAN_IF="ETH0"
LAN_IF="ETH1"
ETH0_MAC="02:00:00:00:00:11"
ETH0_IP="10.1.0.1"
ETH0_MASK="255.255.255.0"
ETH1_MAC="02:00:00:00:00:22"
ETH1_IP="10.1.1.1"
ETH1_MASK="255.255.255.0"
ETH2_MAC="02:00:00:00:00:33"
ETH2_IP="198.51.100.5"
ETH2_MASK="255.255.255.0"
ETH2_TYPE="opt6"
ETH3_MAC="02:00:00:00:00:44"
ETH3_IP="198.51.100.6"
ETH3_MASK="255.255.255.0"
ETH3_TYPE="opt7"
EOF
    run_sandbox || { echo "t102f seed failed"; return 1; }
    [ "$(xsel '//interfaces/opt6/if' "$xml_file")" = "vtnet2" ] \
        && [ "$(xsel '//interfaces/opt7/if' "$xml_file")" = "vtnet3" ] \
        || { echo "t102f seed missing opt6/opt7"; return 1; }

    sed -i.bak 's/^ETH0_IP="10.1.0.1"/ETH0_IP="10.1.0.2"/; s/^ETH2_TYPE="opt6"/ETH2_TYPE="opt8"/; s/^ETH3_TYPE="opt7"/ETH3_TYPE="opt6"/' "$d/mnt/context.sh"
    mkdir -p "$d/fail_bin"
    sed "s|^PATH=|PATH=$d/fail_bin:|" "$d/ContextOnly" > "$d/ContextOnly.fail"
    chmod +x "$d/ContextOnly.fail"
    cat > "$d/fail_bin/ifconfig" <<EOF
#!/bin/sh
case " \$* " in
    *" vtnet0 "*" 10.1.0.2 "*) : > "$d/detach_vtnet3" ;;
esac
if [ -f "$d/detach_vtnet3" ]; then
    if [ "\${1:-}" = "-l" ]; then
        "$MOCK_BIN/ifconfig" -l | tr ' ' '\n' | grep -vx 'vtnet3' | tr '\n' ' '
        printf '\n'
        exit 0
    fi
    if [ "\${1:-}" = "vtnet3" ]; then
        echo "ifconfig: interface vtnet3 does not exist" >&2
        exit 1
    fi
fi
exec "$MOCK_BIN/ifconfig" "\$@"
EOF
    chmod +x "$d/fail_bin/ifconfig"
    : > "$LOG"
    sh "$d/ContextOnly.fail" >/dev/null 2>&1 || { echo "t102f cross-detach rename failed"; return 1; }
    [ "$(xcount '//interfaces/opt6' "$xml_file")" -eq 0 ] \
        && [ "$(xcount '//interfaces/opt7' "$xml_file")" -eq 0 ] \
        && [ "$(xsel '//interfaces/opt8/if' "$xml_file")" = "vtnet2" ] \
        && [ "$(grep -c '\[INFO\].*CHANGED.*Renamed vtnet2: opt6 → opt8 (198\.51\.100\.5/24)' "$LOG")" -eq 1 ] \
        && ! grep -q 'Removed vtnet2 → opt6' "$LOG" \
        && [ "$(grep -c '\[INFO\].*CHANGED.*Removed vtnet3 → opt7 (198\.51\.100\.6/24; NIC detached during this run)' "$LOG")" -eq 1 ] \
        || { echo "t102f bad cross-detach log: $(grep -E 'Renamed|Removed' "$LOG")"; return 1; }
    return 0
}

run_case 102 "rename 085: INFO CHANGED Renamed on optN role change, idle rerun, role swap, detached rename, chain shift" t102

run_cases_wait
echo "SUMMARY: PASS=$PASS_COUNT FAIL=$FAIL_COUNT SKIP=$SKIP_COUNT"
[ "$FAIL_COUNT" -eq 0 ]
