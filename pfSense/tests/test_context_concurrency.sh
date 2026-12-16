#!/bin/sh
# Stage 0.4.09: serialization of ContextOnly runs (/var/run/pfcontext.lock),
# deferred event handling, crash/signal cleanup, no FD leaks, audit fixes
# (XML_BASELINE_FILE update errors, duplicate <authorizedkeys>, SSH key options,
# secure test temp dir isolation).
set -u

SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
# shellcheck source=tests/lib_common.sh
. "$SCRIPT_DIR/lib_common.sh"
REPO_DIR=$(CDPATH= cd -- "$SCRIPT_DIR/.." && pwd)
SRC_DIR="${PFCTX_SRC_DIR:-$REPO_DIR}"

CONTEXT_ONLY="$SRC_DIR/etc/context.d/ContextOnly"
CHANGEPASS="$SRC_DIR/etc/phpshellsessions/ChangePassTool"
SYNC_CONF="$SRC_DIR/etc/context.d/modules/sync-conf.sh"
RELOAD_IFACE="$SRC_DIR/etc/context.d/modules/reload-iface.sh"
ADDSSHKEY="$SRC_DIR/etc/context.d/modules/addsshkey.sh"
PFCTL_MOD="$SRC_DIR/etc/context.d/modules/pfctl.sh"
RUN_SH="$SRC_DIR/tests/run.sh"
FIXTURE_XML="$SCRIPT_DIR/fixtures/config.xml"

PASS_COUNT=0
FAIL_COUNT=0
SKIP_COUNT=0



PHP_REAL=$(first_executable "${PHP_BINARY:-php}" php php8.3 /opt/pf/php-tools/extracted/usr/bin/php8.3 || true)
REAL_XMLSTARLET=$(first_executable "${XMLSTARLET_BINARY:-xmlstarlet}" xmlstarlet xml /opt/pf/php-tools/extracted/usr/bin/xmlstarlet || true)
REAL_MD5SUM=$(first_executable md5sum || true)

if [ -z "$PHP_REAL" ] || [ -z "$REAL_XMLSTARLET" ] || [ -z "$T_LOCK_BIN" ] || [ -z "$REAL_MD5SUM" ]; then
    report_case "0" "Проверка зависимостей (php, xmlstarlet, lockf|flock, md5sum)" "SKIP" "dependency_missing"
    echo "SUMMARY: PASS=$PASS_COUNT FAIL=$FAIL_COUNT SKIP=$SKIP_COUNT"
    exit 0
fi

for req in "$CONTEXT_ONLY" "$CHANGEPASS" "$SYNC_CONF" "$RELOAD_IFACE" "$ADDSSHKEY" "$PFCTL_MOD" "$RUN_SH" "$FIXTURE_XML"; do
    if [ ! -f "$req" ]; then
        report_case "0" "Проверка файлов проекта ($req)" "FAIL" "missing_required_file"
        echo "SUMMARY: PASS=$PASS_COUNT FAIL=$FAIL_COUNT SKIP=$SKIP_COUNT"
        exit 1
    fi
done

TMPDIR_ROOT=$(umask 077 && mktemp -d "${TMPDIR:-/tmp}/pfctx_ctxc.XXXXXX")
trap 'rm -rf "$TMPDIR_ROOT"' EXIT
export PFCTX_LOGLEVEL_FILE="$TMPDIR_ROOT/loglevel"

MOCK_BIN="$TMPDIR_ROOT/bin"
INC_DIR="$TMPDIR_ROOT/inc"
mkdir -p "$MOCK_BIN" "$INC_DIR"

REAL_CP=$(command -v cp)
REAL_MV=$(command -v mv)
REAL_SED=$(command -v sed)
REAL_MKTEMP=$(command -v mktemp)

# ---- Lock tool wrapper ----
# ContextOnly runs with PATH=$MOCK_BIN:$T_SYS_PATH (setup_sandbox), so the host lock tool is put
# here under its own name (lockf or flock, tests/lib_common.sh) and lock.sh takes the same branch as
# on pfSense under the emulation. With MOCK_CONFIG_LOCK_BUSY set, a fd-form call on the config lock
# (matched by dev:inode through php://fd) that finds the lock held leaves that file: the sign that
# ContextOnly met another holder's lock. flock -w waits in the kernel, so for flock a no-wait probe on
# the same descriptor comes first (it locks nothing the real call would not lock next).
cat > "$MOCK_BIN/$T_LOCK_TOOL" <<EOF
#!/bin/sh
if [ -n "\${MOCK_CONFIG_LOCK_BUSY:-}" ] && [ "\$#" -gt 0 ]; then
    eval "_mlb_fd=\\\${\$#}"
    case "\$_mlb_fd" in
        ''|*[!0-9]*) ;;
        *)
            if "$PHP_REAL" -r '\$a = @fstat(@fopen("php://fd/" . \$argv[1], "r")); \$b = @stat(\$argv[2]);
                    exit(\$a && \$b && \$a["dev"] === \$b["dev"] && \$a["ino"] === \$b["ino"] ? 0 : 1);' \
                    "\$_mlb_fd" "\${PFCTX_CONFIG_LOCK:-}" 2>/dev/null; then
                if [ "$T_LOCK_TOOL" = "lockf" ]; then
                    _mlb_rc=0; "$T_LOCK_BIN" "\$@" || _mlb_rc=\$?
                    [ "\$_mlb_rc" -ne 75 ] || : > "\$MOCK_CONFIG_LOCK_BUSY"
                    exit "\$_mlb_rc"
                fi
                _mlb_rc=0; "$T_LOCK_BIN" -x -n -E 75 "\$_mlb_fd" || _mlb_rc=\$?
                [ "\$_mlb_rc" -ne 75 ] || : > "\$MOCK_CONFIG_LOCK_BUSY"
            fi
            ;;
    esac
fi
exec "$T_LOCK_BIN" "\$@"
EOF
chmod +x "$MOCK_BIN/$T_LOCK_TOOL"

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
            if (time() - $t0 >= 5) { fclose($fp); fwrite(STDERR, "mock write_config: lock timeout\n"); return false; }
            usleep(50000);
        }
    }
    if (getenv('MOCK_CP_LOCK_LOG')) { file_put_contents(getenv('MOCK_CP_LOCK_LOG'), "acquired\n", FILE_APPEND); }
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

# ---- command mocks ----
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
# Translate FreeBSD "sed -i ''" to GNU "sed -i" inside sandboxed tests.
if [ "$T_SED_GNU" = "1" ] && [ "\${1:-}" = "-i" ] && [ "\${2:-}" = "" ]; then
    shift 2
    exec "$REAL_SED" -i "\$@"
fi
exec "$REAL_SED" "\$@"
EOF
cat > "$MOCK_BIN/cp" <<EOF
#!/bin/sh
if [ "\${MOCK_FAIL_BASE_CP:-0}" = "1" ] && [ -n "\${XML_BASELINE_FILE:-}" ] && [ "\${2:-}" = "\${XML_BASELINE_FILE:-}" ]; then
    echo "Simulated baseline cp failure" >&2
    exit 1
fi
exec "$REAL_CP" "\$@"
EOF
cat > "$MOCK_BIN/mv" <<EOF
#!/bin/sh
_mv_last=""
for _mv_a in "\$@"; do _mv_last="\$_mv_a"; done
case "\$_mv_last" in
    *config.xml)
        if [ -n "\${MV_COUNT_FILE:-}" ]; then
            n=0; [ -f "\$MV_COUNT_FILE" ] && n=\$(cat "\$MV_COUNT_FILE")
            echo \$((n + 1)) > "\$MV_COUNT_FILE"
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
    n=0; [ -f "$MOUNT_COUNT_FILE" ] && n=$(cat "$MOUNT_COUNT_FILE")
    echo $((n + 1)) > "$MOUNT_COUNT_FILE"
fi
if [ -n "${MOCK_CD_SOURCE:-}" ] && [ -f "$MOCK_CD_SOURCE/context.sh" ]; then
    mkdir -p "$MOCK_MNT_DIR"
    cp "$MOCK_CD_SOURCE/context.sh" "$MOCK_MNT_DIR/context.sh"
    : > "$MOCK_MNT_STATE"
fi
exit 0
EOF
cat > "$MOCK_BIN/umount" <<'EOF'
#!/bin/sh
if [ -n "${UMOUNT_COUNT_FILE:-}" ]; then
    n=0; [ -f "$UMOUNT_COUNT_FILE" ] && n=$(cat "$UMOUNT_COUNT_FILE")
    echo $((n + 1)) > "$UMOUNT_COUNT_FILE"
fi
if [ -n "${MOCK_MNT_STATE:-}" ]; then
    rm -f "$MOCK_MNT_STATE"
    if [ -n "${MOCK_CD_SOURCE:-}" ] && [ -n "${MOCK_MNT_DIR:-}" ]; then
        rm -f "$MOCK_MNT_DIR/context.sh"
    fi
fi
exit 0
EOF
cat > "$MOCK_BIN/hostname" <<'EOF'
#!/bin/sh
echo "$*" >> "${HOSTNAME_LOG:-/dev/null}"
if [ -n "${MOCK_HOSTNAME_HOOK:-}" ]; then
    sh -c "$MOCK_HOSTNAME_HOOK"
fi
exit 0
EOF
cat > "$MOCK_BIN/ifconfig" <<'EOF'
#!/bin/sh
# Dynamic interface table stored in $MOCK_IFACE_DB (lines: "iface|mac|descr")
if [ "${1:-}" != "-l" ] && [ "$#" -ge 2 ]; then
    # Ignore read-only queries like "ifconfig vtnet0" when checking write calls
    if [ -n "${IFACE_ACTIVE_DIR:-}" ] && [ -n "${IFACE_OVERLAP_FILE:-}" ]; then
        if ! mkdir "$IFACE_ACTIVE_DIR" 2>/dev/null; then
            echo 1 >> "$IFACE_OVERLAP_FILE"
        fi
    fi
    echo "ifconfig $*" >> "${IFACE_LOG:-/dev/null}"
    if [ -n "${MOCK_IFACE_WRITE_HOOK:-}" ]; then
        sh -c "$MOCK_IFACE_WRITE_HOOK"
    fi
    if [ -n "${IFACE_ACTIVE_DIR:-}" ]; then
        rmdir "$IFACE_ACTIVE_DIR" 2>/dev/null || true
    fi
    exit 0
fi
if [ "${1:-}" = "-l" ]; then
    if [ -f "${MOCK_IFACE_DB:-}" ]; then
        awk -F'|' 'NF>=2{printf "%s%s", (NR>1?" ":""), $1} END{print ""}' "$MOCK_IFACE_DB"
    else
        echo "vtnet0"
    fi
    exit 0
fi
if [ -n "${MOCK_IFACE_DB:-}" ] && [ -f "$MOCK_IFACE_DB" ]; then
    awk -F'|' -v dev="$1" '$1==dev {
        printf "%s: flags=8843<UP,BROADCAST,RUNNING>\n", dev
        if ($3 != "") printf "\tdescription: %s\n", $3
        printf "\tether %s\n", $2
    }' "$MOCK_IFACE_DB"
fi
exit 0
EOF
cat > "$MOCK_BIN/netstat" <<'EOF'
#!/bin/sh
if [ -n "${MOCK_CUR_GW:-}" ]; then
    echo "default $MOCK_CUR_GW UGS vtnet0"
fi
exit 0
EOF
cat > "$MOCK_BIN/route" <<'EOF'
#!/bin/sh
if [ -n "${ROUTE_ACTIVE_DIR:-}" ] && [ -n "${ROUTE_OVERLAP_FILE:-}" ]; then
    if ! mkdir "$ROUTE_ACTIVE_DIR" 2>/dev/null; then
        echo 1 >> "$ROUTE_OVERLAP_FILE"
    fi
fi
echo "route $*" >> "${ROUTE_LOG:-/dev/null}"
if [ -n "${MOCK_ROUTE_HOOK:-}" ]; then
    sh -c "$MOCK_ROUTE_HOOK"
fi
if [ -n "${ROUTE_ACTIVE_DIR:-}" ]; then
    rmdir "$ROUTE_ACTIVE_DIR" 2>/dev/null || true
fi
exit 0
EOF
cat > "$MOCK_BIN/pfSsh.php" <<EOF
#!/bin/sh
if [ "\${1:-}" = "playback" ] && [ "\${2:-}" = "restartallwan" ]; then
    if [ -n "\${SVC_ACTIVE_DIR:-}" ] && [ -n "\${SVC_OVERLAP_FILE:-}" ]; then
        if ! mkdir "\$SVC_ACTIVE_DIR" 2>/dev/null; then
            echo 1 >> "\$SVC_OVERLAP_FILE"
        fi
    fi
    if [ -n "\${RESTART_COUNT_FILE:-}" ]; then
        n=0; [ -f "\$RESTART_COUNT_FILE" ] && n=\$(cat "\$RESTART_COUNT_FILE")
        echo \$((n + 1)) > "\$RESTART_COUNT_FILE"
    fi
    if [ -n "\${MOCK_RESTART_HOOK:-}" ]; then
        sh -c "\$MOCK_RESTART_HOOK"
    fi
    if [ -n "\${SVC_ACTIVE_DIR:-}" ]; then
        rmdir "\$SVC_ACTIVE_DIR" 2>/dev/null || true
    fi
    exit 0
fi
"$PHP_REAL" -d "include_path=$INC_DIR" "$INC_DIR/pfSsh_runner.php" "\$@"
EOF
cat > "$MOCK_BIN/rc.reload_all" <<'EOF'
#!/bin/sh
if [ -n "${SVC_ACTIVE_DIR:-}" ] && [ -n "${SVC_OVERLAP_FILE:-}" ]; then
    if ! mkdir "$SVC_ACTIVE_DIR" 2>/dev/null; then
        echo 1 >> "$SVC_OVERLAP_FILE"
    fi
fi
if [ -n "${RELOAD_ALL_COUNT_FILE:-}" ]; then
    n=0; [ -f "$RELOAD_ALL_COUNT_FILE" ] && n=$(cat "$RELOAD_ALL_COUNT_FILE")
    echo $((n + 1)) > "$RELOAD_ALL_COUNT_FILE"
fi
if [ -n "${SVC_ACTIVE_DIR:-}" ]; then
    rmdir "$SVC_ACTIVE_DIR" 2>/dev/null || true
fi
exit 0
EOF
cat > "$MOCK_BIN/pfctl" <<'EOF'
#!/bin/sh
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

# Note: mount grep check in ContextOnly checks `mount | grep -q "on $CONTEXT_MOUNT "`
cat > "$MOCK_BIN/mount_wrapper" <<'EOF'
#!/bin/sh
exit 0
EOF
chmod +x "$MOCK_BIN/mount_wrapper"

export REAL_XMLSTARLET_BIN="$REAL_XMLSTARLET"
export PATH="$MOCK_BIN:$PATH"

file_md5() { "$REAL_MD5SUM" "$1" | awk '{print $1}'; }
xsel() { "$REAL_XMLSTARLET" sel -t -v "$1" "$2"; }
count_lines() { if [ -f "$1" ]; then wc -l < "$1" | awk '{print $1}'; else echo 0; fi; }
run_lock_free() { t_lock_try "$PFCTX_RUN_LOCK"; }
cfg_lock_free() { t_lock_try "$PFCTX_CONFIG_LOCK"; }
verify_pw() { printf '%s\n%s' "$2" "$1" | "$PHP_REAL" -r '$p = explode("\n", stream_get_contents(STDIN), 2); exit(password_verify($p[1], $p[0]) ? 0 : 1);'; }
admin_hash() { "$REAL_XMLSTARLET" sel -t -m "//user[name='admin']" -v "bcrypt-hash" -n "$1"; }

build_xml() {
    h=$("$PHP_REAL" -r 'echo password_hash("initial_password", PASSWORD_BCRYPT);')
    sed "s|__BCRYPT_HASH__|$h|" "$FIXTURE_XML" | awk '/<\/pfsense>/{print "  <revision><time>1000</time><description>old</description><username>init</username></revision>"} {print}' > "$1"
}

reset_env() {
    for v in MOCK_HOSTNAME_HOOK MOCK_IFACE_WRITE_HOOK MOCK_ROUTE_HOOK MOCK_RESTART_HOOK \
             MOCK_CD_SOURCE MOCK_MNT_DIR MOCK_MNT_STATE MOCK_CUR_GW MOCK_FAIL_BASE_CP \
             MOCK_CP_LOCK_LOG MOCK_CONFIG_LOCK_BUSY PFCTX_EVENT_TYPE PFCTX_MAX_RERUNS PFCTX_RERUN_COUNT \
             PFCTX_LOCK_INHERITED _pfctx_rl_dir _pfctx_rl_pid XML_BASELINE_FILE \
             XML_BASELINE_HASH XML_BASELINE_TRACKED PASSWORD PASSWORD_ROOT \
             SSH_PUBLIC_KEY WAN_GATEWAY SET_HOSTNAME; do
        unset "$v" 2>/dev/null || true
    done
    # Sandbox path, never unset: unset falls back to the host /root/.ssh/authorized_keys (VM4).
    export AUTHORIZED_KEYS_FILE="${d:?reset_env needs the case dir}/no_root_home/.ssh/authorized_keys"
    PASSWORD_SYNC_FAILED="NO"; XML_SYNC_FAILED="NO"; CONTEXT_ERROR="NO"
    RC_RELOAD_ALL="NO"; RC_RELOAD_IFACE="NO"; PFCTL=""
    export PASSWORD_SYNC_FAILED XML_SYNC_FAILED CONTEXT_ERROR RC_RELOAD_ALL RC_RELOAD_IFACE
}

setup_sandbox() {
    d="$TMPDIR_ROOT/$1"
    mkdir -p "$d/backup" "$d/tmp" "$d/mnt" "$d/cd_source" "$d/modules" "$d/events"
    reset_env
    xml_file="$d/config.xml"
    backup_xml_file="$d/backup.xml"
    LOG="$d/ctx.log"
    PID="$d/net.pid"
    build_xml "$xml_file"
    : > "$LOG"
    : > "$d/resolv.conf"
    : > "$d/ifaces.db"
    echo "vtnet0|02:00:00:00:00:01|WAN" > "$d/ifaces.db"
    : > "$d/firstboot"

    export TMPDIR="$d/tmp"
    export PFCTX_CONFIG_LOCK="$d/config.lock"
    export PFCTX_CONFIG_CACHE="$d/config.cache"
    export PFCTX_RUN_LOCK="$d/pfcontext.lock"
    export PFCTX_EVENT_DIR="$d/events"
    export PFCTX_LOCK_TIMEOUT=5
    export PFCTX_MODULES_DIR="$d/modules"
    export MOCK_PFCTL_STATE_FILE="$d/pfctl.state"
    echo "Enabled" > "$MOCK_PFCTL_STATE_FILE"
    export MOCK_XML_FILE="$xml_file"
    export MOCK_IFACE_DB="$d/ifaces.db"
    export MOUNT_COUNT_FILE="$d/mount.cnt"
    export UMOUNT_COUNT_FILE="$d/umount.cnt"
    export RESTART_COUNT_FILE="$d/restart.cnt"
    export RELOAD_ALL_COUNT_FILE="$d/reload_all.cnt"
    export MV_COUNT_FILE="$d/mv.cnt"
    export IFACE_LOG="$d/iface.log"
    export ROUTE_LOG="$d/route.log"
    export HOSTNAME_LOG="$d/hostname.log"
    export IFACE_ACTIVE_DIR="$d/if_active"
    export IFACE_OVERLAP_FILE="$d/if_overlap"
    export ROUTE_ACTIVE_DIR="$d/rt_active"
    export ROUTE_OVERLAP_FILE="$d/rt_overlap"
    export SVC_ACTIVE_DIR="$d/svc_active"
    export SVC_OVERLAP_FILE="$d/svc_overlap"
    echo 0 > "$MOUNT_COUNT_FILE"; echo 0 > "$UMOUNT_COUNT_FILE"
    echo 0 > "$RESTART_COUNT_FILE"; echo 0 > "$RELOAD_ALL_COUNT_FILE"; echo 0 > "$MV_COUNT_FILE"
    : > "$IFACE_LOG"; : > "$ROUTE_LOG"; : > "$HOSTNAME_LOG"
    : > "$IFACE_OVERLAP_FILE"; : > "$ROUTE_OVERLAP_FILE"; : > "$SVC_OVERLAP_FILE"

    # Copy modules into sandbox with isolated paths
    for m in "$SRC_DIR/etc/context.d/modules/"*.sh; do
        [ -f "$m" ] || continue
        mb=$(basename "$m")
        sed -e "s|/etc/context.d/modules/|$d/modules/|g" \
            -e "s|/var/run/pfctlcontext.pid|$d/pfctlcontext.pid|g" \
            -e "s|/etc/rc.reload_all|$MOCK_BIN/rc.reload_all|g" \
            "$m" > "$d/modules/$mb"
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

run_sandbox() {
    sh "$d/ContextOnly"
}

# ---------------------------------------------------------------- 1
t01() {
    setup_sandbox t01
    echo "add" > "$PID"
    cat > "$d/mnt/context.sh" <<'EOF'
SET_HOSTNAME="single-host-01"
EOF
    run_sandbox || return 1
    [ "$(xsel //system/hostname "$xml_file")" = "single-host-01" ] \
        && [ ! -f "$PID" ] && run_lock_free \
        && grep -q 'Acquired run lock' "$LOG" \
        && grep -q 'Released run lock' "$LOG" \
        && grep -q 'exit_code=0' "$LOG"
}

# ---------------------------------------------------------------- 2
t02() {
    setup_sandbox t02
    cat > "$d/mnt/context.sh" <<'EOF'
SET_HOSTNAME="host-from-A"
EOF
    export MOCK_HOSTNAME_HOOK="if mkdir '$d/hook_once' 2>/dev/null; then : > '$d/a_held'; while [ ! -e '$d/a_go' ]; do sleep 0.05; done; fi"
    ( sh "$d/ContextOnly"; echo $? > "$d/a.rc" ) &
    pa=$!
    wait_for_file "$d/a_held" || { : > "$d/a_go"; wait "$pa" 2>/dev/null; return 1; }
    ( PFCTX_EVENT_TYPE=manual sh "$d/ContextOnly"; echo $? > "$d/b.rc" ) &
    pb=$!
    wait_for_pid_exit "$pb" || true
    : > "$d/a_go"
    wait "$pa" 2>/dev/null || true
    wait "$pb" 2>/dev/null || true
    [ "$(cat "$d/b.rc" 2>/dev/null || echo 1)" -eq 75 ] && [ "$(cat "$d/a.rc" 2>/dev/null || echo 1)" -eq 0 ] \
        && grep -q 'Deferred event queued' "$LOG" \
        && grep -q 'Re-running ContextOnly for deferred event' "$LOG" \
        && run_lock_free
}

# ---------------------------------------------------------------- 3
t03() {
    setup_sandbox t03
    cat > "$d/mnt/context.sh" <<'EOF'
SET_HOSTNAME="host-5way"
EOF
    export MOCK_HOSTNAME_HOOK="if mkdir '$d/hook_once' 2>/dev/null; then : > '$d/a_held'; while [ ! -e '$d/a_go' ]; do sleep 0.05; done; fi"
    ( sh "$d/ContextOnly"; echo $? > "$d/a.rc" ) &
    pa=$!
    wait_for_file "$d/a_held" || { : > "$d/a_go"; wait "$pa" 2>/dev/null; return 1; }
    for k in 1 2 3 4; do
        ( PFCTX_EVENT_TYPE="ev$k" sh "$d/ContextOnly"; echo $? > "$d/b$k.rc" ) &
        eval "pb$k=$!"
    done
    for k in 1 2 3 4; do eval "wait_for_pid_exit \"\$pb$k\"" || true; done
    : > "$d/a_go"
    wait "$pa" 2>/dev/null || true
    wait "$pb1" "$pb2" "$pb3" "$pb4" 2>/dev/null || true
    for k in 1 2 3 4; do
        [ "$(cat "$d/b$k.rc" 2>/dev/null || echo 1)" -eq 75 ] || return 1
    done
    [ "$(cat "$d/a.rc" 2>/dev/null || echo 1)" -eq 0 ] && [ "$(count_lines "$IFACE_OVERLAP_FILE")" -eq 0 ] \
        && [ "$(xsel //system/hostname "$xml_file")" = "host-5way" ] && run_lock_free
}

# ---------------------------------------------------------------- 4
t04() {
    setup_sandbox t04
    cat > "$d/mnt/context.sh" <<'EOF'
SET_HOSTNAME="host-v1"
EOF
    export MOCK_HOSTNAME_HOOK="if mkdir '$d/hook_once' 2>/dev/null; then : > '$d/a_held'; while [ ! -e '$d/a_go' ]; do sleep 0.05; done; fi"
    ( sh "$d/ContextOnly"; echo $? > "$d/a.rc" ) &
    pa=$!
    wait_for_file "$d/a_held" || { : > "$d/a_go"; wait "$pa" 2>/dev/null; return 1; }
    printf 'SET_HOSTNAME="host-v2"\n' > "$d/mnt/context.sh"
    ( PFCTX_EVENT_TYPE=cdrom sh "$d/ContextOnly"; echo $? > "$d/b.rc" ) &
    pb=$!
    wait_for_pid_exit "$pb" || true
    : > "$d/a_go"
    wait "$pa" 2>/dev/null || true; wait "$pb" 2>/dev/null || true
    [ "$(cat "$d/b.rc" 2>/dev/null || echo 1)" -eq 75 ] && [ "$(cat "$d/a.rc" 2>/dev/null || echo 1)" -eq 0 ] \
        && [ "$(xsel //system/hostname "$xml_file")" = "host-v2" ]
}

# ---------------------------------------------------------------- 5
t05() {
    setup_sandbox t05
    cat > "$d/mnt/context.sh" <<'EOF'
SET_HOSTNAME="host-same"
EOF
    export MOCK_HOSTNAME_HOOK="if mkdir '$d/hook_once' 2>/dev/null; then : > '$d/a_held'; while [ ! -e '$d/a_go' ]; do sleep 0.05; done; fi"
    ( sh "$d/ContextOnly"; echo $? > "$d/a.rc" ) &
    pa=$!
    wait_for_file "$d/a_held" || { : > "$d/a_go"; wait "$pa" 2>/dev/null; return 1; }
    ( PFCTX_EVENT_TYPE=manual sh "$d/ContextOnly"; echo $? > "$d/b.rc" ) &
    pb=$!
    wait_for_pid_exit "$pb" || true
    : > "$d/a_go"
    wait "$pa" 2>/dev/null || true; wait "$pb" 2>/dev/null || true
    [ "$(cat "$d/b.rc" 2>/dev/null || echo 1)" -eq 75 ] && [ "$(cat "$d/a.rc" 2>/dev/null || echo 1)" -eq 0 ] \
        && [ "$(cat "$MV_COUNT_FILE")" -eq 1 ] && [ "$(cat "$RESTART_COUNT_FILE")" -eq 0 ] \
        && grep -q 'No changes in config.xml' "$LOG"
}

# ---------------------------------------------------------------- 6
t06() {
    setup_sandbox t06
    echo "add" > "$PID"
    echo "vtnet0|02:00:00:00:00:01|" > "$d/ifaces.db"
    cat > "$d/mnt/context.sh" <<'EOF'
ETH0_MAC="02:00:00:00:00:01"
ETH0_IP="10.0.0.2"
ETH0_MASK="255.255.255.0"
ETH0_TYPE="wan"
ETH1_MAC="02:00:00:00:00:02"
ETH1_IP="192.168.1.1"
ETH1_MASK="255.255.255.0"
ETH1_TYPE="lan"
EOF
    export MOCK_IFACE_WRITE_HOOK="if mkdir '$d/hook_once' 2>/dev/null; then : > '$d/a_held'; while [ ! -e '$d/a_go' ]; do sleep 0.05; done; fi"
    ( sh "$d/ContextOnly"; echo $? > "$d/a.rc" ) &
    pa=$!
    wait_for_file "$d/a_held" || { : > "$d/a_go"; wait "$pa" 2>/dev/null; return 1; }
    printf 'vtnet0|02:00:00:00:00:01|WAN\nvtnet1|02:00:00:00:00:02|\n' > "$d/ifaces.db"
    echo "add" > "$PID"
    ( PFCTX_EVENT_TYPE=ifattach sh "$d/ContextOnly"; echo $? > "$d/b.rc" ) &
    pb=$!
    wait_for_pid_exit "$pb" || true
    : > "$d/a_go"
    wait "$pa" 2>/dev/null || true; wait "$pb" 2>/dev/null || true
    [ "$(cat "$d/b.rc" 2>/dev/null || echo 1)" -eq 75 ] && [ "$(cat "$d/a.rc" 2>/dev/null || echo 1)" -eq 0 ] \
        && [ "$(xsel 'count(//interfaces/wan)' "$xml_file")" = "1" ] \
        && [ "$(xsel 'count(//interfaces/lan)' "$xml_file")" = "1" ] \
        && [ ! -f "$PID" ]
}

# ---------------------------------------------------------------- 7
t07() {
    setup_sandbox t07
    echo "add" > "$PID"
    printf 'vtnet0|02:00:00:00:00:01|\nvtnet1|02:00:00:00:00:02|\n' > "$d/ifaces.db"
    cat > "$d/mnt/context.sh" <<'EOF'
ETH0_MAC="02:00:00:00:00:01"
ETH0_IP="10.0.0.2"
ETH0_MASK="255.255.255.0"
ETH0_TYPE="wan"
ETH1_MAC="02:00:00:00:00:02"
ETH1_IP="192.168.1.1"
ETH1_MASK="255.255.255.0"
ETH1_TYPE="lan"
EOF
    export MOCK_IFACE_WRITE_HOOK="if mkdir '$d/hook_once' 2>/dev/null; then : > '$d/a_held'; while [ ! -e '$d/a_go' ]; do sleep 0.05; done; fi"
    ( sh "$d/ContextOnly"; echo $? > "$d/a.rc" ) &
    pa=$!
    wait_for_file "$d/a_held" || { : > "$d/a_go"; wait "$pa" 2>/dev/null; return 1; }
    printf 'vtnet0|02:00:00:00:00:01|WAN\n' > "$d/ifaces.db"
    echo "rem" > "$PID"
    ( PFCTX_EVENT_TYPE=ifdetach sh "$d/ContextOnly"; echo $? > "$d/b.rc" ) &
    pb=$!
    wait_for_pid_exit "$pb" || true
    : > "$d/a_go"
    wait "$pa" 2>/dev/null || true; wait "$pb" 2>/dev/null || true
    [ "$(cat "$d/b.rc" 2>/dev/null || echo 1)" -eq 75 ] && [ "$(cat "$d/a.rc" 2>/dev/null || echo 1)" -eq 0 ] \
        && [ "$(xsel 'count(//interfaces/wan)' "$xml_file")" = "1" ] \
        && [ "$(xsel 'count(//interfaces/lan)' "$xml_file")" = "0" ] \
        && [ ! -f "$PID" ]
}

# ---------------------------------------------------------------- 8
t08() {
    setup_sandbox t08
    export MOCK_CD_SOURCE="$d/cd_source" MOCK_MNT_DIR="$d/mnt" MOCK_MNT_STATE="$d/mounted"
    rm -f "$d/mnt/context.sh"
    cat > "$d/cd_source/context.sh" <<'EOF'
SET_HOSTNAME="cdrom-v1"
EOF
    cp "$d/cd_source/context.sh" "$d/mnt/context.sh"
    export MOCK_HOSTNAME_HOOK="if mkdir '$d/hook_once' 2>/dev/null; then : > '$d/a_held'; while [ ! -e '$d/a_go' ]; do sleep 0.05; done; fi"
    ( sh "$d/ContextOnly"; echo $? > "$d/a.rc" ) &
    pa=$!
    wait_for_file "$d/a_held" || { : > "$d/a_go"; wait "$pa" 2>/dev/null; return 1; }
    m_before=$(cat "$MOUNT_COUNT_FILE")
    printf 'SET_HOSTNAME="cdrom-v2"\n' > "$d/cd_source/context.sh"
    printf 'SET_HOSTNAME="cdrom-v2"\n' > "$d/mnt/context.sh"
    ( PFCTX_EVENT_TYPE=cdrom sh "$d/ContextOnly"; echo $? > "$d/b.rc" ) &
    pb=$!
    wait_for_pid_exit "$pb" || true
    m_during=$(cat "$MOUNT_COUNT_FILE")
    : > "$d/a_go"
    wait "$pa" 2>/dev/null || true; wait "$pb" 2>/dev/null || true
    [ "$(cat "$d/b.rc" 2>/dev/null || echo 1)" -eq 75 ] && [ "$m_during" -eq "$m_before" ] \
        && [ "$(cat "$d/a.rc")" -eq 0 ] \
        && [ "$(xsel //system/hostname "$xml_file")" = "cdrom-v2" ] || return 1

    # Subcase: run A starts when context.sh is absent; cdrom event B arrives while A holds run lock -> A must drain and apply B
    setup_sandbox t08b
    rm -f "$d/mnt/context.sh"
    # Hold A at snapshot validation (via MOCK_MOUNT_HOOK? No, hold via a 2nd run or hook on mount)
    cat > "$MOCK_BIN/mount" <<'EOF'
#!/bin/sh
if [ "$#" -eq 0 ]; then
    if [ -n "${MOCK_MNT_STATE:-}" ] && [ -e "$MOCK_MNT_STATE" ] && [ -n "${MOCK_MNT_DIR:-}" ]; then
        echo "cd9660 on $MOCK_MNT_DIR (read-only)"
    fi
    exit 0
fi
if [ -n "${MOUNT_COUNT_FILE:-}" ]; then
    n=0; [ -f "$MOUNT_COUNT_FILE" ] && n=$(cat "$MOUNT_COUNT_FILE")
    echo $((n + 1)) > "$MOUNT_COUNT_FILE"
fi
if [ -n "${MOCK_MOUNT_HOOK:-}" ]; then sh -c "$MOCK_MOUNT_HOOK"; fi
if [ -n "${MOCK_CD_SOURCE:-}" ] && [ -f "$MOCK_CD_SOURCE/context.sh" ]; then
    mkdir -p "$MOCK_MNT_DIR"
    cp "$MOCK_CD_SOURCE/context.sh" "$MOCK_MNT_DIR/context.sh"
    : > "$MOCK_MNT_STATE"
fi
exit 0
EOF
    chmod +x "$MOCK_BIN/mount"
    export MOCK_MOUNT_HOOK="if mkdir '$d/mhook' 2>/dev/null; then : > '$d/a_held'; while [ ! -e '$d/a_go' ]; do sleep 0.05; done; fi"
    ( sh "$d/ContextOnly"; echo $? > "$d/a.rc" ) &
    pa=$!
    wait_for_file "$d/a_held" || { : > "$d/a_go"; wait "$pa" 2>/dev/null; return 1; }
    printf 'SET_HOSTNAME="cdrom-late-appeared"\n' > "$d/mnt/context.sh"
    ( PFCTX_EVENT_TYPE=cdrom sh "$d/ContextOnly"; echo $? > "$d/b.rc" ) &
    pb=$!
    wait_for_pid_exit "$pb" || true
    : > "$d/a_go"
    wait "$pa" 2>/dev/null || true; wait "$pb" 2>/dev/null || true
    unset MOCK_MOUNT_HOOK
    [ "$(cat "$d/b.rc" 2>/dev/null || echo 1)" -eq 75 ] && [ "$(cat "$d/a.rc" 2>/dev/null || echo 1)" -eq 0 ] \
        && [ "$(xsel //system/hostname "$xml_file")" = "cdrom-late-appeared" ] \
        && [ "$(find "$d/backup" -maxdepth 1 -name 'config.xml.*' | wc -l | awk '{print $1}')" -le 1 ]
}

# ---------------------------------------------------------------- 9
t09() {
    setup_sandbox t09
    echo "add" > "$PID"
    cat > "$d/mnt/context.sh" <<'EOF'
SET_HOSTNAME="first-pass"
RC_RELOAD_IFACE="YES"
EOF
    # Simulate a late event arriving right during the final service restart before lock release
    export MOCK_RESTART_HOOK="if [ ! -e '$d/late_sent' ]; then : > '$d/late_sent'; printf 'SET_HOSTNAME=\"late-event-09\"\n' > '$d/mnt/context.sh'; PFCTX_EVENT_TYPE=late sh '$d/ContextOnly' >/dev/null 2>&1; echo \$? > '$d/late.rc'; fi"
    run_sandbox || return 1
    [ "$(cat "$d/late.rc" 2>/dev/null || echo 1)" -eq 75 ] && [ "$(xsel //system/hostname "$xml_file")" = "late-event-09" ] && run_lock_free
}

# ---------------------------------------------------------------- 10
t10() {
    setup_sandbox t10
    echo "add" > "$PID"
    cat > "$d/mnt/context.sh" <<'EOF'
SET_HOSTNAME="must-not-apply"
EOF
    before=$(file_md5 "$xml_file")
    ln -s "$d/nonexistent_target" "$PFCTX_RUN_LOCK"
    rc=0; run_sandbox || rc=$?
    [ "$rc" -eq 1 ] && [ "$(count_lines "$IFACE_LOG")" -eq 0 ] && [ "$(count_lines "$ROUTE_LOG")" -eq 0 ] \
        && [ "$(cat "$MOUNT_COUNT_FILE")" -eq 0 ] && [ "$before" = "$(file_md5 "$xml_file")" ] && [ -f "$PID" ]
}

# ---------------------------------------------------------------- 11
t11() {
    setup_sandbox t11
    echo "add" > "$PID"
    cat > "$d/mnt/context.sh" <<'EOF'
SET_HOSTNAME="term-host"
EOF
    before=$(file_md5 "$xml_file")
    export MOCK_HOSTNAME_HOOK=": > '$d/a_held'; while [ ! -e '$d/a_go' ]; do sleep 0.05; done"
    sh "$d/ContextOnly" &
    pa=$!
    wait_for_file "$d/a_held" || return 1
    kill -TERM "$pa"
    : > "$d/a_go"
    rc=0; wait "$pa" || rc=$?
    # The held child command can outlive ContextOnly by a moment; give the lock and the
    # temporary files a bounded time to go (a real leak is still there after it).
    _w=0
    while [ "$_w" -lt 100 ]; do
        run_lock_free \
            && [ "$(find "$d/tmp" -maxdepth 1 -name 'pfctx_*' | wc -l | awk '{print $1}')" -eq 0 ] && break
        sleep 0.05; _w=$((_w + 1))
    done
    [ "$rc" -ne 0 ] && run_lock_free \
        && [ "$(find "$d/tmp" -maxdepth 1 -name 'pfctx_*' | wc -l | awk '{print $1}')" -eq 0 ] \
        && [ "$before" = "$(file_md5 "$xml_file")" ] && "$REAL_XMLSTARLET" val -q "$xml_file" && [ -f "$PID" ]
}

# ---------------------------------------------------------------- 12
t12() {
    setup_sandbox t12
    echo "add" > "$PID"
    cat > "$d/mnt/context.sh" <<'EOF'
SET_HOSTNAME="kill-host"
EOF
    # Child command spawns a long-lived background sleeper; if fd 9 leaked into child commands,
    # run_lock_free would STILL fail after SIGKILL of ContextOnly while sleeper is alive!
    export MOCK_HOSTNAME_HOOK="i=0; ( while [ ! -e '$d/stop_sleeper' ] && [ \"\$i\" -lt 200 ]; do sleep 0.05; i=\$((i+1)); done ) >/dev/null 2>&1 & echo \$! > '$d/sleeper.pid'; : > '$d/a_held'; while [ ! -e '$d/a_go' ]; do sleep 0.05; done"
    sh "$d/ContextOnly" &
    pa=$!
    wait_for_file "$d/a_held" || { : > "$d/a_go"; wait "$pa" 2>/dev/null; return 1; }
    wait_for_file "$d/sleeper.pid" || { : > "$d/a_go"; wait "$pa" 2>/dev/null; return 1; }
    lock_held_before=0
    t_lock_try "$PFCTX_RUN_LOCK" || lock_held_before=1
    kill -KILL "$pa"
    : > "$d/a_go"
    wait "$pa" 2>/dev/null || true
    # Wait up to 5s via flock -w 5 for holder to see EOF (while sleeper is STILL ALIVE)
    lock_released=0
    if t_lock_wait 5 "$PFCTX_RUN_LOCK"; then lock_released=1; fi
    sleeper_alive=0
    kill -0 "$(cat "$d/sleeper.pid")" 2>/dev/null && sleeper_alive=1
    : > "$d/stop_sleeper"
    # Give sleeper a moment to exit
    i=0; while kill -0 "$(cat "$d/sleeper.pid")" 2>/dev/null && [ "$i" -lt 40 ]; do sleep 0.05; i=$((i + 1)); done
    [ "$lock_held_before" -eq 1 ] && [ "$sleeper_alive" -eq 1 ] && [ "$lock_released" -eq 1 ] \
        && [ "$(find "$d/tmp" -maxdepth 1 -name 'pfctx_lock.*' | wc -l | awk '{print $1}')" -eq 0 ] \
        && [ -f "$PID" ]
}

# ---------------------------------------------------------------- 13
t13() {
    setup_sandbox t13
    echo "add" > "$PID"
    cat > "$d/mnt/context.sh" <<'EOF'
SET_HOSTNAME="recovered-host"
EOF
    export MOCK_HOSTNAME_HOOK="if [ ! -e '$d/killed_once' ]; then : > '$d/killed_once'; : > '$d/a_held'; while [ ! -e '$d/a_go' ]; do sleep 0.05; done; fi"
    sh "$d/ContextOnly" &
    pa=$!
    wait_for_file "$d/a_held" || return 1
    kill -KILL "$pa"; : > "$d/a_go"; wait "$pa" 2>/dev/null || true
    t_lock_wait 5 "$PFCTX_RUN_LOCK" || return 1
    unset MOCK_HOSTNAME_HOOK
    run_sandbox || return 1
    [ "$(xsel //system/hostname "$xml_file")" = "recovered-host" ] && [ ! -f "$PID" ] && run_lock_free
}

# ---------------------------------------------------------------- 14
t14() {
    setup_sandbox t14
    echo "add" > "$PID"
    export MOCK_CP_LOCK_LOG="$d/cp_lock.log"
    cat > "$d/mnt/context.sh" <<'EOF'
SET_HOSTNAME="pw-serial-14"
PASSWORD="Serial14!Safe"
EOF
    run_sandbox || return 1
    h=$(admin_hash "$xml_file")
    verify_pw 'Serial14!Safe' "$h" && [ "$(xsel //system/hostname "$xml_file")" = "pw-serial-14" ] \
        && [ "$(count_lines "$d/cp_lock.log")" -eq 1 ] && run_lock_free && cfg_lock_free && [ ! -f "$PID" ]
}

# ---------------------------------------------------------------- 15
t15() {
    setup_sandbox t15
    cat > "$d/mnt/context.sh" <<'EOF'
SET_HOSTNAME="cfg-lock-coexist"
EOF
    : > "$PFCTX_CONFIG_LOCK"
    : > "$d/gate"
    # The holder releases config.lock only once ContextOnly's own attempt on it found it held
    # (cfg_busy, left by the lock tool wrapper): the run must meet the lock, wait and then finish.
    # Exit 2 = released by the 120 s orphan bound without that sign. Holders never release on their
    # own timer: a loaded host can make the run slower than any fixed hold.
    "$PHP_REAL" -r '
        $fp = fopen($argv[1], "c+");
        if (!$fp || !flock($fp, LOCK_EX)) { exit(1); }
        file_put_contents($argv[2], "1");
        $t0 = time();
        while (!file_exists($argv[3]) && time() - $t0 < 120) { usleep(20000); }
        $met = file_exists($argv[3]);
        flock($fp, LOCK_UN);
        fclose($fp);
        exit($met ? 0 : 2);
    ' "$PFCTX_CONFIG_LOCK" "$d/cfg_held" "$d/cfg_busy" &
    php_p=$!
    wait_for_file "$d/cfg_held" 1200 || { : > "$d/cfg_busy"; t_reap "$php_p" 600; return 1; }
    export MOCK_CONFIG_LOCK_BUSY="$d/cfg_busy"
    _t15_rc=0; run_sandbox || _t15_rc=$?
    unset MOCK_CONFIG_LOCK_BUSY
    _t15_held=0; t_pid_running "$php_p" && _t15_held=1
    : > "$d/cfg_busy"
    _t15_hrc=0; wait "$php_p" || _t15_hrc=$?
    [ "$_t15_held" -eq 0 ] || { echo "t15a config.lock holder still held the lock after the run"; return 1; }
    [ "$_t15_hrc" -eq 0 ] || { echo "t15a holder exit $_t15_hrc: the run never met the held config.lock"; return 1; }
    [ "$_t15_rc" -eq 0 ] || { echo "t15a run failed (rc=$_t15_rc)"; return 1; }
    [ "$(xsel //system/hostname "$xml_file")" = "cfg-lock-coexist" ] && run_lock_free && cfg_lock_free || return 1

    # Subcase: config.lock timeout must fail cleanly AND release run lock
    setup_sandbox t15b
    cat > "$d/mnt/context.sh" <<'EOF'
SET_HOSTNAME="cfg-lock-timeout"
EOF
    export PFCTX_LOCK_TIMEOUT=1
    : > "$PFCTX_CONFIG_LOCK"; : > "$d/gate"
    "$PHP_REAL" -r '
        $fp = fopen($argv[1], "c+");
        if (!$fp || !flock($fp, LOCK_EX)) { exit(1); }
        file_put_contents($argv[2], "1");
        $t0 = time();
        while (file_exists($argv[3]) && time() - $t0 < 120) { usleep(50000); }
        flock($fp, LOCK_UN);
        fclose($fp);
    ' "$PFCTX_CONFIG_LOCK" "$d/cfg_held" "$d/gate" &
    php_p=$!
    wait_for_file "$d/cfg_held" 1200 || return 1
    rc=0; run_sandbox || rc=$?
    _t15_held=0; kill -0 "$php_p" 2>/dev/null || _t15_held=1
    rm -f "$d/gate"; wait "$php_p" 2>/dev/null
    [ "$_t15_held" -eq 0 ] || { echo "t15b config.lock holder ended before the run did"; return 1; }
    [ "$rc" -eq 1 ] && run_lock_free && grep -q 'STATE=NOT_SAVED' "$LOG"
}

# ---------------------------------------------------------------- 16
t16() {
    setup_sandbox t16
    echo "add" > "$PID"
    cat > "$d/mnt/context.sh" <<'EOF'
ETH0_MAC="02:00:00:00:00:01"
ETH0_IP="10.0.0.2"
ETH0_MASK="255.255.255.0"
ETH0_TYPE="wan"
EOF
    export MOCK_IFACE_WRITE_HOOK="if mkdir '$d/hook_once' 2>/dev/null; then : > '$d/a_held'; while [ ! -e '$d/a_go' ]; do sleep 0.05; done; fi"
    ( sh "$d/ContextOnly"; echo $? > "$d/a.rc" ) &
    pa=$!
    wait_for_file "$d/a_held" || { : > "$d/a_go"; wait "$pa" 2>/dev/null; return 1; }
    ( sh "$d/ContextOnly"; echo $? > "$d/b.rc" ) &
    pb=$!
    ( sh "$d/ContextOnly"; echo $? > "$d/c.rc" ) &
    pc=$!
    wait_for_pid_exit "$pb" || true
    wait_for_pid_exit "$pc" || true
    : > "$d/a_go"
    wait "$pa" 2>/dev/null || true
    wait "$pb" "$pc" 2>/dev/null || true
    [ "$(count_lines "$IFACE_OVERLAP_FILE")" -eq 0 ] && [ "$(cat "$d/a.rc" 2>/dev/null || echo 1)" -eq 0 ] \
        && [ "$(cat "$d/b.rc" 2>/dev/null || echo 1)" -eq 75 ] && [ "$(cat "$d/c.rc" 2>/dev/null || echo 1)" -eq 75 ]
}

# ---------------------------------------------------------------- 17
t17() {
    setup_sandbox t17
    echo "add" > "$PID"
    export MOCK_CUR_GW="10.0.0.1"
    cat > "$d/mnt/context.sh" <<'EOF'
ETH0_MAC="02:00:00:00:00:01"
ETH0_IP="10.0.0.2"
ETH0_MASK="255.255.255.0"
ETH0_TYPE="wan"
ETH0_GATEWAY="10.0.0.254"
EOF
    export MOCK_ROUTE_HOOK="if mkdir '$d/hook_once' 2>/dev/null; then : > '$d/a_held'; while [ ! -e '$d/a_go' ]; do sleep 0.05; done; fi"
    ( sh "$d/ContextOnly"; echo $? > "$d/a.rc" ) &
    pa=$!
    wait_for_file "$d/a_held" || { : > "$d/a_go"; wait "$pa" 2>/dev/null; return 1; }
    ( sh "$d/ContextOnly"; echo $? > "$d/b.rc" ) &
    pb=$!
    wait_for_pid_exit "$pb" || true
    : > "$d/a_go"
    wait "$pa" 2>/dev/null || true; wait "$pb" 2>/dev/null || true
    [ "$(cat "$d/b.rc" 2>/dev/null || echo 1)" -eq 75 ] && [ "$(cat "$d/a.rc" 2>/dev/null || echo 1)" -eq 0 ] \
        && [ "$(count_lines "$ROUTE_OVERLAP_FILE")" -eq 0 ] \
        && grep -q 'route add default 10.0.0.254' "$ROUTE_LOG"
}

# ---------------------------------------------------------------- 18
t18() {
    setup_sandbox t18
    cat > "$d/mnt/context.sh" <<'EOF'
SET_HOSTNAME="svc-serial"
RC_RELOAD_IFACE="YES"
EOF
    export MOCK_RESTART_HOOK="if mkdir '$d/hook_once' 2>/dev/null; then : > '$d/a_held'; while [ ! -e '$d/a_go' ]; do sleep 0.05; done; fi"
    ( sh "$d/ContextOnly"; echo $? > "$d/a.rc" ) &
    pa=$!
    wait_for_file "$d/a_held" || { : > "$d/a_go"; wait "$pa" 2>/dev/null; return 1; }
    ( sh "$d/ContextOnly"; echo $? > "$d/b.rc" ) &
    pb=$!
    wait_for_pid_exit "$pb" || true
    : > "$d/a_go"
    wait "$pa" 2>/dev/null || true; wait "$pb" 2>/dev/null || true
    [ "$(cat "$d/b.rc" 2>/dev/null || echo 1)" -eq 75 ] && [ "$(cat "$d/a.rc" 2>/dev/null || echo 1)" -eq 0 ] \
        && [ "$(count_lines "$SVC_OVERLAP_FILE")" -eq 0 ]
}

# ---------------------------------------------------------------- 19
t19() {
    setup_sandbox t19
    echo "add" > "$PID"
    cat > "$d/mnt/context.sh" <<'EOF'
SET_HOSTNAME="pid-guard"
EOF
    export MOCK_HOSTNAME_HOOK="if mkdir '$d/hook_once' 2>/dev/null; then [ -f '$PID' ] && : > '$d/pid_seen_mid'; : > '$d/a_held'; while [ ! -e '$d/a_go' ]; do sleep 0.05; done; fi"
    ( sh "$d/ContextOnly"; echo $? > "$d/a.rc" ) &
    pa=$!
    wait_for_file "$d/a_held" || { : > "$d/a_go"; wait "$pa" 2>/dev/null; return 1; }
    ( PFCTX_EVENT_TYPE=ifattach sh "$d/ContextOnly"; echo $? > "$d/b.rc" ) &
    pb=$!
    wait_for_pid_exit "$pb" || true
    pid_kept_during=0; [ -f "$PID" ] && pid_kept_during=1
    echo "add" > "$PID"
    : > "$d/a_go"
    wait "$pa" 2>/dev/null || true; wait "$pb" 2>/dev/null || true
    [ "$(cat "$d/b.rc" 2>/dev/null || echo 1)" -eq 75 ] && [ -f "$d/pid_seen_mid" ] && [ "$pid_kept_during" -eq 1 ] \
        && [ "$(cat "$d/a.rc" 2>/dev/null || echo 1)" -eq 0 ] && [ ! -f "$PID" ]
}

# ---------------------------------------------------------------- 20
t20() {
    setup_sandbox t20
    cat > "$d/mnt/context.sh" <<'EOF'
SET_HOSTNAME="rerun-limit"
EOF
    export PFCTX_MAX_RERUNS=3
    export MOCK_HOSTNAME_HOOK="n=0; [ -f '$d/hn.cnt' ] && n=\$(cat '$d/hn.cnt'); n=\$((n+1)); echo \$n > '$d/hn.cnt'; mkdir -p '$PFCTX_EVENT_DIR'; printf 'type=loop\npid=999\n' > '$PFCTX_EVENT_DIR/ev.loop.'\$n'.tmp' && mv '$PFCTX_EVENT_DIR/ev.loop.'\$n'.tmp' '$PFCTX_EVENT_DIR/ev.loop.'\$n"
    rc=0; run_sandbox || rc=$?
    [ "$rc" -eq 0 ] && [ "$(cat "$d/hn.cnt")" -eq 4 ] && grep -qi 'max reruns' "$LOG" && run_lock_free
}

# ---------------------------------------------------------------- 21 (audit 2.1)
t21() {
    setup_sandbox t21
    echo "add" > "$PID"
    "$REAL_CP" "$xml_file" "$backup_xml_file"
    base_file="$d/baseline.xml"
    "$REAL_CP" "$xml_file" "$base_file"
    chmod 0400 "$base_file"
    XML_BASELINE_FILE="$base_file"
    XML_BASELINE_HASH=$(file_md5 "$xml_file")
    XML_BASELINE_TRACKED="YES"
    export XML_BASELINE_FILE XML_BASELINE_HASH XML_BASELINE_TRACKED
    _ctx_early=0
    PASS_BLOCK="$TMPDIR_ROOT/pass_block_21.sh"
    sed -n '/^# --- Password override logic ---$/,/^# --- Gateway and default route configuration ---$/p' "$CONTEXT_ONLY" | sed '$d' > "$PASS_BLOCK"
    TAIL_BLOCK="$TMPDIR_ROOT/tail_block_21.sh"
    sed -n '/^# Remove the PID file after successful completion of operations/,$p' "$CONTEXT_ONLY" > "$TAIL_BLOCK"
    export MOCK_FAIL_BASE_CP=1
    PASSWORD='Audit21!Pass'
    . "$PASS_BLOCK"
    post_pass_hash="${XML_BASELINE_HASH:-}"
    base_md5=$(file_md5 "$base_file")
    . "$SYNC_CONF"
    . "$RELOAD_IFACE"
    tail_rc=0; ( . "$TAIL_BLOCK" ) || tail_rc=$?
    [ "$tail_rc" -eq 1 ] && [ "$XML_SYNC_FAILED" = "YES" ] && [ "$CONTEXT_ERROR" = "YES" ] \
        && [ "$(cat "$MV_COUNT_FILE")" -eq 0 ] && [ "$(cat "$RESTART_COUNT_FILE")" -eq 0 ] \
        && [ "$post_pass_hash" = "$base_md5" ]
}

# ---------------------------------------------------------------- 22 (audit 2.1)
t22() {
    setup_sandbox t22
    echo "add" > "$PID"
    "$REAL_CP" "$xml_file" "$backup_xml_file"
    sed 's|<hostname>pfsense-test</hostname>|<hostname>new-ctx-22</hostname>|' "$backup_xml_file" > "$backup_xml_file.n" && "$REAL_MV" "$backup_xml_file.n" "$backup_xml_file"
    base_file="$d/baseline.xml"
    sed 's|<hostname>pfsense-test</hostname>|<hostname>tampered-baseline</hostname>|' "$xml_file" > "$base_file"
    XML_BASELINE_FILE="$base_file"
    XML_BASELINE_HASH=$(file_md5 "$xml_file")
    XML_BASELINE_TRACKED="YES"
    export XML_BASELINE_FILE XML_BASELINE_HASH XML_BASELINE_TRACKED
    before=$(file_md5 "$xml_file")
    . "$SYNC_CONF"
    [ "$XML_SYNC_FAILED" = "YES" ] && [ "$CONTEXT_ERROR" = "YES" ] \
        && [ "$(cat "$MV_COUNT_FILE")" -eq 0 ] && [ "$before" = "$(file_md5 "$xml_file")" ] \
        && grep -q 'STATE=NOT_SAVED' "$LOG"
}

# ---------------------------------------------------------------- 23 (audit 2.2)
t23() {
    K_BASE="ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIAuditKey23Base"
    K1="${K_BASE} old@host"
    K1_NEW_COMMENT="${K_BASE} new@host"
    K1_RESTRICTED="from=\"10.0.0.1\",no-port-forwarding ${K_BASE} restricted@host"
    k1_b64=$(printf '%s\n' "$K1" | base64 | tr -d '\n')
    k1_rest_b64=$(printf '%s\n' "$K1_RESTRICTED" | base64 | tr -d '\n')

    # (a) Duplicate <authorizedkeys> elements -> refuse cleanly without clobbering
    setup_sandbox t23a
    "$REAL_XMLSTARLET" ed -L -s "//user[name='admin']" -t elem -n authorizedkeys -v "$k1_b64" \
        -s "//user[name='admin']" -t elem -n authorizedkeys -v "$k1_rest_b64" "$xml_file"
    "$REAL_CP" "$xml_file" "$backup_xml_file"
    XML_BASELINE_HASH=$(file_md5 "$xml_file"); XML_BASELINE_TRACKED="YES"; export XML_BASELINE_HASH XML_BASELINE_TRACKED
    mkdir -p "$d/ssh"; AUTHORIZED_KEYS_FILE="$d/ssh/authorized_keys"; export AUTHORIZED_KEYS_FILE
    printf '%s\n' "$K1" > "$AUTHORIZED_KEYS_FILE"
    . "$SYNC_CONF"
    SSH_PUBLIC_KEY="$K1_NEW_COMMENT"; . "$ADDSSHKEY"
    [ "$XML_SYNC_FAILED" = "YES" ] && [ "$CONTEXT_ERROR" = "YES" ] \
        && [ "$("$REAL_XMLSTARLET" sel -t -v "count(//user[name='admin']/authorizedkeys)" "$xml_file")" = "2" ] || return 1

    # (b) Same key with different security options -> refuse without auto-merging
    setup_sandbox t23b
    "$REAL_XMLSTARLET" ed -L -s "//user[name='admin']" -t elem -n authorizedkeys -v "$k1_rest_b64" "$xml_file"
    "$REAL_CP" "$xml_file" "$backup_xml_file"
    XML_BASELINE_HASH=$(file_md5 "$xml_file"); XML_BASELINE_TRACKED="YES"; export XML_BASELINE_HASH XML_BASELINE_TRACKED
    mkdir -p "$d/ssh"; AUTHORIZED_KEYS_FILE="$d/ssh/authorized_keys"; export AUTHORIZED_KEYS_FILE
    printf '%s\n' "$K1_RESTRICTED" > "$AUTHORIZED_KEYS_FILE"
    . "$SYNC_CONF"
    SSH_PUBLIC_KEY="$K1"; . "$ADDSSHKEY"
    [ "$XML_SYNC_FAILED" = "YES" ] && [ "$CONTEXT_ERROR" = "YES" ] \
        && [ "$(wc -l < "$AUTHORIZED_KEYS_FILE" | awk '{print $1}')" -eq 1 ] \
        && grep -Fq 'from="10.0.0.1"' "$AUTHORIZED_KEYS_FILE" || return 1

    # (c) Same key with same options and different comment -> idempotent, no duplicate
    setup_sandbox t23c
    "$REAL_XMLSTARLET" ed -L -s "//user[name='admin']" -t elem -n authorizedkeys -v "$k1_b64" "$xml_file"
    "$REAL_CP" "$xml_file" "$backup_xml_file"
    XML_BASELINE_HASH=$(file_md5 "$xml_file"); XML_BASELINE_TRACKED="YES"; export XML_BASELINE_HASH XML_BASELINE_TRACKED
    mkdir -p "$d/ssh"; AUTHORIZED_KEYS_FILE="$d/ssh/authorized_keys"; export AUTHORIZED_KEYS_FILE
    printf '%s\n' "$K1" > "$AUTHORIZED_KEYS_FILE"
    . "$SYNC_CONF"
    SSH_PUBLIC_KEY="$K1_NEW_COMMENT"; . "$ADDSSHKEY"
    [ "$XML_SYNC_FAILED" = "NO" ] && [ "$(wc -l < "$AUTHORIZED_KEYS_FILE" | awk '{print $1}')" -eq 1 ] \
        && [ "$(xsel "//user[name='admin']/authorizedkeys" "$xml_file" | base64 -d | wc -l | awk '{print $1}')" -eq 1 ]
}

# ---------------------------------------------------------------- 24 (audit 2.3)
t24() {
    ! grep -v '^[[:space:]]*#' "$RUN_SH" | grep -q 'mktemp -u' || return 1
    probe_dir="$TMPDIR_ROOT/t24_probe"
    mkdir -p "$probe_dir"
    cat > "$probe_dir/test_iso.sh" <<'EOF'
#!/bin/sh
echo "DIR=${PFCTX_TEST_TMPDIR:-}"
echo "LOCK=${PFCTX_CONFIG_LOCK:-}"
echo "CACHE=${PFCTX_CONFIG_CACHE:-}"
echo "RLOCK=${PFCTX_RUN_LOCK:-}"
echo "EV=${PFCTX_EVENT_DIR:-}"
if [ -n "${PFCTX_TEST_TMPDIR:-}" ] && [ -d "$PFCTX_TEST_TMPDIR" ]; then
    echo "MODE=$(. "$PFCTX_T_LIB_COMMON" && t_file_mode "$PFCTX_TEST_TMPDIR")"
fi
printf '0\tiso\tPASS\tok\n'
EOF
    chmod +x "$probe_dir/test_iso.sh"
    # Run tests/run.sh logic on a single probe suite by copying run.sh next to probe_dir
    cp "$RUN_SH" "$probe_dir/run.sh"
    # The copied runner still requires a valid PHP playback fragment for lint.
    mkdir -p "$TMPDIR_ROOT/etc/phpshellsessions"
    cp "$CHANGEPASS" "$TMPDIR_ROOT/etc/phpshellsessions/ChangePassTool"
    # The probe reads the mode with t_file_mode (stat -f '%Mp%Lp' would print 0700 on FreeBSD).
    out=$(PFCTX_T_LIB_COMMON="$SCRIPT_DIR/lib_common.sh"; export PFCTX_T_LIB_COMMON; sh "$probe_dir/run.sh") || return 1
    dir_val=$(printf '%s\n' "$out" | sed -n 's/^DIR=//p')
    lock_val=$(printf '%s\n' "$out" | sed -n 's/^LOCK=//p')
    cache_val=$(printf '%s\n' "$out" | sed -n 's/^CACHE=//p')
    rlock_val=$(printf '%s\n' "$out" | sed -n 's/^RLOCK=//p')
    ev_val=$(printf '%s\n' "$out" | sed -n 's/^EV=//p')
    mode_val=$(printf '%s\n' "$out" | sed -n 's/^MODE=//p')
    [ -n "$dir_val" ] && [ "$mode_val" = "700" ] && [ ! -e "$dir_val" ] \
        && case "$lock_val" in "$dir_val"/*) true ;; *) false ;; esac \
        && case "$cache_val" in "$dir_val"/*) true ;; *) false ;; esac \
        && case "$rlock_val" in "$dir_val"/*) true ;; *) false ;; esac \
        && case "$ev_val" in "$dir_val"/*) true ;; *) false ;; esac
}

# run_case() and skip_case() come from lib_common.sh. The cases share state, so they run one by one.
# shellcheck disable=SC2034 # Read by run_case() in lib_common.sh.
PFCTX_CASE_JOBS=1

run_case 1 "Одиночный запуск ContextOnly" t01
run_case 2 "Одновременный запуск двух экземпляров" t02
run_case 3 "Одновременный запуск пяти экземпляров" t03
run_case 4 "Получение нового события во время обработки контекста" t04
run_case 5 "Повторное событие без изменения контекста" t05
run_case 6 "Подключение интерфейса во время обработки" t06
run_case 7 "Отключение интерфейса во время обработки" t07
run_case 8 "Изменение CD-ROM во время обработки" t08
run_case 9 "Отсутствие потери новых событий при завершении процесса" t09
run_case 10 "Ошибка получения блокировки" t10
run_case 11 "SIGTERM активного процесса" t11
run_case 12 "SIGKILL активного процесса и ненаследование FD" t12
run_case 13 "Повторный запуск после аварийного завершения" t13
run_case 14 "Отсутствие взаимной блокировки с ChangePassTool" t14
run_case 15 "Отсутствие взаимной блокировки со штатным /tmp/config.lock" t15
run_case 16 "Отсутствие параллельных вызовов ifconfig" t16
run_case 17 "Отсутствие параллельных вызовов route" t17
run_case 18 "Отсутствие параллельных перезапусков служб" t18
run_case 19 "Отсутствие преждевременного удаления net.pid" t19
run_case 20 "Отсутствие бесконечного повторного запуска" t20
run_case 21 "Ошибка обновления XML_BASELINE_FILE" t21
run_case 22 "Несоответствие контрольной суммы исходному снимку" t22
run_case 23 "Дублирование XML-тегов authorizedkeys и конфликты опций ключей" t23
run_case 24 "Изоляция временных файлов тестового окружения" t24

echo "SUMMARY: PASS=$PASS_COUNT FAIL=$FAIL_COUNT SKIP=$SKIP_COUNT"
[ "$FAIL_COUNT" -eq 0 ]
