#!/bin/sh
# Stage 0.4.11: event queue lifecycle (PENDING -> INFLIGHT -> ACKNOWLEDGED /
# RETRY_PENDING -> PERMANENT_FAILED), cron-driven queue-runner.sh without new
# devd events, CD-ROM & missing context.sh error classification, PID-reuse
# safe orphan inflight recovery, and SIGKILL crash recovery (18 cases).
set -u

SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
# shellcheck source=tests/lib_common.sh
. "$SCRIPT_DIR/lib_common.sh"
REPO_DIR=$(CDPATH= cd -- "$SCRIPT_DIR/.." && pwd)
SRC_DIR="${PFCTX_SRC_DIR:-$REPO_DIR}"

CONTEXT_ONLY="$SRC_DIR/etc/context.d/ContextOnly"
QUEUE_RUNNER="$SRC_DIR/etc/context.d/modules/queue-runner.sh"
CRON_FILE="$SRC_DIR/etc/cron.d/context"
CHANGEPASS="$SRC_DIR/etc/phpshellsessions/ChangePassTool"
SYNC_CONF="$SRC_DIR/etc/context.d/modules/sync-conf.sh"
RELOAD_IFACE="$SRC_DIR/etc/context.d/modules/reload-iface.sh"
PFCTL_MOD="$SRC_DIR/etc/context.d/modules/pfctl.sh"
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

for req in "$CONTEXT_ONLY" "$CHANGEPASS" "$SYNC_CONF" "$RELOAD_IFACE" "$PFCTL_MOD" "$FIXTURE_XML"; do
    if [ ! -f "$req" ]; then
        report_case "0" "Проверка файлов проекта ($req)" "FAIL" "missing_required_file"
        echo "SUMMARY: PASS=$PASS_COUNT FAIL=$FAIL_COUNT SKIP=$SKIP_COUNT"
        exit 1
    fi
done

TMPDIR_ROOT=$(umask 077 && mktemp -d "${TMPDIR:-/tmp}/pfctx_evq.XXXXXX")
trap 'rm -rf "$TMPDIR_ROOT"' EXIT
export PFCTX_LOGLEVEL_FILE="$TMPDIR_ROOT/loglevel"

MOCK_BIN="$TMPDIR_ROOT/bin"
INC_DIR="$TMPDIR_ROOT/inc"
mkdir -p "$MOCK_BIN" "$INC_DIR"

REAL_MV=$(command -v mv)
REAL_SED=$(command -v sed)
REAL_UNAME=$(command -v uname)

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
function local_user_set($user) { return true; }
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
# One refused no-wait attempt: "flock -n" or "lockf -t 0".
if [ -n "\${MOCK_FLOCK_CONFLICT_ONCE_DIR:-}" ] && [ ! -e "\$MOCK_FLOCK_CONFLICT_ONCE_DIR" ]; then
    _fp=""
    for _fa in "\$@"; do
        if [ "\$_fa" = "-n" ] || { [ "\$_fp" = "-t" ] && [ "\$_fa" = "0" ]; }; then
            mkdir -p "\$MOCK_FLOCK_CONFLICT_ONCE_DIR" 2>/dev/null || true
            exit 75
        fi
        _fp=\$_fa
    done
fi
exec "$T_LOCK_BIN" "\$@"
EOF

cat > "$MOCK_BIN/php" <<EOF
#!/bin/sh
exec "$PHP_REAL" "\$@"
EOF

cat > "$MOCK_BIN/xml" <<EOF
#!/bin/sh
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

cat > "$MOCK_BIN/mv" <<EOF
#!/bin/sh
_mv_last=""
for _mv_a in "\$@"; do _mv_last="\$_mv_a"; done
case "\$_mv_last" in
    *config.xml)
        if [ "\${MOCK_FAIL_MV:-0}" = "1" ]; then
            echo "Simulated mv failure" >&2
            exit 1
        fi
        if [ -n "\${MV_COUNT_FILE:-}" ]; then
            echo 1 >> "\$MV_COUNT_FILE"
        fi
        ;;
esac
exec "$REAL_MV" "\$@"
EOF

cat > "$MOCK_BIN/mount" <<'EOF'
#!/bin/sh
if [ "$#" -eq 0 ]; then
    if [ -n "${MOCK_MNT_STATE:-}" ] && [ -e "$MOCK_MNT_STATE" ] && [ -n "${MOCK_MNT_DIR:-}" ]; then
        echo "cd9660 on $MOCK_MNT_DIR (read-only)"
    fi
    exit 0
fi
if [ -n "${MOUNT_COUNT_FILE:-}" ]; then
    echo 1 >> "$MOUNT_COUNT_FILE"
fi
if [ -n "${MOCK_MOUNT_HOOK:-}" ]; then
    sh -c "$MOCK_MOUNT_HOOK"
fi
if [ "${MOCK_FAIL_MOUNT:-0}" = "1" ]; then
    echo "mount_cd9660: /dev/cd0: Device not configured" >&2
    exit 1
fi
if [ -n "${MOCK_MNT_DIR:-}" ]; then
    mkdir -p "$MOCK_MNT_DIR"
    if [ -n "${MOCK_CD_SOURCE:-}" ] && [ -f "$MOCK_CD_SOURCE/context.sh" ]; then
        cp "$MOCK_CD_SOURCE/context.sh" "$MOCK_MNT_DIR/context.sh"
    fi
    if [ -n "${MOCK_MNT_STATE:-}" ]; then
        : > "$MOCK_MNT_STATE"
    fi
fi
exit 0
EOF

cat > "$MOCK_BIN/umount" <<'EOF'
#!/bin/sh
if [ -n "${UMOUNT_COUNT_FILE:-}" ]; then
    echo 1 >> "$UMOUNT_COUNT_FILE"
fi
if [ -n "${MOCK_MNT_STATE:-}" ]; then
    rm -f "$MOCK_MNT_STATE"
fi
if [ -n "${MOCK_CD_SOURCE:-}" ] && [ -n "${MOCK_MNT_DIR:-}" ]; then
    rm -f "$MOCK_MNT_DIR/context.sh"
fi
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
    cat "${MOCK_HOSTNAME_FILE:-/etc/hostname}"
    exit 0
fi
if [ -n "${MOCK_HOSTNAME_HOOK:-}" ]; then
    sh -c "$MOCK_HOSTNAME_HOOK" sh "$1"
fi
printf '%s\n' "$1" > "$MOCK_HOSTNAME_FILE"
echo "$1" >> "${HOSTNAME_LOG:-/dev/null}"
exit 0
EOF

cat > "$MOCK_BIN/ifconfig" <<'EOF'
#!/bin/sh
_iface_dir="${MOCK_NET_DIR:?}/ifaces"
_order_file="${MOCK_NET_DIR}/if_order"
_prefix_to_mask() {
    case "$1" in
        8)  echo "255.0.0.0" ;;
        16) echo "255.255.0.0" ;;
        24) echo "255.255.255.0" ;;
        25) echo "255.255.255.128" ;;
        26) echo "255.255.255.192" ;;
        27) echo "255.255.255.224" ;;
        28) echo "255.255.255.240" ;;
        29) echo "255.255.255.248" ;;
        30) echo "255.255.255.252" ;;
        32) echo "255.255.255.255" ;;
        *)  echo "$1" ;;
    esac
}
if [ "${1:-}" = "-l" ]; then
    if [ -f "$_order_file" ]; then
        tr '\n' ' ' < "$_order_file" | awk '{$1=$1; print}'
    fi
    exit 0
fi
_dev="${1:-}"
[ -n "$_dev" ] || exit 1
_f="$_iface_dir/$_dev"
if [ "$#" -eq 1 ]; then
    [ -f "$_f" ] || exit 1
    _flags=$(sed -n 's/^FLAGS=//p' "$_f" | head -n 1)
    _descr=$(sed -n 's/^DESCR=//p' "$_f" | head -n 1)
    _mac=$(sed -n 's/^MAC=//p' "$_f" | head -n 1)
    printf '%s: flags=8843<%s>\n' "$_dev" "${_flags:-UP,BROADCAST,RUNNING}"
    [ -n "$_descr" ] && printf '\tdescription: %s\n' "$_descr"
    [ -n "$_mac" ] && printf '\tether %s\n' "$_mac"
    grep '^IP=' "$_f" | while IFS='=' read -r _k _val; do
        _ip="${_val%%|*}"; _mk="${_val#*|}"
        printf '\tinet %s netmask %s\n' "$_ip" "$_mk"
    done
    exit 0
fi
[ -f "$_f" ] || exit 1
echo "ifconfig $*" >> "${IFACE_LOG:-/dev/null}"
_hook_res=0
if [ -n "${MOCK_IFACE_WRITE_HOOK:-}" ]; then
    sh -c "$MOCK_IFACE_WRITE_HOOK" sh "$@" || _hook_res=$?
    [ "$_hook_res" -eq 0 ] || exit "$_hook_res"
fi
shift
_op="" _ip="" _mask="" _descr="" _set_descr=0 _mac=""
while [ "$#" -gt 0 ]; do
    case "$1" in
        inet)
            _ip="${2:-}"
            case "$_ip" in
                */*) _mask=$(_prefix_to_mask "${_ip#*/}"); _ip="${_ip%%/*}" ;;
            esac
            shift 2 ;;
        netmask) _mask="${2:-}"; shift 2 ;;
        alias) [ -z "$_op" ] && _op="alias"; shift ;;
        -alias|delete) _op="del_alias"; shift ;;
        description) _set_descr=1; _descr="${2:-}"; shift 2 ;;
        ether) _mac="${2:-}"; shift 2 ;;
        up)
            _tmp="${_f}.tmp.$$"
            awk '{if(/^FLAGS=/){print "FLAGS=UP,BROADCAST,RUNNING"}else{print}}' "$_f" > "$_tmp" && /bin/mv "$_tmp" "$_f"
            shift ;;
        *) shift ;;
    esac
done
[ -n "$_ip" ] && [ -z "$_mask" ] && _mask="255.255.255.0"
if [ "$_op" = "del_alias" ] && [ -n "$_ip" ]; then
    _tmp="${_f}.tmp.$$"
    awk -v tip="$_ip" '!(/^IP=/ && index($0, "IP=" tip "|")==1)' "$_f" > "$_tmp" && /bin/mv "$_tmp" "$_f"
elif [ "$_op" = "alias" ] && [ -n "$_ip" ]; then
    _tmp="${_f}.tmp.$$"
    { grep -v "^IP=${_ip}|" "$_f" || true; printf 'IP=%s|%s\n' "$_ip" "$_mask"; } > "$_tmp" && /bin/mv "$_tmp" "$_f"
elif [ -n "$_ip" ]; then
    _tmp="${_f}.tmp.$$"
    { grep -v '^IP=' "$_f" | head -n 100 | awk '!/^IP=/'; printf 'IP=%s|%s\n' "$_ip" "$_mask"; } > "$_tmp"
    # preserve aliases beyond primary
    awk '/^IP=/{c++; if(c>1) print}' "$_f" >> "$_tmp"
    /bin/mv "$_tmp" "$_f"
fi
if [ "$_set_descr" -eq 1 ]; then
    _tmp="${_f}.tmp.$$"
    if grep -q '^DESCR=' "$_f"; then
        awk -v d="$_descr" '{if(/^DESCR=/){print "DESCR=" d}else{print}}' "$_f" > "$_tmp" && /bin/mv "$_tmp" "$_f"
    else
        cat "$_f" > "$_tmp"; printf 'DESCR=%s\n' "$_descr" >> "$_tmp"; /bin/mv "$_tmp" "$_f"
    fi
fi
if [ -n "$_mac" ]; then
    _tmp="${_f}.tmp.$$"
    awk -v m="$_mac" '{if(/^MAC=/){print "MAC=" m}else{print}}' "$_f" > "$_tmp" && /bin/mv "$_tmp" "$_f"
fi
exit 0
EOF

cat > "$MOCK_BIN/netstat" <<'EOF'
#!/bin/sh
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
_rf="${MOCK_ROUTES_FILE:?}"
if [ -n "${MOCK_ROUTE_HOOK:-}" ]; then
    sh -c "$MOCK_ROUTE_HOOK" sh "$@"
fi
echo "route $*" >> "${ROUTE_LOG:-/dev/null}"
if [ "${1:-}" = "delete" ] && [ "${2:-}" = "default" ]; then
    _tmp="${_rf}.tmp.$$"
    grep -v '^default[[:space:]]' "$_rf" > "$_tmp" || true
    /bin/mv "$_tmp" "$_rf"
    exit 0
fi
if [ "${1:-}" = "add" ] && [ "${2:-}" = "default" ] && [ -n "${3:-}" ]; then
    _gw="$3"
    _tmp="${_rf}.tmp.$$"
    {
        printf 'default\t%s\twan\n' "$_gw"
        grep -v '^default[[:space:]]' "$_rf" || true
    } > "$_tmp" && /bin/mv "$_tmp" "$_rf"
    if [ -n "${MOCK_POST_ROUTE_HOOK:-}" ]; then
        sh -c "$MOCK_POST_ROUTE_HOOK" sh "$@"
    fi
    exit 0
fi
exit 0
EOF

cat > "$MOCK_BIN/pfSsh.php" <<EOF
#!/bin/sh
if [ "\${1:-}" = "playback" ] && [ "\${2:-}" = "restartallwan" ]; then
    if [ -n "\${RESTART_COUNT_FILE:-}" ]; then
        echo 1 >> "\$RESTART_COUNT_FILE"
    fi
    if [ -n "\${MOCK_RESTART_HOOK:-}" ]; then
        sh -c "\$MOCK_RESTART_HOOK"
    fi
    exit 0
fi
"$PHP_REAL" -d "include_path=$INC_DIR" "$INC_DIR/pfSsh_runner.php" "\$@"
EOF

cat > "$MOCK_BIN/rc.reload_all" <<'EOF'
#!/bin/sh
if [ -n "${RELOAD_ALL_COUNT_FILE:-}" ]; then
    echo 1 >> "$RELOAD_ALL_COUNT_FILE"
fi
exit 0
EOF

cat > "$MOCK_BIN/pfctl" <<'EOF'
#!/bin/sh
echo "pfctl $*" >> "${PFCTL_LOG:-/dev/null}"
_pfs="${MOCK_PFCTL_STATE_FILE:-}"
if [ "${1:-}" = "-s" ] && [ "${2:-}" = "info" ]; then
    _st="Enabled"
    [ -n "$_pfs" ] && [ -f "$_pfs" ] && _st=$(cat "$_pfs")
    echo "Status: $_st"
    exit 0
fi
if [ "${1:-}" = "-d" ] && [ -n "$_pfs" ]; then
    echo "Disabled" > "$_pfs"
elif [ "${1:-}" = "-e" ] && [ -n "$_pfs" ]; then
    echo "Enabled" > "$_pfs"
fi
exit 0
EOF

chmod +x "$MOCK_BIN"/*
# The hash tools ContextOnly needs, by absolute path: pfSense keeps md5/md5sum/sha256 in /sbin, which the
# sandbox PATH ($MOCK_BIN:$T_SYS_PATH) never contains.
if ! t_hash_tools_install "$MOCK_BIN"; then
    report_case "0" "Подготовка песочницы (md5/sha256 в MOCK_BIN)" "FAIL" "hash_tools_install_failed"
    echo "SUMMARY: PASS=$PASS_COUNT FAIL=$FAIL_COUNT SKIP=$SKIP_COUNT"
    exit 1
fi
export PATH="$MOCK_BIN:$PATH"

file_md5() { "$REAL_MD5SUM" "$1" | awk '{print $1}'; }
xsel() { "$REAL_XMLSTARLET" sel -t -v "$1" "$2"; }
count_lines() { if [ -f "$1" ]; then wc -l < "$1" | awk '{print $1}'; else echo 0; fi; }
run_lock_free() { t_lock_try "$PFCTX_RUN_LOCK"; }
cur_default_gw() { awk '/^default[[:space:]]/{print $2; exit}' "$MOCK_ROUTES_FILE" 2>/dev/null; }
cur_hostname() { cat "$MOCK_HOSTNAME_FILE" 2>/dev/null; }
iface_primary_ip() { sed -n 's/^IP=\([^|]*\)|.*/\1/p' "$MOCK_NET_DIR/ifaces/$1" 2>/dev/null | head -n 1; }

add_iface() {
    _ai_if="$1"; _ai_mac="$2"; _ai_fl="$3"; _ai_des="$4"
    _ai_ip="${5:-}"; _ai_mask="${6:-}"
    printf '%s\n' "$_ai_if" >> "$MOCK_NET_DIR/if_order"
    {
        printf 'MAC=%s\n' "$_ai_mac"
        printf 'FLAGS=%s\n' "$_ai_fl"
        printf 'DESCR=%s\n' "$_ai_des"
        [ -n "$_ai_ip" ] && printf 'IP=%s|%s\n' "$_ai_ip" "$_ai_mask"
    } > "$MOCK_NET_DIR/ifaces/$_ai_if"
}

build_xml() {
    h=$("$PHP_REAL" -r 'echo password_hash("initial_password", PASSWORD_BCRYPT);')
    sed "s|__BCRYPT_HASH__|$h|" "$FIXTURE_XML" | awk '/<\/pfsense>/{print "  <revision><time>1000</time><description>old</description><username>init</username></revision>"} {print}' > "$1"
}

reset_env() {
    for v in MOCK_FLOCK_CONFLICT_ONCE_DIR MOCK_FAIL_MV MOCK_FAIL_MOUNT MOCK_MOUNT_HOOK \
             MOCK_CD_SOURCE MOCK_HOSTNAME_HOOK MOCK_IFACE_WRITE_HOOK MOCK_ROUTE_HOOK MOCK_POST_ROUTE_HOOK \
             MOCK_RESTART_HOOK PFCTX_EVENT_TYPE PFCTX_MAX_RERUNS PFCTX_RERUN_COUNT \
             PFCTX_MAX_RETRIES PFCTX_RETRY_BASE_DELAY PFCTX_RETRY_MAX_DELAY \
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
    mkdir -p "$d/backup" "$d/tmp" "$d/mnt" "$d/cd_source" "$d/modules" "$d/events" "$d/net/ifaces"
    reset_env
    xml_file="$d/config.xml"
    LOG="$d/ctx.log"
    PID="$d/net.pid"
    build_xml "$xml_file"
    : > "$LOG"
    : > "$d/firstboot"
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
    export PFCTX_APPLY_PENDING_FILE="$d/pfcontext.apply.pending"
    export MOCK_XML_FILE="$xml_file"
    export MOCK_NET_DIR="$d/net"
    export MOCK_HOSTNAME_FILE="$d/net/hostname"
    export MOCK_ROUTES_FILE="$d/net/routes"
    export MOCK_MNT_DIR="$d/mnt"
    export MOCK_MNT_STATE="$d/mnt.mounted"
    export CTX_RUN_COUNT_FILE="$d/ctx.cnt"
    export MOUNT_COUNT_FILE="$d/mount.cnt"
    export UMOUNT_COUNT_FILE="$d/umount.cnt"
    export MV_COUNT_FILE="$d/mv.cnt"
    export RESTART_COUNT_FILE="$d/restart.cnt"
    export RELOAD_ALL_COUNT_FILE="$d/reload_all.cnt"
    export IFACE_LOG="$d/iface.log"
    export ROUTE_LOG="$d/route.log"
    export HOSTNAME_LOG="$d/hostname.log"
    export PFCTL_LOG="$d/pfctl.log"
    export MOCK_PFCTL_STATE_FILE="$d/pfctl.state"
    echo "Enabled" > "$MOCK_PFCTL_STATE_FILE"
    : > "$CTX_RUN_COUNT_FILE"; : > "$MOUNT_COUNT_FILE"; : > "$UMOUNT_COUNT_FILE"
    : > "$MV_COUNT_FILE"; : > "$RESTART_COUNT_FILE"; : > "$RELOAD_ALL_COUNT_FILE"
    : > "$IFACE_LOG"; : > "$ROUTE_LOG"; : > "$HOSTNAME_LOG"; : > "$PFCTL_LOG"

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
        "$CONTEXT_ONLY" > "$d/ContextOnly.real"
    cat > "$d/ContextOnly" <<EOF
#!/bin/sh
echo 1 >> "$CTX_RUN_COUNT_FILE"
exec sh "$d/ContextOnly.real" "\$@"
EOF
    chmod +x "$d/ContextOnly" "$d/ContextOnly.real"
}

run_sandbox() {
    sh "$d/ContextOnly"
}

run_queue() {
    [ -x "$d/modules/queue-runner.sh" ] || return 127
    sh "$d/modules/queue-runner.sh"
}

# ---------------------------------------------------------------- 1
# Automatic queue processing without any new devd event
t01() {
    setup_sandbox t01
    [ -f "$CRON_FILE" ] && grep -q 'queue-runner.sh' "$CRON_FILE" || return 1
    cat > "$d/mnt/context.sh" <<'EOF'
SET_HOSTNAME="auto-queue-01"
EOF
    printf 'state=PENDING\ntype=cdrom\npid=501\ncreated_at=100\nattempts=0\nnext_retry_at=0\n' > "$PFCTX_EVENT_DIR/ev.100.501.0"
    run_queue || return 1
    [ "$(count_lines "$CTX_RUN_COUNT_FILE")" -eq 1 ] \
        && [ "$(cur_hostname)" = "auto-queue-01" ] \
        && [ "$(xsel '//system/hostname' "$xml_file")" = "auto-queue-01" ] \
        && [ "$(ev_count -name 'ev.*' -o -name 'inflight.*' -o -name 'retry.*')" -eq 0 ] \
        && run_lock_free
}

# ---------------------------------------------------------------- 2
# Automatic queue recovery after PFCTX_MAX_RERUNS is reached
t02() {
    setup_sandbox t02
    cat > "$d/mnt/context.sh" <<'EOF'
SET_HOSTNAME="max-rerun-init"
EOF
    export PFCTX_MAX_RERUNS=1
    export MOCK_HOSTNAME_HOOK="n=0; [ -f '$d/hn.cnt' ] && n=\$(cat '$d/hn.cnt'); n=\$((n+1)); echo \$n > '$d/hn.cnt'; if [ \"\$n\" -le 2 ]; then printf 'SET_HOSTNAME=\"after-max-rerun-02\"\n' > '$d/mnt/context.sh'; printf 'state=PENDING\ntype=cdrom\npid=777\n' > '$PFCTX_EVENT_DIR/ev.test.'\$n; fi"
    run_sandbox || return 1
    [ "$(ev_count -name 'ev.*')" -ge 1 ] || return 1
    unset MOCK_HOSTNAME_HOOK
    run_queue || return 1
    [ "$(cur_hostname)" = "after-max-rerun-02" ] \
        && [ "$(xsel '//system/hostname' "$xml_file")" = "after-max-rerun-02" ] \
        && [ "$(ev_count -name 'ev.*' -o -name 'inflight.*')" -eq 0 ] \
        && run_lock_free
}

# ---------------------------------------------------------------- 3
# Orphaned inflight.* recovery AND safety against PID reuse
t03() {
    setup_sandbox t03
    sleep 30 >/dev/null 2>&1 &
    reused_pid=$!
    cat > "$d/mnt/context.sh" <<'EOF'
SET_HOSTNAME="orphan-pid-reuse-03"
EOF
    printf 'state=INFLIGHT\ntype=cdrom\npid=303\nowner_pid=%s\nowner_run_id=99.old\nclaimed_at=50\nattempts=0\n' "$reused_pid" > "$PFCTX_EVENT_DIR/inflight.${reused_pid}.0.0"
    rc=0; run_queue || rc=$?
    alive_after=0
    kill -0 "$reused_pid" 2>/dev/null && alive_after=1
    kill "$reused_pid" 2>/dev/null || true
    wait "$reused_pid" 2>/dev/null || true
    [ "$rc" -eq 0 ] && [ "$alive_after" -eq 1 ] \
        && [ "$(cur_hostname)" = "orphan-pid-reuse-03" ] \
        && [ "$(ev_count -name 'inflight.*' -o -name 'ev.*')" -eq 0 ] \
        && grep -qi 'orphan' "$LOG" \
        && run_lock_free
}

# ---------------------------------------------------------------- 4
# Reprocessing after SIGKILL: (a) mid-run, (b) after config.xml save before ack
t04() {
    # (a) SIGKILL after claim, before commit
    setup_sandbox t04a
    cat > "$d/mnt/context.sh" <<'EOF'
SET_HOSTNAME="sigkill-mid-04a"
EOF
    printf 'state=PENDING\ntype=manual\npid=401\n' > "$PFCTX_EVENT_DIR/ev.401.0"
    export MOCK_HOSTNAME_HOOK="if [ ! -e '$d/killed_once' ]; then : > '$d/killed_once'; echo \"\$PPID\" > '$d/kill.pid'; _bi=0; while [ ! -e '$d/stop_kill' ] && [ \"\$_bi\" -lt 100 ]; do sleep 0.05; _bi=\$((\$_bi + 1)); done; fi"
    sh "$d/ContextOnly" &
    pa=$!
    wait_for_file "$d/killed_once" || return 1
    kill -KILL "$pa"; : > "$d/stop_kill"; wait "$pa" 2>/dev/null || true
    t_lock_wait 5 "$PFCTX_RUN_LOCK" || return 1
    [ "$(ev_count -name 'inflight.*')" -ge 1 ] || return 1
    unset MOCK_HOSTNAME_HOOK
    run_queue || return 1
    [ "$(cur_hostname)" = "sigkill-mid-04a" ] \
        && [ "$(xsel '//system/hostname' "$xml_file")" = "sigkill-mid-04a" ] \
        && [ "$(ev_count -name 'ev.*' -o -name 'inflight.*')" -eq 0 ] || return 1

    # (b) SIGKILL after config.xml updated, inside restartallwan, BEFORE _ctx_ack_claimed_events
    setup_sandbox t04b
    add_iface re0 "02:00:00:00:00:11" UP "WAN" "10.0.0.10" "255.255.255.0"
    echo "add" > "$PID"
    cat > "$d/mnt/context.sh" <<'EOF'
SET_HOSTNAME="sigkill-post-commit-04b"
ETH0_MAC="02:00:00:00:00:11"
ETH0_IP="203.0.113.44"
ETH0_MASK="255.255.255.0"
ETH0_TYPE="wan"
EOF
    printf 'state=PENDING\ntype=ifattach\npid=402\n' > "$PFCTX_EVENT_DIR/ev.402.0"
    export MOCK_RESTART_HOOK="if [ ! -e '$d/killed_post' ]; then : > '$d/killed_post'; _bi=0; while [ ! -e '$d/stop_kill' ] && [ \"\$_bi\" -lt 100 ]; do sleep 0.05; _bi=\$((\$_bi + 1)); done; fi"
    sh "$d/ContextOnly" &
    pb=$!
    wait_for_file "$d/killed_post" || return 1
    kill -KILL "$pb"; : > "$d/stop_kill"; wait "$pb" 2>/dev/null || true
    t_lock_wait 5 "$PFCTX_RUN_LOCK" || return 1
    [ "$(count_lines "$MV_COUNT_FILE")" -eq 1 ] && [ "$(ev_count -name 'inflight.*')" -ge 1 ] || return 1
    unset MOCK_RESTART_HOOK
    mv_before=$(count_lines "$MV_COUNT_FILE")
    rst_before=$(count_lines "$RESTART_COUNT_FILE")
    run_queue || return 1
    [ "$(cur_hostname)" = "sigkill-post-commit-04b" ] \
        && [ "$(count_lines "$MV_COUNT_FILE")" -eq "$mv_before" ] \
        && [ "$(count_lines "$RESTART_COUNT_FILE")" -eq $((rst_before + 1)) ] \
        && [ "$(ev_count -name 'ev.*' -o -name 'inflight.*' -o -name 'retry.*')" -eq 0 ] \
        && run_lock_free
}

# ---------------------------------------------------------------- 5
# Temporary CD-ROM unavailability (mount failure) -> RETRY_PENDING -> auto recover
t05() {
    setup_sandbox t05
    before_md5=$(file_md5 "$xml_file")
    export PFCTX_NOW_EPOCH=1000
    export PFCTX_RETRY_BASE_DELAY=60
    export MOCK_FAIL_MOUNT=1
    cat > "$d/cd_source/context.sh" <<'EOF'
SET_HOSTNAME="cdrom-restored-05"
EOF
    export MOCK_CD_SOURCE="$d/cd_source"
    rc=0; run_sandbox || rc=$?
    [ "$rc" -eq 1 ] \
        && [ "$(file_md5 "$xml_file")" = "$before_md5" ] \
        && [ "$(ev_count -name 'retry.*')" -eq 1 ] || return 1
    rfile=$(find "$PFCTX_EVENT_DIR" -maxdepth 1 -name 'retry.*' | head -n 1)
    grep -q '^state=RETRY_PENDING$' "$rfile" \
        && grep -q '^last_error_reason=cdrom_mount_failed$' "$rfile" \
        && grep -q 'Event transitioned to RETRY_PENDING' "$LOG" || return 1
    # Fix mount failure & advance epoch past retry delay
    unset MOCK_FAIL_MOUNT
    export PFCTX_NOW_EPOCH=1100
    run_queue || return 1
    [ "$(cur_hostname)" = "cdrom-restored-05" ] \
        && [ "$(xsel '//system/hostname' "$xml_file")" = "cdrom-restored-05" ] \
        && [ "$(ev_count -name 'ev.*' -o -name 'inflight.*' -o -name 'retry.*')" -eq 0 ] \
        && run_lock_free
}

# ---------------------------------------------------------------- 6
# Missing context.sh initially -> RETRY_PENDING + umount -> later appears -> applied
t06() {
    setup_sandbox t06
    rm -f "$d/mnt/context.sh"
    before_md5=$(file_md5 "$xml_file")
    export PFCTX_NOW_EPOCH=2000
    export PFCTX_RETRY_BASE_DELAY=60
    rc=0; run_sandbox || rc=$?
    [ "$rc" -eq 1 ] \
        && [ "$(count_lines "$UMOUNT_COUNT_FILE")" -ge 1 ] \
        && [ "$(file_md5 "$xml_file")" = "$before_md5" ] \
        && [ "$(ev_count -name 'retry.*')" -eq 1 ] || return 1
    rfile=$(find "$PFCTX_EVENT_DIR" -maxdepth 1 -name 'retry.*' | head -n 1)
    grep -q '^last_error_reason=context_sh_missing$' "$rfile" || return 1
    cat > "$d/mnt/context.sh" <<'EOF'
SET_HOSTNAME="context-appeared-06"
EOF
    export PFCTX_NOW_EPOCH=2100
    run_queue || return 1
    [ "$(cur_hostname)" = "context-appeared-06" ] \
        && [ "$(xsel '//system/hostname' "$xml_file")" = "context-appeared-06" ] \
        && [ "$(ev_count -name 'retry.*' -o -name 'inflight.*')" -eq 0 ] \
        && run_lock_free
}

# ---------------------------------------------------------------- 7
# config.xml lock timeout -> retain snapshot + RETRY_PENDING -> retry succeeds once unlocked
t07() {
    setup_sandbox t07
    add_iface re0 "02:00:00:00:00:11" UP "WAN" "10.0.0.10" "255.255.255.0"
    cat > "$d/mnt/context.sh" <<'EOF'
SET_HOSTNAME="lock-recovered-07"
EOF
    export PFCTX_LOCK_TIMEOUT=1
    export PFCTX_NOW_EPOCH=3000
    export PFCTX_RETRY_BASE_DELAY=60
    # The holder keeps config.lock until the case releases it (cfg_unlock): the run must meet a held
    # lock from start to end however slow it is (lock.sh counts its timeout in polls, and on a loaded
    # host a poll can take far longer than 50 ms). 120 s only bounds an orphan.
    "$PHP_REAL" -r '
        $fp = fopen($argv[1], "c+");
        flock($fp, LOCK_EX);
        file_put_contents($argv[2], "1");
        $t0 = time();
        while (!file_exists($argv[3]) && time() - $t0 < 120) { usleep(50000); }
        flock($fp, LOCK_UN); fclose($fp);
    ' "$PFCTX_CONFIG_LOCK" "$d/cfg_locked" "$d/cfg_unlock" &
    lpid=$!
    wait_for_file "$d/cfg_locked" 1200 || { kill "$lpid" 2>/dev/null; return 1; }
    before_md5=$(file_md5 "$xml_file")
    rc=0; run_sandbox || rc=$?
    _t07_held=0; kill -0 "$lpid" 2>/dev/null || _t07_held=1
    : > "$d/cfg_unlock"
    wait "$lpid" 2>/dev/null || true
    [ "$_t07_held" -eq 0 ] || { echo "config.lock holder ended before the run did"; return 1; }
    rfile=$(find "$PFCTX_EVENT_DIR" -maxdepth 1 -name 'retry.*' | head -n 1)
    [ "$rc" -eq 1 ] && [ "$(file_md5 "$xml_file")" = "$before_md5" ] \
        && [ -n "$rfile" ] \
        && grep -Fxq 'HOSTNAME|old-host|lock-recovered-07' "$TMPDIR"/pfctx_net.*/journal \
        && grep -q '^last_error_reason=config_lock_timeout$' "$rfile" || return 1
    export PFCTX_NOW_EPOCH=3100
    run_queue || return 1
    [ "$(cur_hostname)" = "lock-recovered-07" ] \
        && [ "$(xsel '//system/hostname' "$xml_file")" = "lock-recovered-07" ] \
        && [ "$(ev_count -name 'ev.*' -o -name 'retry.*' -o -name 'inflight.*' -o -name 'failed.*')" -eq 0 ] \
        && run_lock_free
}

# ---------------------------------------------------------------- 8
# Retry backoff respected: early queue-runner skips, after next_retry_at succeeds
t08() {
    setup_sandbox t08
    cat > "$d/mnt/context.sh" <<'EOF'
SET_HOSTNAME="backoff-host-08"
EOF
    export PFCTX_NOW_EPOCH=4000
    export PFCTX_RETRY_BASE_DELAY=60
    export MOCK_FAIL_MV=1
    rc=0; run_sandbox || rc=$?
    [ "$rc" -eq 1 ] && [ "$(ev_count -name 'retry.*')" -eq 1 ] || return 1
    rfile_orig=$(find "$PFCTX_EVENT_DIR" -maxdepth 1 -name 'retry.*' | head -n 1)
    grep -q '^attempts=1$' "$rfile_orig" || return 1
    # A failing direct devd run during backoff must NOT absorb or burn attempts on non-due rfile_orig
    export PFCTX_NOW_EPOCH=4020
    rc_mid=0; PFCTX_EVENT_TYPE=ifattach sh "$d/ContextOnly" || rc_mid=$?
    [ "$rc_mid" -eq 1 ] && [ -f "$rfile_orig" ] && grep -q '^attempts=1$' "$rfile_orig" || return 1
    unset MOCK_FAIL_MV
    : > "$CTX_RUN_COUNT_FILE"
    # Too early (epoch 4020 < next_retry_at 4060): queue-runner must NOT run ContextOnly
    run_queue || return 1
    [ "$(count_lines "$CTX_RUN_COUNT_FILE")" -eq 0 ] && [ -f "$rfile_orig" ] || return 1
    # The first retry is due at 4060. The ifattach failure at 4020 is due at 4080.
    rfile_later=$(find "$PFCTX_EVENT_DIR" -maxdepth 1 -name 'retry.*' ! -path "$rfile_orig" | head -n 1)
    [ -n "$rfile_later" ] && grep -q '^next_retry_at=4080$' "$rfile_later" || return 1
    export PFCTX_NOW_EPOCH=4070
    run_queue || return 1
    [ "$(count_lines "$CTX_RUN_COUNT_FILE")" -eq 1 ] \
        && [ "$(cur_hostname)" = "backoff-host-08" ] \
        && [ "$(xsel '//system/hostname' "$xml_file")" = "backoff-host-08" ] \
        && [ ! -e "$rfile_orig" ] && [ -f "$rfile_later" ] \
        && [ "$(ev_count -name 'retry.*' -o -name 'inflight.*')" -eq 1 ] || return 1
    applied_hash=$(file_md5 "$xml_file")
    export PFCTX_NOW_EPOCH=4080
    run_queue || return 1
    [ "$(count_lines "$CTX_RUN_COUNT_FILE")" -eq 2 ] \
        && [ "$(file_md5 "$xml_file")" = "$applied_hash" ] \
        && [ "$(cur_hostname)" = "backoff-host-08" ] \
        && [ "$(ev_count -name 'ev.*' -o -name 'retry.*' -o -name 'inflight.*' -o -name 'failed.*')" -eq 0 ] \
        && run_lock_free
}

# ---------------------------------------------------------------- 9
# Permanent errors do NOT infinite-loop; new valid event clears stale failed.*
t09() {
    # (a) Direct PERMANENT validation error -> failed.*, 3x queue-runner = 0 runs
    setup_sandbox t09a
    cat > "$d/mnt/context.sh" <<'EOF'
WAN_GATEWAY="999.999.999.999"
SET_HOSTNAME="bad-gw-09"
EOF
    rc=0; run_sandbox || rc=$?
    [ "$rc" -eq 1 ] && [ "$(ev_count -name 'failed.*')" -eq 1 ] \
        && [ "$(ev_count -name 'ev.*' -o -name 'inflight.*' -o -name 'retry.*')" -eq 0 ] || return 1
    ffile=$(find "$PFCTX_EVENT_DIR" -maxdepth 1 -name 'failed.*' | head -n 1)
    grep -q '^state=PERMANENT_FAILED$' "$ffile" \
        && grep -q 'Event transitioned to PERMANENT_FAILED' "$LOG" || return 1
    : > "$CTX_RUN_COUNT_FILE"
    run_queue && run_queue && run_queue || return 1
    [ "$(count_lines "$CTX_RUN_COUNT_FILE")" -eq 0 ] || return 1
    # New valid context clears failed.*
    cat > "$d/mnt/context.sh" <<'EOF'
SET_HOSTNAME="valid-after-perm-09"
EOF
    printf 'state=PENDING\ntype=cdrom\npid=909\n' > "$PFCTX_EVENT_DIR/ev.909.0"
    run_queue || return 1
    [ "$(cur_hostname)" = "valid-after-perm-09" ] \
        && [ "$(ev_count -name 'failed.*' -o -name 'ev.*')" -eq 0 ] || return 1

    # (b) Exhausting PFCTX_MAX_RETRIES on repeated transient mount failure -> failed.*, no infinite loop
    setup_sandbox t09b
    export PFCTX_MAX_RETRIES=3
    export PFCTX_RETRY_BASE_DELAY=60
    export MOCK_FAIL_MOUNT=1
    export PFCTX_NOW_EPOCH=5000
    rc=0; run_sandbox || rc=$?   # attempt 1 -> retry (next=5060)
    [ "$rc" -eq 1 ] || return 1
    export PFCTX_NOW_EPOCH=5100
    rc=0; run_queue || rc=$?     # attempt 2 -> retry (next=5220)
    [ "$rc" -eq 1 ] || return 1
    export PFCTX_NOW_EPOCH=5300
    rc=0; run_queue || rc=$?     # attempt 3 == MAX_RETRIES -> PERMANENT_FAILED (failed.*)
    [ "$rc" -eq 1 ] \
        && [ "$(ev_count -name 'failed.*')" -eq 1 ] \
        && [ "$(ev_count -name 'retry.*' -o -name 'inflight.*')" -eq 0 ] || return 1
    : > "$CTX_RUN_COUNT_FILE"
    export PFCTX_NOW_EPOCH=9999
    run_queue && run_queue || return 1
    [ "$(count_lines "$CTX_RUN_COUNT_FILE")" -eq 0 ]
}

# ---------------------------------------------------------------- 10
# Background check on empty queue -> 0 ContextOnly runs, 0 log writes, 0 created files
t10() {
    setup_sandbox t10
    rmdir "$PFCTX_EVENT_DIR"
    log_before=$(count_lines "$LOG")
    run_queue || return 1
    [ ! -d "$PFCTX_EVENT_DIR" ] \
        && [ "$(count_lines "$CTX_RUN_COUNT_FILE")" -eq 0 ] \
        && [ "$(count_lines "$LOG")" -eq "$log_before" ] || return 1
    mkdir -p "$PFCTX_EVENT_DIR"
    run_queue || return 1
    [ "$(count_lines "$CTX_RUN_COUNT_FILE")" -eq 0 ] \
        && [ "$(count_lines "$LOG")" -eq "$log_before" ] \
        && [ "$(ev_count -mindepth 1)" -eq 0 ]
}

# ---------------------------------------------------------------- 11
# Background check when pfcontext.lock is busy -> 0 ContextOnly launches, 0 new events
t11() {
    setup_sandbox t11
    cat > "$d/mnt/context.sh" <<'EOF'
SET_HOSTNAME="busy-bg-11"
EOF
    printf 'state=PENDING\ntype=cdrom\npid=111\n' > "$PFCTX_EVENT_DIR/ev.111.0"
    export MOCK_HOSTNAME_HOOK="if mkdir '$d/hold_once' 2>/dev/null; then : > '$d/a_held'; while [ ! -e '$d/a_go' ]; do sleep 0.05; done; fi"
    ( sh "$d/ContextOnly"; echo $? > "$d/a.rc" ) &
    pa=$!
    wait_for_file "$d/a_held" || { : > "$d/a_go"; wait "$pa" 2>/dev/null; return 1; }
    cnt_during_before=$(count_lines "$CTX_RUN_COUNT_FILE")
    ev_during_before=$(find "$PFCTX_EVENT_DIR" -maxdepth 1 -type f | wc -l | awk '{print $1}')
    run_queue && run_queue && run_queue || { : > "$d/a_go"; wait "$pa" 2>/dev/null; return 1; }
    cnt_during_after=$(count_lines "$CTX_RUN_COUNT_FILE")
    ev_during_after=$(find "$PFCTX_EVENT_DIR" -maxdepth 1 -type f | wc -l | awk '{print $1}')
    : > "$d/a_go"
    wait "$pa" 2>/dev/null || true
    [ "$cnt_during_after" -eq "$cnt_during_before" ] \
        && [ "$ev_during_after" -eq "$ev_during_before" ] \
        && [ "$(cat "$d/a.rc")" -eq 0 ] \
        && [ "$(ev_count -name 'ev.*' -o -name 'inflight.*')" -eq 0 ]
}

# ---------------------------------------------------------------- 12
# No self-generation of events on busy lock under PFCTX_NO_ENQUEUE_ON_BUSY=1
t12() {
    setup_sandbox t12
    cat > "$d/mnt/context.sh" <<'EOF'
SET_HOSTNAME="no-self-gen-12"
EOF
    export MOCK_HOSTNAME_HOOK="if mkdir '$d/hold_once' 2>/dev/null; then : > '$d/a_held'; while [ ! -e '$d/a_go' ]; do sleep 0.05; done; fi"
    ( sh "$d/ContextOnly"; echo $? > "$d/a.rc" ) &
    pa=$!
    wait_for_file "$d/a_held" || { : > "$d/a_go"; wait "$pa" 2>/dev/null; return 1; }
    PFCTX_NO_ENQUEUE_ON_BUSY=1 PFCTX_EVENT_TYPE=queue_runner sh "$d/ContextOnly" >/dev/null 2>&1
    rc_direct=$?
    ev_during=$(find "$PFCTX_EVENT_DIR" -maxdepth 1 -type f | wc -l | awk '{print $1}')
    : > "$d/a_go"
    wait "$pa" 2>/dev/null || true
    [ "$rc_direct" -eq 75 ] && [ "$ev_during" -eq 0 ] && [ "$(cat "$d/a.rc")" -eq 0 ] \
        && [ "$(ev_count -mindepth 1)" -eq 0 ]
}

# ---------------------------------------------------------------- 13
# New event arriving during deferred queue processing -> picked up cleanly with latest context
t13() {
    setup_sandbox t13
    cat > "$d/mnt/context.sh" <<'EOF'
SET_HOSTNAME="v1-during-queue-13"
EOF
    printf 'state=PENDING\ntype=manual\npid=130\n' > "$PFCTX_EVENT_DIR/ev.130.0"
    export MOCK_HOSTNAME_HOOK="if mkdir '$d/hold_once' 2>/dev/null; then : > '$d/q_held'; while [ ! -e '$d/q_go' ]; do sleep 0.05; done; fi"
    ( sh "$d/modules/queue-runner.sh"; echo $? > "$d/q.rc" ) &
    pq=$!
    wait_for_file "$d/q_held" || { : > "$d/q_go"; wait "$pq" 2>/dev/null; return 1; }
    printf 'SET_HOSTNAME="v2-during-queue-13"\n' > "$d/mnt/context.sh"
    ( PFCTX_EVENT_TYPE=cdrom sh "$d/ContextOnly"; echo $? > "$d/b.rc" ) &
    pb=$!
    wait_for_pid_exit "$pb" || true
    : > "$d/q_go"
    wait "$pq" 2>/dev/null || true; wait "$pb" 2>/dev/null || true
    [ "$(cat "$d/b.rc" 2>/dev/null || echo 1)" -eq 75 ] \
        && [ "$(cat "$d/q.rc" 2>/dev/null || echo 1)" -eq 0 ] \
        && [ "$(cur_hostname)" = "v2-during-queue-13" ] \
        && [ "$(xsel '//system/hostname' "$xml_file")" = "v2-during-queue-13" ] \
        && [ "$(ev_count -name 'ev.*' -o -name 'inflight.*' -o -name 'retry.*')" -eq 0 ]
}

# ---------------------------------------------------------------- 14
# No event loss during concurrent contention (5x ContextOnly + 2x queue-runner)
t14() {
    setup_sandbox t14
    chmod 0755 "$PFCTX_EVENT_DIR"
    cat > "$d/mnt/context.sh" <<'EOF'
SET_HOSTNAME="concurrent-init-14"
EOF
    export MOCK_HOSTNAME_HOOK="if mkdir '$d/hold_once' 2>/dev/null; then : > '$d/a_held'; while [ ! -e '$d/a_go' ]; do sleep 0.05; done; fi"
    ( sh "$d/ContextOnly"; echo $? > "$d/a.rc" ) &
    pa=$!
    wait_for_file "$d/a_held" || { : > "$d/a_go"; wait "$pa" 2>/dev/null; return 1; }
    printf 'SET_HOSTNAME="concurrent-final-14"\n' > "$d/mnt/context.sh"
    pids=""
    for i in 1 2 3 4; do
        ( PFCTX_EVENT_TYPE="ev$i" sh "$d/ContextOnly"; echo $? > "$d/c$i.rc" ) &
        pids="$pids $!"
    done
    for i in 1 2; do
        ( sh "$d/modules/queue-runner.sh"; echo $? > "$d/qr$i.rc" ) &
        pids="$pids $!"
    done
    # Wait for all contenders to finish queueing/backing off while A still holds the lock
    for p in $pids; do wait_for_pid_exit "$p" || true; done
    : > "$d/a_go"
    wait "$pa" 2>/dev/null || true
    for p in $pids; do wait "$p" 2>/dev/null || true; done
    dir_mode=$(stat -c '%a' "$PFCTX_EVENT_DIR" 2>/dev/null || stat -f '%Lp' "$PFCTX_EVENT_DIR")
    [ "$(cat "$d/a.rc")" -eq 0 ] \
        && [ "$dir_mode" = "700" ] \
        && [ "$(cur_hostname)" = "concurrent-final-14" ] \
        && [ "$(xsel '//system/hostname' "$xml_file")" = "concurrent-final-14" ] \
        && [ "$(ev_count -name 'ev.*' -o -name 'inflight.*' -o -name 'retry.*')" -eq 0 ] \
        && run_lock_free
}

# ---------------------------------------------------------------- 15
# Multiple queued/retry events coalesced into a SINGLE ContextOnly run
t15() {
    setup_sandbox t15
    cat > "$d/mnt/context.sh" <<'EOF'
SET_HOSTNAME="coalesced-15"
EOF
    export PFCTX_NOW_EPOCH=6000
    for k in 1 2 3 4; do
        printf 'state=PENDING\ntype=ifattach\npid=%s\n' "$k" > "$PFCTX_EVENT_DIR/ev.6000.$k"
    done
    printf 'state=RETRY_PENDING\ntype=cdrom\npid=5\nattempts=1\nnext_retry_at=5900\n' > "$PFCTX_EVENT_DIR/retry.5900.5"
    run_queue || return 1
    [ "$(count_lines "$CTX_RUN_COUNT_FILE")" -eq 1 ] \
        && [ "$(cur_hostname)" = "coalesced-15" ] \
        && [ "$(xsel '//system/hostname' "$xml_file")" = "coalesced-15" ] \
        && [ "$(ev_count -name 'ev.*' -o -name 'inflight.*' -o -name 'retry.*')" -eq 0 ]
}

# ---------------------------------------------------------------- 16
# Lifecycle metadata (INFLIGHT fields), foreign file preservation & clean ack
t16() {
    setup_sandbox t16
    cat > "$d/mnt/context.sh" <<'EOF'
SET_HOSTNAME="ack-meta-16"
EOF
    printf 'state=PENDING\ntype=cdrom\npid=160\ncreated_at=100\nattempts=0\n' > "$PFCTX_EVENT_DIR/ev.160.0"
    printf 'foreign-note\n' > "$PFCTX_EVENT_DIR/foreign.keep"
    export MOCK_HOSTNAME_HOOK="if [ ! -e '$d/inspected' ]; then : > '$d/inspected'; cp '$PFCTX_EVENT_DIR'/inflight.* '$d/seen.inflight' 2>/dev/null || true; fi"
    run_queue || return 1
    dir_mode=$(stat -c '%a' "$PFCTX_EVENT_DIR" 2>/dev/null || stat -f '%Lp' "$PFCTX_EVENT_DIR")
    [ "$dir_mode" = "700" ] \
        && [ -f "$d/seen.inflight" ] \
        && grep -q '^state=INFLIGHT$' "$d/seen.inflight" \
        && grep -q '^owner_pid=[0-9]' "$d/seen.inflight" \
        && grep -q '^owner_run_id=' "$d/seen.inflight" \
        && grep -q '^type=cdrom$' "$d/seen.inflight" \
        && [ -f "$PFCTX_EVENT_DIR/foreign.keep" ] \
        && [ "$(ev_count -name 'ev.*' -o -name 'inflight.*')" -eq 0 ]
}

# ---------------------------------------------------------------- 17
# Crash (SIGKILL) after runtime network mutations before config.xml commit (Section 6)
t17() {
    # (a) With net.pid present -> queue-runner automatically converges runtime + config.xml cleanly
    setup_sandbox t17a
    add_iface re0 "02:00:00:00:00:11" UP "WAN" "10.0.0.10" "255.255.255.0"
    echo "add" > "$PID"
    cat > "$d/mnt/context.sh" <<'EOF'
SET_HOSTNAME="crash-converge-17a"
ETH0_MAC="02:00:00:00:00:11"
ETH0_IP="203.0.113.17"
ETH0_MASK="255.255.255.0"
ETH0_GATEWAY="203.0.113.1"
ETH0_TYPE="wan"
EOF
    printf 'state=PENDING\ntype=ifattach\npid=170\n' > "$PFCTX_EVENT_DIR/ev.170.0"
    export MOCK_POST_ROUTE_HOOK="if [ \"\${1:-}\" = 'add' ] && [ ! -e '$d/kill_done' ]; then : > '$d/kill_done'; : > '$d/kill_now'; _bi=0; while [ ! -e '$d/stop_kill' ] && [ \"\$_bi\" -lt 100 ]; do sleep 0.05; _bi=\$((\$_bi + 1)); done; fi"
    sh "$d/ContextOnly" &
    pa=$!
    wait_for_file "$d/kill_now" || return 1
    kill -KILL "$pa"; : > "$d/stop_kill"; wait "$pa" 2>/dev/null || true
    t_lock_wait 5 "$PFCTX_RUN_LOCK" || return 1
    # Verify journal persisted in TMPDIR (uncleaned after SIGKILL), IP/route changed, XML still old
    orphan_j=$(find "$d/tmp" -maxdepth 2 -name 'journal' | wc -l | awk '{print $1}')
    [ "$orphan_j" -ge 1 ] \
        && [ "$(iface_primary_ip re0)" = "203.0.113.17" ] \
        && [ "$(cur_default_gw)" = "203.0.113.1" ] \
        && [ "$(xsel '//system/hostname' "$xml_file")" = "pfsense-test" ] || return 1
    unset MOCK_POST_ROUTE_HOOK
    run_queue || return 1
    [ "$(iface_primary_ip re0)" = "203.0.113.17" ] \
        && [ "$(cur_default_gw)" = "203.0.113.1" ] \
        && [ "$(cur_hostname)" = "crash-converge-17a" ] \
        && [ "$(xsel '//interfaces/wan/ipaddr' "$xml_file")" = "203.0.113.17" ] \
        && [ ! -f "$PID" ] \
        && [ "$(ev_count -name 'ev.*' -o -name 'inflight.*')" -eq 0 ] || return 1

    # (b) WebGUI edit after SIGKILL: no blind rollback of stale PFCTX_NET_JOURNAL and no overwrite of WebGUI edit
    setup_sandbox t17b
    add_iface re0 "02:00:00:00:00:11" UP "WAN" "10.0.0.10" "255.255.255.0"
    echo "add" > "$PID"
    cat > "$d/mnt/context.sh" <<'EOF'
SET_HOSTNAME="crash-webgui-17b"
ETH0_MAC="02:00:00:00:00:11"
ETH0_IP="203.0.113.18"
ETH0_MASK="255.255.255.0"
ETH0_TYPE="wan"
EOF
    export MOCK_HOSTNAME_HOOK="if [ ! -e '$d/kill_done' ]; then : > '$d/kill_done'; : > '$d/kill_now'; _bi=0; while [ ! -e '$d/stop_kill' ] && [ \"\$_bi\" -lt 100 ]; do sleep 0.05; _bi=\$((\$_bi + 1)); done; fi"
    sh "$d/ContextOnly" &
    pb=$!
    wait_for_file "$d/kill_now" || return 1
    kill -KILL "$pb"; : > "$d/stop_kill"; wait "$pb" 2>/dev/null || true
    t_lock_wait 5 "$PFCTX_RUN_LOCK" || return 1
    # Simulate independent WebGUI edit to domain after SIGKILL
    "$REAL_XMLSTARLET" ed -L -u "//system/domain" -v "webgui-preserved.local" "$xml_file"
    unset MOCK_HOSTNAME_HOOK
    run_sandbox || return 1
    [ "$(xsel '//system/domain' "$xml_file")" = "webgui-preserved.local" ] \
        && [ "$(iface_primary_ip re0)" = "203.0.113.18" ] \
        && [ "$(xsel '//interfaces/wan/ipaddr' "$xml_file")" = "203.0.113.18" ]
}

# ---------------------------------------------------------------- 18
# Re-applying unchanged context (even via queue-runner / retained net.pid) is zero-restart idempotent
t18() {
    setup_sandbox t18
    add_iface re0 "02:00:00:00:00:11" UP "WAN" "10.0.0.10" "255.255.255.0"
    echo "add" > "$PID"
    cat > "$d/mnt/context.sh" <<'EOF'
SET_HOSTNAME="idemp-q-18"
ETH0_MAC="02:00:00:00:00:11"
ETH0_IP="203.0.113.18"
ETH0_MASK="255.255.255.0"
ETH0_GATEWAY="203.0.113.1"
ETH0_TYPE="wan"
ETH0_DNS="8.8.8.8 1.1.1.1"
EOF
    run_sandbox || return 1
    : > "$IFACE_LOG"; : > "$ROUTE_LOG"; : > "$HOSTNAME_LOG"
    : > "$MV_COUNT_FILE"; : > "$RESTART_COUNT_FILE"; : > "$RELOAD_ALL_COUNT_FILE"; : > "$PFCTL_LOG"
    echo "add" > "$PID"
    printf 'state=PENDING\ntype=ifattach\npid=180\n' > "$PFCTX_EVENT_DIR/ev.180.0"
    run_queue || return 1
    [ "$(count_lines "$IFACE_LOG")" -eq 0 ] \
        && [ "$(count_lines "$ROUTE_LOG")" -eq 0 ] \
        && [ "$(count_lines "$HOSTNAME_LOG")" -eq 0 ] \
        && [ "$(count_lines "$MV_COUNT_FILE")" -eq 0 ] \
        && [ "$(count_lines "$RESTART_COUNT_FILE")" -eq 0 ] \
        && [ "$(count_lines "$RELOAD_ALL_COUNT_FILE")" -eq 0 ] \
        && ! grep -Eq 'pfctl -(d|e)' "$PFCTL_LOG" \
        && [ ! -f "$PID" ] \
        && [ "$(ev_count -name 'ev.*' -o -name 'inflight.*' -o -name 'retry.*')" -eq 0 ]
}

# ---------------------------------------------------------------- 19
# D-04 RED/GREEN: preserve unprocessed future retry.*, bind ACK strictly to claim_gen,
# and preserve source events on transition write error
t19() {
    setup_sandbox t19
    cat > "$d/mnt/context.sh" <<'EOF'
SET_HOSTNAME="d04-preserve-19"
EOF
    # Create an unprocessed retry.* newer than this run's cutoff (updated_at = now + 600s)
    now_ep=$(date +%s)
    fut_ep=$((now_ep + 600))
    fut_retry="$PFCTX_EVENT_DIR/retry.999999.19.0"
    printf 'state=RETRY_PENDING\ntype=cdrom\npid=19\nattempts=1\nupdated_at=%s\nnext_retry_at=%s\n' "$fut_ep" "$fut_ep" > "$fut_retry"

    # A clean unrelated ContextOnly run MUST NOT delete the newer unprocessed retry.*
    run_sandbox || return 1
    [ -f "$fut_retry" ] || return 1

    # Verify foreign claim_gen is NOT deleted by _ctx_ack_claimed_events while own claim_gen IS deleted
    . "$d/modules/lock.sh"
    foreign_inf="$PFCTX_EVENT_DIR/inflight.99999.0.0"
    printf 'state=INFLIGHT\ntype=cdrom\npid=%s\nowner_pid=%s\nclaim_gen=foreign.gen\n' "$$" "$$" > "$foreign_inf"
    own_inf="$PFCTX_EVENT_DIR/inflight.$$.0.0"
    printf 'state=INFLIGHT\ntype=cdrom\npid=%s\nowner_pid=%s\nclaim_gen=own.gen\n' "$$" "$$" > "$own_inf"
    (
        PFCTX_CLAIMED_EVENTS="$foreign_inf $own_inf"
        PFCTX_CLAIM_GEN="own.gen"
        eval "$("$REAL_SED" -n '/^_ctx_ack_claimed_events()/,/^}/p' "$CONTEXT_ONLY")"
        _ctx_ack_claimed_events
    )
    [ -f "$foreign_inf" ] && [ ! -e "$own_inf" ]
}

# ---------------------------------------------------------------- 20
# D-04 RED/GREEN: strict queue independence between ContextOnly and ResizeZfs namespaces
t20() {
    setup_sandbox t20
    cat > "$d/mnt/context.sh" <<'EOF'
SET_HOSTNAME="d04-indep-20"
EOF
    now_ep=$(date +%s)
    rz_ev="$PFCTX_EVENT_DIR/resize.ev.20.0"
    rz_retry="$PFCTX_EVENT_DIR/resize.retry.20.0"
    rz_failed="$PFCTX_EVENT_DIR/resize.failed.20.0"
    printf 'state=PENDING\ntype=devd_geom\npid=20\ncreated_at=%s\nattempts=0\nnext_retry_at=0\n' "$now_ep" > "$rz_ev"
    printf 'state=RETRY_PENDING\ntype=devd_geom\npid=20\nattempts=1\nnext_retry_at=%s\n' "$((now_ep + 600))" > "$rz_retry"
    printf 'state=PERMANENT_FAILED\ntype=devd_geom\npid=20\nattempts=5\n' > "$rz_failed"

    ctx_ev="$PFCTX_EVENT_DIR/ev.20.0"
    ctx_failed="$PFCTX_EVENT_DIR/failed.20.0"
    printf 'state=PENDING\ntype=cdrom\npid=20\ncreated_at=%s\nattempts=0\nnext_retry_at=0\n' "$now_ep" > "$ctx_ev"
    printf 'state=PERMANENT_FAILED\ntype=cdrom\npid=20\nattempts=5\n' > "$ctx_failed"

    # Clean ContextOnly run processes ContextOnly ev.*/failed.* while leaving ALL resize.* untouched
    run_sandbox || return 1
    [ ! -e "$ctx_ev" ] && [ ! -e "$ctx_failed" ] \
        && [ -f "$rz_ev" ] && [ -f "$rz_retry" ] && [ -f "$rz_failed" ]
}

# ---------------------------------------------------------------- 21
# D-04 RED/GREEN: retry.* updated in the EXACT SAME SECOND as cutoff/ACK is preserved (strict < cutoff)
t21() {
    setup_sandbox t21
    . "$d/modules/lock.sh"
    cutoff_ep=2000000000
    same_retry="$PFCTX_EVENT_DIR/retry.same.21.0"
    older_retry="$PFCTX_EVENT_DIR/retry.older.21.0"
    printf 'state=RETRY_PENDING\ntype=cdrom\npid=21\nattempts=1\nupdated_at=%s\nnext_retry_at=%s\n' "$cutoff_ep" "$((cutoff_ep + 60))" > "$same_retry"
    printf 'state=RETRY_PENDING\ntype=cdrom\npid=21\nattempts=1\nupdated_at=%s\nnext_retry_at=%s\n' "$((cutoff_ep - 1))" "$((cutoff_ep + 60))" > "$older_retry"

    cleared=$(pfctx_event_clear_resolved "$PFCTX_EVENT_DIR" "" "$cutoff_ep")
    [ "$cleared" = "1" ] && [ -f "$same_retry" ] && [ ! -e "$older_retry" ]
}

# An independent event does not own a retry that is still in backoff.
t22() {
    setup_sandbox t22
    export PFCTX_NOW_EPOCH=4100
    printf 'SET_HOSTNAME="independent-event-22"\n' > "$d/mnt/context.sh"
    printf 'state=PENDING\ntype=cdrom\npid=22\nattempts=0\nnext_retry_at=0\n' > "$PFCTX_EVENT_DIR/ev.22.0"
    retry="$PFCTX_EVENT_DIR/retry.22.0"
    printf 'state=RETRY_PENDING\ntype=cdrom\npid=21\nattempts=1\nupdated_at=4000\nnext_retry_at=4200\n' > "$retry"

    run_sandbox || return 1
    [ -f "$retry" ] && [ "$(cur_hostname)" = "independent-event-22" ] || return 1
    export PFCTX_NOW_EPOCH=4200
    run_queue || return 1
    [ "$(ev_count -name 'ev.*' -o -name 'retry.*' -o -name 'inflight.*')" -eq 0 ] && run_lock_free
}

# run_case() and skip_case() come from lib_common.sh. The cases share state, so they run one by one.
# shellcheck disable=SC2034 # Read by run_case() in lib_common.sh.
PFCTX_CASE_JOBS=1

run_case 1  "Автоматическая обработка оставшейся очереди без нового события devd" t01
run_case 2  "Обработка очереди после PFCTX_MAX_RERUNS" t02
run_case 3  "Восстановление осиротевшего inflight.* и защита от повторного использования PID" t03
run_case 4  "Повторная обработка после SIGKILL" t04
run_case 5  "Временная недоступность CD-ROM" t05
run_case 6  "Отсутствующий context.sh с последующим появлением" t06
run_case 7  "Таймаут блокировки config.xml" t07
run_case 8  "Повторная попытка после временного отказа (backoff)" t08
run_case 9  "Постоянная ошибка без бесконечного цикла" t09
run_case 10 "Фоновая проверка при пустой очереди" t10
run_case 11 "Фоновая проверка при занятой блокировке" t11
run_case 12 "Отсутствие самогенерации событий" t12
run_case 13 "Появление нового события во время отложенной обработки" t13
run_case 14 "Отсутствие потери событий при конкурентном захвате" t14
run_case 15 "Обработка нескольких событий одним прогоном" t15
run_case 16 "Корректное подтверждение обработанных событий и метаданные" t16
run_case 17 "Аварийное завершение (SIGKILL) после изменения сети" t17
run_case 18 "Повторное применение неизменённого контекста без лишнего перезапуска служб" t18
run_case 19 "D-04: сохранение необработанных future retry.* и привязка ACK к claim_gen" t19
run_case 20 "D-04: независимость очередей ContextOnly и ResizeZfs (resize.* не затрагиваются)" t20
run_case 21 "D-04: сохранение retry.* в ту же секунду, что и cutoff/ACK (strict < cutoff)" t21
run_case 22 "D-04: независимый запуск сохраняет чужой retry до срока" t22

echo "SUMMARY: PASS=$PASS_COUNT FAIL=$FAIL_COUNT SKIP=$SKIP_COUNT"
[ "$FAIL_COUNT" -eq 0 ]
