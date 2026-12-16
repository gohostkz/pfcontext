#!/bin/sh
# Stage 0.4.08: integrity of the source snapshot, ChangePassTool expected-change
# tracking, pfSense config.lock integration, atomic commit states, addsshkey.sh.
# PFCTX_SRC_DIR may point at another tree (e.g. a 0.4.07 snapshot) to reproduce
# defects on the previous implementation (RED phase).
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

for req in "$CONTEXT_ONLY" "$CHANGEPASS" "$SYNC_CONF" "$RELOAD_IFACE" "$ADDSSHKEY" "$FIXTURE_XML"; do
    if [ ! -f "$req" ]; then
        report_case "0" "Проверка файлов проекта ($req)" "FAIL" "missing_required_file"
        echo "SUMMARY: PASS=$PASS_COUNT FAIL=$FAIL_COUNT SKIP=$SKIP_COUNT"
        exit 1
    fi
done

TMPDIR_ROOT=$(mktemp -d "${TMPDIR:-/tmp}/pfctx_conc.XXXXXX")
trap 'rm -rf "$TMPDIR_ROOT"' EXIT
export PFCTX_LOGLEVEL_FILE="$TMPDIR_ROOT/loglevel"

MOCK_BIN="$TMPDIR_ROOT/bin"
INC_DIR="$TMPDIR_ROOT/inc"
mkdir -p "$MOCK_BIN" "$INC_DIR"
REAL_CP=$(command -v cp); REAL_MV=$(command -v mv); REAL_SYNC=$(command -v sync)
REAL_MKTEMP=$(command -v mktemp)

# ---- pfSense include mocks for ChangePassTool (write_config uses the real PHP flock on config.lock) ----
cat > "$INC_DIR/config.inc" <<'EOF'
<?php
$g = [];
function config_del_path($path) {}
function write_config($desc) {
    global $pfctx_new_hash, $pfctx_username;
    $path = getenv('MOCK_XML_FILE');
    $fp = fopen(getenv('PFCTX_CONFIG_LOCK'), 'w');
    $t0 = time();
    while (!flock($fp, LOCK_EX | LOCK_NB)) {
        if (time() - $t0 >= 5) { fwrite(STDERR, "mock write_config: lock timeout\n"); return false; }
        usleep(50000);
    }
    if (getenv('MOCK_CP_LOCK_LOG')) { file_put_contents(getenv('MOCK_CP_LOCK_LOG'), "acquired\n", FILE_APPEND); }
    $cmd = 'xml ed -L -u ' . escapeshellarg("//user[name='{$pfctx_username}']/bcrypt-hash")
         . ' -v ' . escapeshellarg($pfctx_new_hash);
    if (getenv('MOCK_UPDATE_REVISION') === '1') {
        $cmd .= ' -u /pfsense/revision/time -v 2000 -u /pfsense/revision/description -v "password changed" -u /pfsense/revision/username -v "(system)"';
    }
    $cmd .= ' ' . escapeshellarg($path);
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
cat > "$MOCK_BIN/pfSsh.php" <<EOF
#!/bin/sh
if [ "\${1:-}" = "playback" ] && [ "\${2:-}" = "restartallwan" ]; then
    if [ -n "\${RESTART_COUNT_FILE:-}" ]; then
        n=0; [ -f "\$RESTART_COUNT_FILE" ] && n=\$(cat "\$RESTART_COUNT_FILE")
        echo \$((n + 1)) > "\$RESTART_COUNT_FILE"
    fi
    exit 0
fi
if [ -n "\${CALL_COUNT_FILE:-}" ]; then
    n=0; [ -f "\$CALL_COUNT_FILE" ] && n=\$(cat "\$CALL_COUNT_FILE")
    echo \$((n + 1)) > "\$CALL_COUNT_FILE"
fi
"$PHP_REAL" -d "include_path=$INC_DIR" "$INC_DIR/pfSsh_runner.php" "\$@"
rc=\$?
if [ -n "\${MOCK_AFTER_CP_CMD:-}" ]; then sh -c "\$MOCK_AFTER_CP_CMD"; fi
exit \$rc
EOF
cat > "$MOCK_BIN/pfctl" <<'EOF'
#!/bin/sh
if [ -n "${PFCTL_COUNT_FILE:-}" ]; then
    n=0; [ -f "$PFCTL_COUNT_FILE" ] && n=$(cat "$PFCTL_COUNT_FILE")
    echo $((n + 1)) > "$PFCTL_COUNT_FILE"
fi
[ "${1:-}" = "-s" ] && [ "${2:-}" = "info" ] && echo "Status: Enabled"
exit 0
EOF
for n in ifconfig route; do
cat > "$MOCK_BIN/$n" <<EOF
#!/bin/sh
echo "$n \$*" >> "\${NET_LOG:-/dev/null}"
exit 0
EOF
done
cat > "$MOCK_BIN/xml" <<EOF
#!/bin/sh
if [ "\${1:-}" = "val" ] && [ -n "\${MOCK_FAIL_VAL_FILE:-}" ]; then
    for a in "\$@"; do last=\$a; done
    if [ "\$last" = "\$MOCK_FAIL_VAL_FILE" ]; then echo "Simulated xml val failure" >&2; exit 1; fi
fi
exec "$REAL_XMLSTARLET" "\$@"
EOF
cat > "$MOCK_BIN/mktemp" <<EOF
#!/bin/sh
if [ "\${MOCK_FAIL_MKTEMP:-0}" = "1" ]; then echo "Simulated mktemp failure" >&2; exit 1; fi
exec "$REAL_MKTEMP" "\$@"
EOF
cat > "$MOCK_BIN/cp" <<EOF
#!/bin/sh
if [ "\${MOCK_FAIL_CP:-0}" = "1" ]; then echo "Simulated cp failure" >&2; exit 1; fi
if [ -n "\${MOCK_CP_TORN_CMD:-}" ]; then
    head -c 100 "\$1" > "\$2"; sh -c "\$MOCK_CP_TORN_CMD"; tail -c +101 "\$1" >> "\$2"; exit 0
fi
"$REAL_CP" "\$@" || exit \$?
if [ -n "\${MOCK_CP_AFTER_CMD:-}" ]; then sh -c "\$MOCK_CP_AFTER_CMD"; fi
exit 0
EOF
cat > "$MOCK_BIN/mv" <<EOF
#!/bin/sh
_mv_dest=""; for _mv_arg in "\$@"; do _mv_dest="\$_mv_arg"; done
# Count XML renames, not the separately required write-ahead apply marker.
if [ -n "\${MV_COUNT_FILE:-}" ] && [ "\$_mv_dest" != "\${PFCTX_APPLY_PENDING_FILE:-}" ]; then
    n=0; [ -f "\$MV_COUNT_FILE" ] && n=\$(cat "\$MV_COUNT_FILE")
    echo \$((n + 1)) > "\$MV_COUNT_FILE"
fi
if [ "\${MOCK_FAIL_MV:-0}" = "1" ]; then echo "Simulated mv failure" >&2; exit 1; fi
if [ -n "\${MOCK_MV_HOOK_CMD:-}" ]; then sh -c "\$MOCK_MV_HOOK_CMD" || exit 1; fi
exec "$REAL_MV" "\$@"
EOF
cat > "$MOCK_BIN/sync" <<EOF
#!/bin/sh
if [ -n "\${MOCK_SYNC_HOOK_CMD:-}" ]; then sh -c "\$MOCK_SYNC_HOOK_CMD"; fi
exec "$REAL_SYNC" "\$@"
EOF
# sync-conf.sh flushes with fsync(1) where it exists (/usr/bin/fsync on FreeBSD) and with sync otherwise:
# the same hook on both, so the injected change happens on pfSense too.
t_fsync_mock_install "$MOCK_BIN" || { echo "cannot install the fsync mock" >&2; exit 1; }
cat > "$MOCK_BIN/$T_LOCK_TOOL" <<EOF
#!/bin/sh
# Marker for t17: the holder subshell of lock.sh that called this lock tool (it lives for the whole wait
# with either tool: flock waits in the kernel, "lockf -t 0" is run again in a poll loop) and dev:inode of
# the lock file on fd 3, read through php://fd (FreeBSD has no /dev/fd/3 without fdescfs).
if [ -n "\${MOCK_FLOCK_MARK:-}" ]; then
    { echo "\$PPID"; "$PHP_REAL" -r '\$s = @fstat(fopen("php://fd/3", "r")); if (\$s) { echo \$s["dev"], ":", \$s["ino"], "\\n"; }'; } > "\$MOCK_FLOCK_MARK"
fi
exec "$T_LOCK_BIN" "\$@"
EOF
chmod +x "$MOCK_BIN"/*
# The hash tools ContextOnly needs, by absolute path: pfSense keeps md5/md5sum/sha256 in /sbin, which the
# sandbox PATH ($MOCK_BIN:$T_SYS_PATH) never contains.
if ! t_hash_tools_install "$MOCK_BIN"; then
    report_case "0" "Подготовка песочницы (md5/sha256 в MOCK_BIN)" "FAIL" "hash_tools_install_failed"
    echo "SUMMARY: PASS=$PASS_COUNT FAIL=$FAIL_COUNT SKIP=$SKIP_COUNT"
    exit 1
fi

FAKE_MD5_FAIL="$TMPDIR_ROOT/fake_md5_fail"; FAKE_MD5_EMPTY="$TMPDIR_ROOT/fake_md5_empty"
mkdir -p "$FAKE_MD5_FAIL" "$FAKE_MD5_EMPTY"
# lock.sh prefers md5 (FreeBSD) to md5sum: each fake directory holds both, or the real md5 that
# t_hash_tools_install put into $MOCK_BIN would be used on pfSense and the fault never injected.
printf '#!/bin/sh\necho "0123456789abcdef0123456789abcdef  -"\nexit 1\n' > "$FAKE_MD5_FAIL/md5sum"
printf '#!/bin/sh\necho "0123456789abcdef0123456789abcdef"\nexit 1\n' > "$FAKE_MD5_FAIL/md5"
printf '#!/bin/sh\necho ""\nexit 0\n' > "$FAKE_MD5_EMPTY/md5sum"
printf '#!/bin/sh\necho ""\nexit 0\n' > "$FAKE_MD5_EMPTY/md5"
chmod +x "$FAKE_MD5_FAIL/md5sum" "$FAKE_MD5_FAIL/md5" "$FAKE_MD5_EMPTY/md5sum" "$FAKE_MD5_EMPTY/md5"

export REAL_XMLSTARLET_BIN="$REAL_XMLSTARLET"
# Never the host's PATH (on pfSense as root it holds /sbin and /usr/local/sbin: real ifconfig, route,
# sysctl, pfSsh.php). Hash tools by absolute path, the rest from the system directories (T_SYS_PATH).
t_hash_tools_install "$MOCK_BIN" || { echo "cannot install hash tool wrappers" >&2; exit 1; }
export PATH="$MOCK_BIN:$T_SYS_PATH"

# reload-iface.sh is sourced from a copy whose host paths point into the sandbox: /etc/rc.reload_all (a
# mock that fails loudly: no case may reach it), the pf pid file and resolv.conf of the host.
cat > "$MOCK_BIN/rc.reload_all" <<'EOF'
#!/bin/sh
echo "rc.reload_all mock: a sandbox reached the service reload" >&2
exit 97
EOF
chmod +x "$MOCK_BIN/rc.reload_all"
# lock.sh and net-state.sh sit next to it: reload-iface.sh looks there before /etc/context.d/modules.
mkdir -p "$TMPDIR_ROOT/modules" || exit 1
for _m in lock.sh net-state.sh; do
    cp "$(dirname -- "$RELOAD_IFACE")/$_m" "$TMPDIR_ROOT/modules/$_m" || exit 1
done
sed -e "s|/etc/rc.reload_all|$MOCK_BIN/rc.reload_all|g" \
    -e "s|/var/run/pfctlcontext.pid|$TMPDIR_ROOT/pfctlcontext.pid|g" \
    -e "s|/etc/resolv.conf|$TMPDIR_ROOT/resolv.conf|g" \
    "$RELOAD_IFACE" > "$TMPDIR_ROOT/modules/reload-iface.sh" || exit 1
RELOAD_IFACE="$TMPDIR_ROOT/modules/reload-iface.sh"

PASS_BLOCK="$TMPDIR_ROOT/pass_block.sh"
sed -n '/^# --- Password override logic ---$/,/^# --- Gateway and default route configuration ---$/p' "$CONTEXT_ONLY" | sed '$d' > "$PASS_BLOCK"
TAIL_BLOCK="$TMPDIR_ROOT/tail_block.sh"
sed -n '/^# Remove the PID file after successful completion of operations/,$p' "$CONTEXT_ONLY" > "$TAIL_BLOCK"

# ---- helpers ----
file_md5() { "$REAL_MD5SUM" "$1" | awk '{print $1}'; }
file_mode() { t_file_mode "$1"; }
xsel() { "$REAL_XMLSTARLET" sel -t -v "$1" "$2"; }
count_own_tmp() { find "$1" -maxdepth 1 -name '.config.xml.tmp.*' | wc -l | awk '{print $1}'; }
count_lines() { if [ -f "$1" ]; then wc -l < "$1" | awk '{print $1}'; else echo 0; fi; }
verify_pw() { printf '%s\n%s' "$2" "$1" | "$PHP_REAL" -r '$p = explode("\n", stream_get_contents(STDIN), 2); exit(password_verify($p[1], $p[0]) ? 0 : 1);'; }
admin_hash() { "$REAL_XMLSTARLET" sel -t -m "//user[name='admin']" -v "bcrypt-hash" -n "$1"; }
wait_for_file() { _wait_for_file_n "$1" 600; }
lock_free() { t_lock_try "$PFCTX_CONFIG_LOCK"; }

build_xml() {
    h=$("$PHP_REAL" -r 'echo password_hash("initial_password", PASSWORD_BCRYPT);')
    sed "s|__BCRYPT_HASH__|$h|" "$FIXTURE_XML" | awk '/<\/pfsense>/{print "  <revision><time>1000</time><description>old</description><username>init</username></revision>"} {print}' > "$1"
}

reset_env() {
    for v in MOCK_FAIL_MKTEMP MOCK_FAIL_CP MOCK_CP_TORN_CMD MOCK_CP_AFTER_CMD MOCK_FAIL_MV MOCK_MV_HOOK_CMD \
             MOCK_SYNC_HOOK_CMD MOCK_FLOCK_MARK MOCK_FAIL_VAL_FILE MOCK_AFTER_CP_CMD MOCK_UPDATE_REVISION \
             MOCK_CP_LOCK_LOG PFCTX_FORCE_CHOWN NET_LOG \
             XML_BASELINE_HASH XML_BASELINE_TRACKED; do
        unset "$v" 2>/dev/null || true
    done
    # Sandbox paths are reset to sandbox values, never unset: unset falls back to the host defaults
    # /tmp/config.cache and /root/.ssh/authorized_keys (VM4: t23 deleted the host config.cache).
    export PFCTX_CONFIG_CACHE="${d:?reset_env needs the case dir}/config.cache"
    export AUTHORIZED_KEYS_FILE="$d/no_root_home/.ssh/authorized_keys"
    PASSWORD_SYNC_FAILED="NO"; XML_SYNC_FAILED="NO"; CONTEXT_ERROR="NO"
    RC_RELOAD_ALL="NO"; RC_RELOAD_IFACE="NO"; PFCTL=""; PASSWORD_ROOT=""; PASSWORD=""; SSH_PUBLIC_KEY=""
    export PASSWORD_SYNC_FAILED XML_SYNC_FAILED CONTEXT_ERROR RC_RELOAD_ALL RC_RELOAD_IFACE
}

new_case() {
    d="$TMPDIR_ROOT/$1"; mkdir -p "$d/backup" "$d/tmp" "$d/mnt"
    reset_env
    xml_file="$d/config.xml"; backup_xml_file="$d/backup.xml"; LOG="$d/ctx.log"; PID="$d/net.pid"
    build_xml "$xml_file"
    : > "$LOG"; echo add > "$PID"
    export TMPDIR="$d/tmp" PFCTX_CONFIG_LOCK="$d/config.lock" PFCTX_LOCK_TIMEOUT=5 PFCTX_CONFIG_CACHE="$d/config.cache"
    export PFCTX_RUN_LOCK="$d/pfcontext.lock" PFCTX_EVENT_DIR="$d/events" PFCTX_MODULES_DIR="$SRC_DIR/etc/context.d/modules"
    mkdir -p "$PFCTX_EVENT_DIR"
    MV_COUNT_FILE="$d/mv.cnt"; RESTART_COUNT_FILE="$d/restart.cnt"; PFCTL_COUNT_FILE="$d/pfctl.cnt"
    CALL_COUNT_FILE="$d/calls.cnt"; NET_LOG="$d/net.log"
    echo 0 > "$MV_COUNT_FILE"; echo 0 > "$RESTART_COUNT_FILE"; echo 0 > "$PFCTL_COUNT_FILE"; echo 0 > "$CALL_COUNT_FILE"; : > "$NET_LOG"
    export MV_COUNT_FILE RESTART_COUNT_FILE PFCTL_COUNT_FILE CALL_COUNT_FILE NET_LOG
    MOCK_XML_FILE="$xml_file"; export MOCK_XML_FILE
}

# backup_xml_file := xml_file with hostname $1 ; baseline := hash(xml_file)
prep_backup() {
    "$REAL_CP" "$xml_file" "$backup_xml_file"
    sed "s|<hostname>pfsense-test</hostname>|<hostname>$1</hostname>|" "$backup_xml_file" > "$backup_xml_file.n" && "$REAL_MV" "$backup_xml_file.n" "$backup_xml_file"
    XML_BASELINE_HASH=$(file_md5 "$xml_file"); XML_BASELINE_TRACKED="YES"; export XML_BASELINE_HASH XML_BASELINE_TRACKED
}
ext_edit() { "$REAL_XMLSTARLET" ed -L -u "//system/$1" -v "$2" "$xml_file"; }

run_sync() {
    . "$SYNC_CONF"
    . "$RELOAD_IFACE"
    tail_rc=0
    ( . "$TAIL_BLOCK" ) || tail_rc=$?
}

# Build and run the real head of ContextOnly (snapshot section) with sandboxed paths; then probe network mocks.
run_head() {
    path_prefix="$1"; extra="${2:-}"
    sed -n '1,/^: "\${WAN_GATEWAY:=}"/p' "$CONTEXT_ONLY" | sed '$d' \
      | sed -e "s|/cf/conf/config.xml|$d/config.xml|g" -e "s|/cf/conf/backup/|$d/backup/|g" \
            -e "s|/var/log/context.log|$d/ctx.log|g" -e "s|/etc/context.d/net.pid|$d/net.pid|g" \
            -e "s|/mnt/context|$d/mnt|g" -e "s|/dev/cd0|$d/cd0|g" \
            -e "s|^PATH=.*|PATH=$path_prefix$MOCK_BIN:$T_SYS_PATH|" > "$d/head.sh"
    printf '%s\n' "$extra" >> "$d/head.sh"
    printf '%s\n' 'ifconfig -l; route -n get default; echo REACHED_NET' >> "$d/head.sh"
    printf '%s\n' 'echo "BASE=${XML_BASELINE_HASH:-}"; echo "COPY=$('"$REAL_MD5SUM"' "$backup_xml_file" 2>/dev/null | cut -d" " -f1)"' >> "$d/head.sh"
    head_rc=0
    sh "$d/head.sh" > "$d/head.out" 2>&1 || head_rc=$?
}
head_blocked() { [ "$head_rc" -eq 1 ] && ! grep -q REACHED_NET "$d/head.out" && [ "$(count_lines "$d/net.log")" -eq 0 ] && [ -f "$d/net.pid" ]; }

# ---------------------------------------------------------------- 1
t01() {
    new_case t01
    export MOCK_CP_AFTER_CMD="[ -e '$d/hooked' ] || { : > '$d/hooked'; '$REAL_XMLSTARLET' ed -L -u //system/hostname -v race-after-copy '$xml_file'; }"
    run_head ""
    head_blocked && grep -q 'race-after-copy' "$xml_file" && [ ! -e "$(ls "$d"/backup/config.xml.* 2>/dev/null | head -n 1)" ]
}
# ---------------------------------------------------------------- 2
t02() {
    new_case t02
    export MOCK_CP_TORN_CMD="[ -e '$d/hooked' ] || { : > '$d/hooked'; '$REAL_XMLSTARLET' ed -L -u //system/hostname -v race-during-copy '$xml_file'; }"
    run_head ""
    head_blocked && grep -q 'race-during-copy' "$xml_file" && grep -q 'changed while creating' "$d/ctx.log"
}
# ---------------------------------------------------------------- 3
t03() {
    new_case t03
    run_head "$FAKE_MD5_FAIL:"
    head_blocked && grep -q 'checksum' "$d/ctx.log"
}
# ---------------------------------------------------------------- 4
t04() {
    new_case t04
    run_head "$FAKE_MD5_EMPTY:"
    head_blocked && grep -q 'checksum' "$d/ctx.log" || return 1
    # sync-conf.sh must also refuse to write when tracking is active with an empty baseline hash
    new_case t04b
    prep_backup "empty-hash-sync"
    XML_BASELINE_HASH=""; XML_BASELINE_TRACKED="YES"; export XML_BASELINE_HASH XML_BASELINE_TRACKED
    before=$(file_md5 "$xml_file")
    run_sync
    [ "$tail_rc" -eq 1 ] && [ "$XML_SYNC_FAILED" = "YES" ] && [ "$(cat "$MV_COUNT_FILE")" -eq 0 ] \
        && [ "$before" = "$(file_md5 "$xml_file")" ] && grep -q 'STATE=NOT_SAVED' "$LOG"
}
# ---------------------------------------------------------------- 5
t05() {
    new_case t05
    printf '<pfsense><system><hostname>broken</hostname>' > "$xml_file"
    before=$(file_md5 "$xml_file")
    run_head ""
    head_blocked && [ "$before" = "$(file_md5 "$xml_file")" ] && grep -q 'not a valid pfSense XML' "$d/ctx.log"
}
# ---------------------------------------------------------------- 6
t06() {
    new_case t06
    export MOCK_FAIL_CP=1
    run_head ""
    head_blocked && [ "$(count_lines "$d/net.log")" -eq 0 ] && grep -q 'failed to copy' "$d/ctx.log"
}
# ---------------------------------------------------------------- 7
t07() {
    new_case t07
    prep_backup "ctx-host"
    ext_edit domain "external.before"
    ext_md5=$(file_md5 "$xml_file")
    PASSWORD='PassBefore07!'
    . "$PASS_BLOCK"
    RC_RELOAD_IFACE="YES"
    run_sync
    [ "$tail_rc" -eq 1 ] && [ "$XML_SYNC_FAILED" = "YES" ] && [ "$CONTEXT_ERROR" = "YES" ] \
        && [ "$(cat "$CALL_COUNT_FILE")" -eq 0 ] && [ "$ext_md5" = "$(file_md5 "$xml_file")" ] \
        && [ "$(cat "$RESTART_COUNT_FILE")" -eq 0 ] && [ -f "$backup_xml_file" ] && [ -f "$PID" ]
}
# generic: independent third-party edit right after ChangePassTool (before baseline refresh)
after_cp_case() {
    new_case "$1"
    prep_backup "ctx-host"
    export MOCK_AFTER_CP_CMD="$2"
    export MOCK_UPDATE_REVISION=1
    PASSWORD="$3"
    . "$PASS_BLOCK"
    RC_RELOAD_IFACE="YES"; PFCTL="NO"
    run_sync
}
t08() {
    after_cp_case t08 "'$REAL_XMLSTARLET' ed -L -u //system/domain -v late.external.domain \"\$MOCK_XML_FILE\"" 'AfterCp08!Pass'
    h=$(admin_hash "$xml_file")
    [ "$tail_rc" -eq 1 ] && [ "$XML_SYNC_FAILED" = "YES" ] && [ "$CONTEXT_ERROR" = "YES" ] \
        && [ "$(xsel //system/domain "$xml_file")" = "late.external.domain" ] \
        && verify_pw 'AfterCp08!Pass' "$h" && [ "$(cat "$MV_COUNT_FILE")" -eq 0 ] \
        && [ "$(cat "$RESTART_COUNT_FILE")" -eq 0 ] && [ "$(cat "$PFCTL_COUNT_FILE")" -eq 0 ] \
        && [ -f "$backup_xml_file" ] && { [ -f "${backup_xml_file}.cp-pre" ] || [ -f "${backup_xml_file}.cp-post" ]; } \
        && [ -f "$PID" ]
}
# ---------------------------------------------------------------- 9
t09() {
    new_case t09
    prep_backup "ctx-host-09"
    export MOCK_UPDATE_REVISION=1 MOCK_CP_LOCK_LOG="$d/cp_lock.log"
    PASSWORD='Normal09!Pass'
    . "$PASS_BLOCK"
    RC_RELOAD_IFACE="YES"
    run_sync
    h=$(admin_hash "$xml_file")
    [ "$tail_rc" -eq 0 ] && [ "$XML_SYNC_FAILED" = "NO" ] && [ "$PASSWORD_SYNC_FAILED" = "NO" ] \
        && verify_pw 'Normal09!Pass' "$h" && ! verify_pw 'initial_password' "$h" \
        && [ "$(xsel //system/hostname "$xml_file")" = "ctx-host-09" ] \
        && [ "$(xsel /pfsense/revision/description "$xml_file")" = "password changed" ] \
        && [ "$(xsel /pfsense/revision/time "$xml_file")" = "2000" ] \
        && [ "$(count_lines "$d/cp_lock.log")" -eq 1 ] \
        && ! grep -q 'timed out waiting for pfSense config lock' "$LOG" \
        && lock_free && [ ! -f "$PID" ]
}
t10() {
    after_cp_case t10 "'$REAL_XMLSTARLET' ed -L -u //system/hostname -v webgui-hostname \"\$MOCK_XML_FILE\"" 'Host10!Pass'
    h=$(admin_hash "$xml_file")
    [ "$tail_rc" -eq 1 ] && [ "$XML_SYNC_FAILED" = "YES" ] && [ "$(xsel //system/hostname "$xml_file")" = "webgui-hostname" ] \
        && verify_pw 'Host10!Pass' "$h" && [ "$(cat "$MV_COUNT_FILE")" -eq 0 ] && [ "$(cat "$RESTART_COUNT_FILE")" -eq 0 ]
}
t11() {
    after_cp_case t11 "'$REAL_XMLSTARLET' ed -L -s //interfaces -t elem -n opt9 -v '' \"\$MOCK_XML_FILE\"" 'Iface11!Pass'
    h=$(admin_hash "$xml_file")
    [ "$tail_rc" -eq 1 ] && [ "$XML_SYNC_FAILED" = "YES" ] && [ "$("$REAL_XMLSTARLET" sel -t -v 'count(//interfaces/opt9)' "$xml_file")" = "1" ] \
        && verify_pw 'Iface11!Pass' "$h" && [ "$(cat "$MV_COUNT_FILE")" -eq 0 ] && [ "$(cat "$RESTART_COUNT_FILE")" -eq 0 ]
}
# ---------------------------------------------------------------- 12
t12() {
    new_case t12
    prep_backup "lock-host"
    export MOCK_MV_HOOK_CMD="if '$T_LOCK_BIN' $T_LOCK_NB '$PFCTX_CONFIG_LOCK' true; then echo FREE >> '$d/probe'; else echo BUSY >> '$d/probe'; fi; if '$PHP_REAL' -r '\$fp=fopen(getenv(\"PFCTX_CONFIG_LOCK\"),\"w\"); exit(flock(\$fp, LOCK_EX|LOCK_NB)?0:1);'; then echo PHP_FREE >> '$d/probe'; else echo PHP_BUSY >> '$d/probe'; fi"
    run_sync
    [ "$tail_rc" -eq 0 ] && grep -qx 'BUSY' "$d/probe" && grep -qx 'PHP_BUSY' "$d/probe" \
        && lock_free && [ -f "$PFCTX_CONFIG_LOCK" ] \
        && [ "$(file_mode "$PFCTX_CONFIG_LOCK")" = "666" ] && grep -q '<hostname>lock-host</hostname>' "$xml_file"
}
# ---------------------------------------------------------------- 13
t13() {
    new_case t13
    prep_backup "timeout-host"
    : > "$PFCTX_CONFIG_LOCK"
    : > "$d/gate"
    "$PHP_REAL" -r '
        $fp = fopen($argv[1], "w");
        if (!$fp || !flock($fp, LOCK_EX)) { exit(1); }
        file_put_contents($argv[2], "1");
        while (file_exists($argv[3])) { usleep(50000); }
        flock($fp, LOCK_UN);
        fclose($fp);
    ' "$PFCTX_CONFIG_LOCK" "$d/held" "$d/gate" &
    holder=$!
    wait_for_file "$d/held"
    PFCTX_LOCK_TIMEOUT=1; export PFCTX_LOCK_TIMEOUT
    before=$(file_md5 "$xml_file")
    run_sync
    rm -f "$d/gate"; wait "$holder" 2>/dev/null
    [ "$tail_rc" -eq 1 ] && [ "$XML_SYNC_FAILED" = "YES" ] && [ "$CONTEXT_ERROR" = "YES" ] \
        && [ "$before" = "$(file_md5 "$xml_file")" ] && [ "$(cat "$MV_COUNT_FILE")" -eq 0 ] \
        && grep -q 'timed out waiting for pfSense config lock' "$LOG" && grep -q 'STATE=NOT_SAVED' "$LOG" \
        && [ "$(count_own_tmp "$d")" -eq 0 ] && [ -f "$backup_xml_file" ]
}
# ---------------------------------------------------------------- 14
t14() {
    new_case t14
    prep_backup "release-on-error"
    export MOCK_FAIL_MV=1
    run_sync
    [ "$tail_rc" -eq 1 ] && lock_free && [ "$(ls "$d/tmp" | grep -c pfctx_lock)" -eq 0 ] && [ "$(count_own_tmp "$d")" -eq 0 ]
}
# ---------------------------------------------------------------- 15
t15() {
    new_case t15
    prep_backup "interrupted"
    before=$(file_md5 "$xml_file")
    export MOCK_MV_HOOK_CMD="[ -e '$d/go' ] && exit 1; : > '$d/in_lock'; while [ ! -e '$d/go' ]; do sleep 0.05; done; exit 1"
    ( . "$SYNC_CONF" ) &
    pid=$!
    wait_for_file "$d/in_lock" || return 1
    lock_free && return 1                       # must be held while inside the critical section
    kill -KILL "$pid"; : > "$d/go"
    wait "$pid" 2>/dev/null
    t_lock_wait 5 "$PFCTX_CONFIG_LOCK" || return 1   # holder noticed the dead parent and released
    [ "$before" = "$(file_md5 "$xml_file")" ] || return 1
    # SIGTERM: trap must clean own tmp and release the lock
    rm -f "$d/go" "$d/in_lock"; find "$d" -maxdepth 1 -name '.config.xml.tmp.*' -exec rm -f {} +
    ( . "$SYNC_CONF" ) &
    pid=$!
    wait_for_file "$d/in_lock" || return 1
    kill -TERM "$pid"; : > "$d/go"
    rc=0; wait "$pid" 2>/dev/null || rc=$?
    [ "$rc" -eq 130 ] && lock_free && [ "$(count_own_tmp "$d")" -eq 0 ] && [ "$before" = "$(file_md5 "$xml_file")" ] \
        && [ "$(ls "$d/tmp" | grep -c pfctx_lock)" -eq 0 ]
}
# Case 16 (no-deadlock with ChangePassTool) merged into t09 to eliminate duplicate scenario;
# numbering 17..35 preserved for stability.
# ---------------------------------------------------------------- 17
t17() {
    new_case t17
    # Control experiment, independent of the code under test: the sandbox must give exclusive flock(2)
    # locks at all. If it does not, nothing below proves anything, so the honest result is SKIP.
    : > "$d/ctl.lock"
    ( exec 9>"$d/ctl.lock"; t_lock_fd 9 || exit 1; : > "$d/ctl_held"; exec sleep 30 ) &
    _t17_ctl=$!
    _t17_ok=0
    if wait_for_file "$d/ctl_held" && ! t_lock_try "$d/ctl.lock"; then _t17_ok=1; fi
    kill "$_t17_ctl" 2>/dev/null; wait "$_t17_ctl" 2>/dev/null
    if [ "$_t17_ok" -ne 1 ]; then
        skip_case "flock(2) locks are not exclusive in this sandbox (control experiment failed)"
        return
    fi
    prep_backup "writer-A"
    "$REAL_CP" "$backup_xml_file" "$d/backupB.xml"
    sed 's|<hostname>writer-A</hostname>|<hostname>writer-B</hostname>|' "$d/backupB.xml" > "$d/backupB.n" && "$REAL_MV" "$d/backupB.n" "$d/backupB.xml"
    : > "$PFCTX_CONFIG_LOCK"
    (   MV_COUNT_FILE="$d/mvA.cnt"; export MV_COUNT_FILE; echo 0 > "$MV_COUNT_FILE"
        export MOCK_MV_HOOK_CMD="[ -e '$d/A_done' ] && exit 0; : > '$d/A_in_lock'; while [ ! -e '$d/go' ]; do sleep 0.05; done; : > '$d/A_done'; exit 0"
        LOG="$d/A.log"; . "$SYNC_CONF"; echo "$XML_SYNC_FAILED" > "$d/A.flag" ) &
    pa=$!
    wait_for_file "$d/A_in_lock" || return 1
    (   MV_COUNT_FILE="$d/mvB.cnt"; export MV_COUNT_FILE; echo 0 > "$MV_COUNT_FILE"
        backup_xml_file="$d/backupB.xml"; LOG="$d/B.log"; MOCK_FLOCK_MARK="$d/B_at_flock"; export MOCK_FLOCK_MARK
        . "$SYNC_CONF"; echo "$XML_SYNC_FAILED" > "$d/B.flag" ) &
    pb=$!
    wait_for_file "$d/B_at_flock" || return 1
    # The lock tool mock wrote the PID of B's lock holder and the dev:inode of the lock file on its fd 3;
    # wait for both lines.
    i=0; bpid=""; binode=""
    while [ "$i" -lt 100 ] && [ -z "$binode" ]; do
        bpid=$(sed -n 1p "$d/B_at_flock"); binode=$(sed -n 2p "$d/B_at_flock")
        [ -n "$binode" ] || sleep 0.05
        i=$((i + 1))
    done
    [ -n "$bpid" ] && [ "$bpid" != "$pa" ] || return 1
    [ "$binode" = "$(t_path_devino "$PHP_REAL" "$PFCTX_CONFIG_LOCK")" ] || return 1   # B waits on the very lock file A holds
    # B is waiting on A when, in two probes at least 0.3 s apart, its lock holder is alive, a third
    # process (this shell) is still refused the lock, and B has neither written nor finished.
    # No /proc/locks and no wchan: only flock(2) itself and the counters of the case.
    mv0=$(cat "$d/mvB.cnt")
    probe=0
    while [ "$probe" -lt 2 ]; do
        kill -0 "$bpid" 2>/dev/null || return 1
        ! lock_free || return 1
        [ ! -e "$d/B.flag" ] && [ "$(cat "$d/mvB.cnt")" = "$mv0" ] || return 1
        probe=$((probe + 1))
        [ "$probe" -ge 2 ] || sleep 0.3
    done
    : > "$d/go"
    wait "$pa"; wait "$pb"
    [ "$(cat "$d/A.flag")" = "NO" ] && [ "$(cat "$d/B.flag")" = "YES" ] \
        && [ "$(xsel //system/hostname "$xml_file")" = "writer-A" ] && [ "$(cat "$d/mvB.cnt")" -eq 0 ] \
        && grep -q 'concurrent modification' "$d/B.log" && lock_free
}
# ---------------------------------------------------------------- 18
t18() {
    new_case t18
    prep_backup "ctx-host-18"
    export MOCK_SYNC_HOOK_CMD="[ -e '$d/hooked' ] || { : > '$d/hooked'; '$REAL_XMLSTARLET' ed -L -u //system/domain -v before.rename.external '$xml_file'; }"
    export RC_RELOAD_IFACE="YES"
    run_sync
    [ "$tail_rc" -eq 1 ] && [ "$XML_SYNC_FAILED" = "YES" ] && [ "$(xsel //system/domain "$xml_file")" = "before.rename.external" ] \
        && [ "$(cat "$MV_COUNT_FILE")" -eq 0 ] && [ "$(count_own_tmp "$d")" -eq 0 ] && [ "$(cat "$RESTART_COUNT_FILE")" -eq 0 ] \
        && grep -q 'concurrent modification' "$LOG" && lock_free
}
# ---------------------------------------------------------------- 19
t19() {
    new_case t19
    prep_backup "post-verify-fail"
    export MOCK_FAIL_VAL_FILE="$xml_file" RC_RELOAD_IFACE="YES"
    run_sync
    saved_ok=0; cmp -s "$backup_xml_file" "$xml_file" && saved_ok=1
    [ "$tail_rc" -eq 1 ] && [ "$XML_SYNC_FAILED" = "YES" ] && [ "$saved_ok" -eq 1 ] \
        && grep -q 'STATE=SAVED_UNVERIFIED' "$LOG" && ! grep -qi 'config.xml unchanged' "$LOG" \
        && ! grep -qi 'due to unsaved config.xml' "$LOG" \
        && [ "$(cat "$RESTART_COUNT_FILE")" -eq 0 ] && [ -f "$PID" ] || return 1
    # stale config.cache that cannot be removed after a successful rename
    new_case t19b
    prep_backup "cache-stuck"
    mkdir -p "$d/cachedir"; export PFCTX_CONFIG_CACHE="$d/cachedir"
    run_sync
    cmp -s "$backup_xml_file" "$xml_file" && [ "$tail_rc" -eq 1 ] && grep -q 'STATE=SAVED_UNVERIFIED' "$LOG" \
        && grep -q 'config.cache' "$LOG" && ! grep -qi 'due to unsaved config.xml' "$LOG"
}
# ---------------------------------------------------------------- 20 / 21 / 22 (addsshkey.sh)
K1="ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIExistingKey1 existing@host"
K2="ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAINewContextKey2 ctx@host"
ssh_case() {
    new_case "$1"
    printf '%s\n' "$K1" | base64 | tr -d '\n' > "$d/k1.b64"
    "$REAL_XMLSTARLET" ed -L -s "//user[name='admin']" -t elem -n authorizedkeys -v "$(cat "$d/k1.b64")" "$xml_file"
    prep_backup "pfsense-test"
    mkdir -p "$d/ssh"; printf '%s\n' "$K1" > "$d/ssh/authorized_keys"; chmod 600 "$d/ssh/authorized_keys"
    AUTHORIZED_KEYS_FILE="$d/ssh/authorized_keys"; export AUTHORIZED_KEYS_FILE
    . "$SYNC_CONF"      # defines the shared helpers; nothing differs, so it is a no-op sync
}
xml_keys() { xsel "//user[name='admin']/authorizedkeys" "$xml_file" | base64 -d; }
t20() {
    ssh_case t20
    SSH_PUBLIC_KEY="$K2"; . "$ADDSSHKEY"; rc1=$XML_SYNC_FAILED
    SSH_PUBLIC_KEY="$K2"; . "$ADDSSHKEY"
    [ "$rc1" = "NO" ] && [ "$XML_SYNC_FAILED" = "NO" ] \
        && [ "$(xml_keys | grep -Fxc "$K1")" -eq 1 ] && [ "$(xml_keys | grep -Fxc "$K2")" -eq 1 ] \
        && [ "$(grep -Fxc "$K1" "$AUTHORIZED_KEYS_FILE")" -eq 1 ] && [ "$(grep -Fxc "$K2" "$AUTHORIZED_KEYS_FILE")" -eq 1 ] \
        && [ "$(file_mode "$AUTHORIZED_KEYS_FILE")" = "600" ] && lock_free && [ "$(count_own_tmp "$d")" -eq 0 ] || return 1
    # (a) authorized_keys without trailing newline must not concatenate K1 and K2 on one line
    ssh_case t20a
    printf '%s' "$K1" > "$AUTHORIZED_KEYS_FILE"
    SSH_PUBLIC_KEY="$K2"; . "$ADDSSHKEY"
    [ "$XML_SYNC_FAILED" = "NO" ] && [ "$(grep -Fxc "$K1" "$AUTHORIZED_KEYS_FILE")" -eq 1 ] \
        && [ "$(grep -Fxc "$K2" "$AUTHORIZED_KEYS_FILE")" -eq 1 ] || return 1
    # (b) key already in authorized_keys but missing from config.xml (<authorizedkeys> absent) must update XML
    new_case t20b
    prep_backup "pfsense-test"
    mkdir -p "$d/ssh"; AUTHORIZED_KEYS_FILE="$d/ssh/authorized_keys"; export AUTHORIZED_KEYS_FILE
    printf '%s\n' "$K2" > "$AUTHORIZED_KEYS_FILE"; chmod 600 "$AUTHORIZED_KEYS_FILE"
    . "$SYNC_CONF"
    SSH_PUBLIC_KEY="$K2"; . "$ADDSSHKEY"
    [ "$XML_SYNC_FAILED" = "NO" ] && [ "$(xml_keys | grep -Fxc "$K2")" -eq 1 ] || return 1
    # (c) invalid base64 in existing <authorizedkeys> must fail safely without overwriting it
    new_case t20c
    "$REAL_XMLSTARLET" ed -L -s "//user[name='admin']" -t elem -n authorizedkeys -v '!!!not-valid-base64!!!' "$xml_file"
    prep_backup "pfsense-test"
    mkdir -p "$d/ssh"; printf '%s\n' "$K1" > "$d/ssh/authorized_keys"; chmod 600 "$d/ssh/authorized_keys"
    AUTHORIZED_KEYS_FILE="$d/ssh/authorized_keys"; export AUTHORIZED_KEYS_FILE
    . "$SYNC_CONF"
    SSH_PUBLIC_KEY="$K2"; . "$ADDSSHKEY"
    [ "$XML_SYNC_FAILED" = "YES" ] && [ "$CONTEXT_ERROR" = "YES" ] \
        && [ "$(xsel "//user[name='admin']/authorizedkeys" "$xml_file")" = "!!!not-valid-base64!!!" ]
}
t21() {
    ssh_case t21
    ext_edit hostname "external-before-ssh"
    SSH_PUBLIC_KEY="$K2"; . "$ADDSSHKEY"
    [ "$(xsel //system/hostname "$xml_file")" = "external-before-ssh" ] && [ "$(xml_keys | grep -Fxc "$K2")" -eq 1 ] \
        && [ "$(xml_keys | grep -Fxc "$K1")" -eq 1 ] || return 1
    # external change between reading the XML and committing it must be detected, not overwritten
    ssh_case t21b
    export MOCK_SYNC_HOOK_CMD="[ -e '$d/hooked' ] || { : > '$d/hooked'; '$REAL_XMLSTARLET' ed -L -u //system/domain -v during.ssh.external '$xml_file'; }"
    SSH_PUBLIC_KEY="$K2"; . "$ADDSSHKEY"
    [ "$XML_SYNC_FAILED" = "YES" ] && [ "$(xsel //system/domain "$xml_file")" = "during.ssh.external" ] \
        && [ "$(xml_keys | grep -Fxc "$K2")" -eq 0 ] && [ "$(xml_keys | grep -Fxc "$K1")" -eq 1 ] \
        && ! grep -Fxq "$K2" "$AUTHORIZED_KEYS_FILE" && grep -Fxq "$K1" "$AUTHORIZED_KEYS_FILE"
}
t22() {
    ssh_case t22
    export MOCK_FAIL_MV=1
    SSH_PUBLIC_KEY="$K2"; . "$ADDSSHKEY"
    [ "$XML_SYNC_FAILED" = "YES" ] && ! grep -Fxq "$K2" "$AUTHORIZED_KEYS_FILE" && grep -Fxq "$K1" "$AUTHORIZED_KEYS_FILE" \
        && [ "$(xml_keys | grep -Fxc "$K1")" -eq 1 ] && [ "$(xml_keys | grep -Fxc "$K2")" -eq 0 ] || return 1
    ssh_case t22b
    : > "$d/notadir"; AUTHORIZED_KEYS_FILE="$d/notadir/authorized_keys"; export AUTHORIZED_KEYS_FILE
    SSH_PUBLIC_KEY="$K2"; . "$ADDSSHKEY"
    [ "$XML_SYNC_FAILED" = "YES" ] && [ "$CONTEXT_ERROR" = "YES" ] && [ "$(xml_keys | grep -Fxc "$K1")" -eq 1 ] \
        && [ "$(xml_keys | grep -Fxc "$K2")" -eq 1 ] && grep -Fxq "$K1" "$d/ssh/authorized_keys" \
        && grep -q 'XML_UPDATED_AUTHORIZED_KEYS_FAILED' "$LOG"
}
# ---------------------------------------------------------------- 23
t23() {
    new_case t23
    prep_backup "retry-host"
    export MOCK_SYNC_HOOK_CMD="[ -e '$d/hooked' ] || { : > '$d/hooked'; '$REAL_XMLSTARLET' ed -L -u //system/domain -v conflict.external '$xml_file'; }"
    run_sync
    [ "$tail_rc" -eq 1 ] && [ -f "$PID" ] && [ -f "$backup_xml_file" ] && [ "$(xsel //system/domain "$xml_file")" = "conflict.external" ] || return 1
    # next run: fresh snapshot of the current config + the same context change
    reset_env; unset MOCK_SYNC_HOOK_CMD
    backup_xml_file="$d/backup2.xml"; prep_backup "retry-host"
    echo 0 > "$MV_COUNT_FILE"; echo 0 > "$RESTART_COUNT_FILE"
    RC_RELOAD_IFACE="YES"
    run_sync
    [ "$tail_rc" -eq 0 ] && [ "$(xsel //system/hostname "$xml_file")" = "retry-host" ] && [ "$(xsel //system/domain "$xml_file")" = "conflict.external" ] \
        && [ ! -f "$PID" ] && [ "$(cat "$RESTART_COUNT_FILE")" -eq 1 ] || return 1
    # identical re-run is idempotent
    backup_xml_file="$d/backup3.xml"; prep_backup "retry-host"; echo 0 > "$MV_COUNT_FILE"
    run_sync
    [ "$tail_rc" -eq 0 ] && [ "$(cat "$MV_COUNT_FILE")" -eq 0 ] && [ ! -f "$backup_xml_file" ]
}
# ---------------------------------------------------------------- 24
t24() {
    new_case t24
    mkdir -p "$d/mnt"
    cat > "$d/mnt/context.sh" <<'EOF'
PATH=/tmp/evil
CONTEXT_FILE=/tmp/evil.sh
XML_BASELINE_FILE=/tmp/evil.base
XML_BASELINE_HASH=deadbeefdeadbeefdeadbeefdeadbeef
XML_BASELINE_TRACKED=NO
XML_SYNC_FAILED=YES
CONTEXT_ERROR=YES
xml_file=/etc/passwd
backup_xml_file=/tmp/evil.xml
LOG=/dev/null
PID=/tmp/evil.pid
PFCTX_CONFIG_LOCK=/tmp/evil.lock
PFCTX_LOCK_TIMEOUT=0
WAN_GATEWAY=192.0.2.1
EOF
    sed -n '1,/^: "\${WAN_GATEWAY:=}"/p' "$CONTEXT_ONLY" | sed '$d' \
      | sed -e "s|/cf/conf/config.xml|$d/config.xml|g" -e "s|/cf/conf/backup/|$d/backup/|g" \
            -e "s|/var/log/context.log|$d/ctx.log|g" -e "s|/etc/context.d/net.pid|$d/net.pid|g" \
            -e "s|/mnt/context|$d/mnt|g" -e "s|/dev/cd0|$d/cd0|g" \
            -e "s|^PATH=.*|PATH=$MOCK_BIN:$T_SYS_PATH|" > "$d/head.sh"
    sed -n '/^: "\${WAN_GATEWAY:=}"/,/^# Mount the CD-ROM if it is not mounted yet$/p' "$CONTEXT_ONLY" | sed '$d' >> "$d/head.sh"
    sed -n '/^# Mount the CD-ROM if it is not mounted yet$/,/^# Unmount the disk after all operations are complete$/p' "$CONTEXT_ONLY" | sed '$d' \
      | sed -e "s|/mnt/context|$d/mnt|g" -e "s|/dev/cd0|$d/cd0|g" >> "$d/head.sh"
    cat >> "$d/head.sh" <<'EOF'
echo "PATHV=$PATH"; echo "CTXF=$CONTEXT_FILE"
echo "XML=$xml_file"; echo "BAK=$backup_xml_file"; echo "LOGV=$LOG"; echo "PIDV=$PID"
echo "BASEF=${XML_BASELINE_FILE:-}"
echo "TRK=${XML_BASELINE_TRACKED:-}"; echo "HASH=${XML_BASELINE_HASH:-}"
echo "XFAIL=${XML_SYNC_FAILED:-}"; echo "CERR=${CONTEXT_ERROR:-}"
echo "LOCKV=${PFCTX_CONFIG_LOCK:-}"; echo "TMO=${PFCTX_LOCK_TIMEOUT:-}"; echo "WAN=${WAN_GATEWAY:-}"
rm -f "${XML_BASELINE_FILE:-}"
EOF
    # The reference hash through the host's md5sum by absolute path (not in the sandbox PATH on pfSense).
    printf 'echo "REALHASH=$('"'%s'"' "$xml_file" | cut -d" " -f1)"\n' "$REAL_MD5SUM" >> "$d/head.sh"
    PFCTX_CONFIG_LOCK="$d/config.lock"; PFCTX_LOCK_TIMEOUT=5; export PFCTX_CONFIG_LOCK PFCTX_LOCK_TIMEOUT
    sh "$d/head.sh" > "$d/head.out" 2>&1 || return 1
    grep -qx "PATHV=$MOCK_BIN:$T_SYS_PATH" "$d/head.out" && grep -qx "CTXF=$d/mnt/context.sh" "$d/head.out" \
        && grep -qx "XML=$d/config.xml" "$d/head.out" && grep -q "^BAK=$d/backup/config.xml\." "$d/head.out" \
        && grep -qx "LOGV=$d/ctx.log" "$d/head.out" && grep -qx "PIDV=$d/net.pid" "$d/head.out" \
        && grep -q "^BASEF=$d/tmp/pfctx_base\." "$d/head.out" \
        && grep -qx "TRK=YES" "$d/head.out" && grep -qx "XFAIL=NO" "$d/head.out" && grep -qx "CERR=NO" "$d/head.out" \
        && grep -qx "LOCKV=$d/config.lock" "$d/head.out" && grep -qx "TMO=5" "$d/head.out" \
        && grep -qx "WAN=192.0.2.1" "$d/head.out" \
        && [ "$(grep '^HASH=' "$d/head.out" | cut -d= -f2)" = "$(grep '^REALHASH=' "$d/head.out" | cut -d= -f2)" ]
}

# lockf(1) for t25, t26 and t29 in directory $1: the host's own lockf (pfSense) or, on Linux, the model
# tests/fixtures/lockf_freebsd_model.php. Returns: 0 on success.
ccy_lockf_install() {
    if [ "$T_LOCK_TOOL" = "lockf" ]; then ln -sf "$T_LOCK_BIN" "$1/lockf"; else t_lockf_model_install "$PHP_REAL" "$1"; fi
}

# D-08/D-19: ownership of config.lock must be provable from the holder itself.
# FreeBSD lockf(1) (or tests/fixtures/lockf_freebsd_model.php on Linux): in command
# mode only lockf holds the lock (its child closes lockfd); fd mode locks a
# caller-owned descriptor and exits. Killing the real kernel-lock owner must
# never leave pfctx_flock_is_held true while another writer can take the lock.
t25() {
    d="$TMPDIR_ROOT/t25"; mkdir -p "$d/bin" "$d/tmp"
    ccy_lockf_install "$d/bin" || return 1
    ( PATH="$d/bin:$PATH"; TMPDIR="$d/tmp"; export PATH TMPDIR
      . "$SRC_DIR/etc/context.d/modules/lock.sh"
      command -v pfctx_flock_is_held >/dev/null 2>&1 || exit 1
      for sig in TERM KILL; do
          pfctx_flock_acquire "$d/config.lock" 2 8 _cfl 0666 || exit 1
          pfctx_flock_is_held _cfl || exit 1
          t_lock_try "$d/config.lock" && exit 1
          kill -"$sig" "$_cfl_pid" 2>/dev/null || true
          # Builtins only: nothing reaps the holder before the predicate runs.
          n=0; while [ "$n" -lt 4000 ]; do n=$((n + 1)); done
          if pfctx_flock_is_held _cfl; then
              # Claimed ownership must be real ownership.
              t_lock_try "$d/config.lock" && exit 1
          else
              [ "$sig" = KILL ] || exit 1
              t_lock_wait 2 "$d/config.lock" || exit 1
          fi
          pfctx_flock_release 8 _cfl
          t_lock_wait 2 "$d/config.lock" || exit 1
      done
      [ -z "$(ls -A "$d/tmp")" ] )
}

# D-02: with the FreeBSD lockf model a live child that inherited the FIFO fd
# keeps the lock after the parent releases with keep_if_held and after a
# process-group style SIGTERM to the holder; the lock ends with the child.
t26() {
    d="$TMPDIR_ROOT/t26"; mkdir -p "$d/bin" "$d/tmp"
    ccy_lockf_install "$d/bin" || return 1
    ( PATH="$d/bin:$PATH"; TMPDIR="$d/tmp"; export PATH TMPDIR
      . "$SRC_DIR/etc/context.d/modules/lock.sh"
      pfctx_flock_acquire "$d/resize.lock" 0 6 _rz_rl 0644 || exit 1
      holder="$_rz_rl_pid"
      ( while [ ! -e "$d/go" ]; do sleep 0.05; done ) &
      child=$!
      exec 6>&-
      pfctx_flock_release 6 _rz_rl keep_if_held
      kill -TERM "$holder" 2>/dev/null || true
      sleep 0.3
      t_lock_try "$d/resize.lock" && { : > "$d/go"; exit 1; }
      : > "$d/go"; wait "$child" 2>/dev/null || true
      t_lock_wait 5 "$d/resize.lock" || exit 1
      n=0; while kill -0 "$holder" 2>/dev/null && [ "$n" -lt 100 ]; do sleep 0.05; n=$((n + 1)); done
      [ -z "$(ls -A "$d/tmp")" ] )
}

# D-07/D-12: pfSense WebGUI local_user_set() rewrites authorized_keys before
# write_config() and outside config.lock. A user key written while addsshkey.sh
# builds its replacement (after cp, before rename) must not be overwritten.
t27() {
    ssh_case t27
    K3="ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIGuiWebGuiAddedKeyForRaceTest0000000000000 webgui@race"
    export MOCK_CP_AFTER_CMD="ls '$d/ssh'/.authorized_keys.tmp.* >/dev/null 2>&1 && [ ! -e '$d/hooked' ] && { : > '$d/hooked'; printf '%s\n%s\n' '$K1' '$K3' > '$AUTHORIZED_KEYS_FILE'; }; :"
    SSH_PUBLIC_KEY="$K2"; . "$ADDSSHKEY"
    unset MOCK_CP_AFTER_CMD
    [ -e "$d/hooked" ] && [ "$XML_SYNC_FAILED" = "YES" ] && [ "${PFCTX_ERROR_CLASS:-}" = "TRANSIENT" ] \
        && [ "$(grep -Fxc "$K3" "$AUTHORIZED_KEYS_FILE")" -eq 1 ] && [ "$(grep -Fxc "$K1" "$AUTHORIZED_KEYS_FILE")" -eq 1 ] \
        && lock_free && [ "$(count_own_tmp "$d")" -eq 0 ] && [ -z "$(ls -A "$d/ssh" | grep -v '^authorized_keys$')" ]
}

# D-07/D-12: a WebGUI save that drops the context key rewrites authorized_keys
# (same bytes, new write) before its write_config(); the key must not be
# resurrected in authorized_keys by a pending SSH apply.
t28() {
    ssh_case t28
    printf '%s\n%s\n' "$K1" "$K2" | base64 | tr -d '\n' > "$d/k12.b64"
    "$REAL_XMLSTARLET" ed -L -u "//user[name='admin']/authorizedkeys" -v "$(cat "$d/k12.b64")" "$xml_file"
    export MOCK_CP_AFTER_CMD="ls '$d/ssh'/.authorized_keys.tmp.* >/dev/null 2>&1 && [ ! -e '$d/hooked' ] && { : > '$d/hooked'; printf '%s\n' '$K1' > '$AUTHORIZED_KEYS_FILE'; }; :"
    SSH_PUBLIC_KEY="$K2"; . "$ADDSSHKEY"
    unset MOCK_CP_AFTER_CMD
    [ -e "$d/hooked" ] && [ "$XML_SYNC_FAILED" = "YES" ] && [ "${PFCTX_ERROR_CLASS:-}" = "TRANSIENT" ] \
        && [ "$(grep -Fxc "$K2" "$AUTHORIZED_KEYS_FILE")" -eq 0 ] && lock_free
}

# D-19: a parent killed while waiting for a contended lock must not leave an
# orphan holder: once the contender releases, the lock is free again and the
# handshake directory is gone (both lockf(1), real or the FreeBSD model, and flock(1) where it exists).
t29() {
    d="$TMPDIR_ROOT/t29"; mkdir -p "$d/bin" "$d/tmp"
    ccy_lockf_install "$d/bin" || return 1
    _t29_models="lockf"; [ "$T_LOCK_TOOL" = "flock" ] && _t29_models="lockf flock"
    for model in $_t29_models; do
        rm -f "$d/go" "$d/held"
        ( exec 9>>"$d/config.lock"; t_lock_fd 9; : > "$d/held"; while [ ! -e "$d/go" ]; do sleep 0.05; done ) &
        cpid=$!
        wait_for_file "$d/held" || return 1
        if [ "$model" = lockf ]; then mp="$d/bin:$PATH"; else mp="$PATH"; fi
        ( PATH="$mp"; TMPDIR="$d/tmp"; export PATH TMPDIR
          . "$SRC_DIR/etc/context.d/modules/lock.sh"
          pfctx_flock_acquire "$d/config.lock" 10 8 _cfl 0666 ) &
        wpid=$!
        sleep 0.5
        kill -KILL "$wpid"; wait "$wpid" 2>/dev/null || true
        : > "$d/go"; wait "$cpid" 2>/dev/null || true
        t_lock_wait 5 "$d/config.lock" || return 1
        n=0; while [ -n "$(ls -A "$d/tmp")" ] && [ "$n" -lt 100 ]; do sleep 0.05; n=$((n + 1)); done
        [ -z "$(ls -A "$d/tmp")" ] || return 1
        t_lock_try "$d/config.lock" || return 1
    done
}

# ND-02: SSH_PUBLIC_KEY may carry several keys (one per line). Every key must end
# up in config.xml and authorized_keys exactly once; existing user keys stay.
KA="ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIMultiKeyA ctx-a@host"
KB="ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIMultiKeyB ctx-b@host"
KU="ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIUserFileOnly user-file@host"
once() { [ "$(grep -Fxc "$1" "$AUTHORIZED_KEYS_FILE")" -eq 1 ] && [ "$(xml_keys | tr -d '\r' | grep -Fxc "$1")" -eq 1 ]; }
# Emulates pfSense local_user_set() (reboot, password change, user save).
pf_rewrite_ak() { xml_keys > "$AUTHORIZED_KEYS_FILE"; }

file_hash() { md5sum "$1" | cut -d' ' -f1; }

# first key already present, second missing; then pfSense rewrite and re-apply
t30() {
    ssh_case t30
    SSH_PUBLIC_KEY=$(printf '%s\n%s' "$K1" "$KA"); . "$ADDSSHKEY"
    [ "$XML_SYNC_FAILED" = "NO" ] && once "$K1" && once "$KA" && lock_free || return 1
    pf_rewrite_ak; once "$K1" && once "$KA" || return 1
    h1=$(file_hash "$xml_file"); h2=$(file_hash "$AUTHORIZED_KEYS_FILE"); : > "$LOG"
    . "$ADDSSHKEY"
    [ "$XML_SYNC_FAILED" = "NO" ] && [ "$(file_hash "$xml_file")" = "$h1" ] && [ "$(file_hash "$AUTHORIZED_KEYS_FILE")" = "$h2" ] \
        && grep -q 'RES:UNCHANGED' "$LOG" && ! grep -q 'RES:CHANGED' "$LOG" && [ "$(count_own_tmp "$d")" -eq 0 ]
}
# reverse order: new key first, existing second -> no duplicate of the existing one
t31() {
    ssh_case t31
    SSH_PUBLIC_KEY=$(printf '%s\n%s' "$KA" "$K1"); . "$ADDSSHKEY"
    [ "$XML_SYNC_FAILED" = "NO" ] && once "$K1" && once "$KA" \
        && [ "$(grep -c . "$AUTHORIZED_KEYS_FILE")" -eq 2 ] && [ "$(xml_keys | grep -c .)" -eq 2 ]
}
# several new keys with CRLF, blank and comment lines and a repeated key;
# a user key that exists only in authorized_keys stays there only
t32() {
    ssh_case t32
    printf '%s\n' "$KU" >> "$AUTHORIZED_KEYS_FILE"
    SSH_PUBLIC_KEY=$(printf '%s\r\n\r\n# note\r\n%s\r\n%s renamed\r\n%s\r\n' "$KA" "$KB" "${KA% *}" "$KB")
    . "$ADDSSHKEY"
    [ "$XML_SYNC_FAILED" = "NO" ] && once "$K1" && once "$KA" && once "$KB" \
        && [ "$(grep -Fxc "$KU" "$AUTHORIZED_KEYS_FILE")" -eq 1 ] && [ "$(xml_keys | grep -Fc "${KU% *}")" -eq 0 ] \
        && [ "$(grep -c . "$AUTHORIZED_KEYS_FILE")" -eq 4 ] && [ "$(xml_keys | grep -c .)" -eq 3 ] \
        && [ "$(grep -c "$(printf '\r')" "$AUTHORIZED_KEYS_FILE")" -eq 0 ]
}
# one bad or self-conflicting line refuses the whole update without claiming success
t33() {
    for bad in "not-a-key" "restrict ${KA}"; do
        ssh_case "t33_${bad%% *}"
        h1=$(file_hash "$xml_file"); h2=$(file_hash "$AUTHORIZED_KEYS_FILE"); : > "$LOG"
        SSH_PUBLIC_KEY=$(printf '%s\n%s\n%s' "$KA" "$bad" "$KB"); . "$ADDSSHKEY"
        [ "$XML_SYNC_FAILED" = "YES" ] && [ "$(file_hash "$xml_file")" = "$h1" ] \
            && [ "$(file_hash "$AUTHORIZED_KEYS_FILE")" = "$h2" ] \
            && ! grep -Eq 'RES:(CHANGED|UNCHANGED)\].*SSH' "$LOG" || return 1
    done
}
# the stores diverge in both directions: each receives exactly what it lacks
# (the native 0.4.27 case: second key only in authorized_keys, not in XML)
t34() {
    ssh_case t34
    printf '%s\n' "$KA" >> "$AUTHORIZED_KEYS_FILE"
    SSH_PUBLIC_KEY=$(printf '%s\n%s' "$K1" "$KA"); : > "$LOG"; . "$ADDSSHKEY"
    [ "$XML_SYNC_FAILED" = "NO" ] && once "$K1" && once "$KA" && ! grep -q 'already present' "$LOG" || return 1
    ssh_case t34b
    printf '%s\n%s\n' "$K1" "$KA" | base64 | tr -d '\n' > "$d/two.b64"
    "$REAL_XMLSTARLET" ed -L -u "//user[name='admin']/authorizedkeys" -v "$(cat "$d/two.b64")" "$xml_file"
    h1=$(file_hash "$xml_file")
    SSH_PUBLIC_KEY=$(printf '%s\n%s' "$K1" "$KA"); . "$ADDSSHKEY"
    [ "$XML_SYNC_FAILED" = "NO" ] && once "$K1" && once "$KA" && [ "$(file_hash "$xml_file")" = "$h1" ]
}

# ND-02 review: PHP diagnostics on stdout never become key lines, an inspector
# crash is never success, and no input line can truncate the requested list.
t35() {
    ssh_case t35
    mkdir -p "$d/bin"
    cat > "$d/bin/php" <<EOF
#!/bin/sh
echo "PHP Warning: PHP Startup: Unable to load dynamic library"
exec "$PHP_REAL" "\$@"
EOF
    chmod +x "$d/bin/php"
    ( PATH="$d/bin:$PATH"; SSH_PUBLIC_KEY=$(printf '%s\n%s' "$K1" "$KA"); . "$ADDSSHKEY"; [ "$XML_SYNC_FAILED" = "NO" ] ) || return 1
    once "$K1" && once "$KA" && ! grep -q 'PHP Warning' "$AUTHORIZED_KEYS_FILE" && ! xml_keys | grep -q 'PHP Warning' || return 1
    ssh_case t35b
    mkdir -p "$d/bin"; printf '#!/bin/sh\ncat >/dev/null 2>&1\nexit 255\n' > "$d/bin/php"; chmod +x "$d/bin/php"
    h1=$(file_hash "$xml_file"); h2=$(file_hash "$AUTHORIZED_KEYS_FILE"); : > "$LOG"
    ( PATH="$d/bin:$PATH"; SSH_PUBLIC_KEY="$KA"; . "$ADDSSHKEY"; [ "$XML_SYNC_FAILED" = "YES" ] && [ "$CONTEXT_ERROR" = "YES" ] ) || return 1
    [ "$(file_hash "$xml_file")" = "$h1" ] && [ "$(file_hash "$AUTHORIZED_KEYS_FILE")" = "$h2" ] && grep -q 'RES:ERROR' "$LOG" || return 1
    ssh_case t35c
    h1=$(file_hash "$xml_file"); h2=$(file_hash "$AUTHORIZED_KEYS_FILE")
    SSH_PUBLIC_KEY=$(printf '%s\n---PFCTX_SEP---\n%s' "$KA" "$KB"); . "$ADDSSHKEY"
    [ "$XML_SYNC_FAILED" = "YES" ] && [ "$(file_hash "$xml_file")" = "$h1" ] && [ "$(file_hash "$AUTHORIZED_KEYS_FILE")" = "$h2" ]
}

# run_case() and skip_case() come from lib_common.sh. The cases share state, so they run one by one.
# shellcheck disable=SC2034 # Read by run_case() in lib_common.sh.
PFCTX_CASE_JOBS=1

run_case 1 "Сторонняя правка между копированием XML и вычислением контрольной суммы" t01
run_case 2 "Сторонняя правка во время создания исходной копии" t02
run_case 3 "Ошибка вычисления контрольной суммы" t03
run_case 4 "Пустая контрольная сумма" t04
run_case 5 "Повреждённая исходная конфигурация" t05
run_case 6 "Ошибка подготовки исходной копии не вызывает ifconfig или route" t06
run_case 7 "Сторонняя правка перед ChangePassTool" t07
run_case 8 "Сторонняя правка после ChangePassTool" t08
run_case 9 "Штатная смена пароля без сторонних изменений и взаимной блокировки с ChangePassTool (hash + revision)" t09
run_case 10 "Смена пароля с одновременным изменением hostname сторонним процессом" t10
run_case 11 "Смена пароля с одновременным изменением интерфейсов сторонним процессом" t11
run_case 12 "Получение блокировки конфигурации" t12
run_case 13 "Таймаут получения блокировки" t13
run_case 14 "Освобождение блокировки при ошибке" t14
run_case 15 "Освобождение блокировки при прерывании процесса (KILL/TERM)" t15
run_case 17 "Два процесса, пытающихся одновременно сохранить конфигурацию" t17
run_case 18 "Стороннее изменение непосредственно перед атомарной заменой" t18
run_case 19 "Ошибка пост-проверки после успешного rename (SAVED_UNVERIFIED)" t19
run_case 20 "Сохранение существующих SSH-ключей и идемпотентность" t20
run_case 21 "Стороннее изменение XML перед и во время addsshkey.sh" t21
run_case 22 "Частичный отказ при обновлении SSH-ключей" t22
run_case 23 "Повторный запуск после обнаружения конфликта" t23
run_case 24 "Попытка переопределения служебных переменных через context.sh" t24
run_case 25 "D-08/D-19: владение config.lock подтверждается самим держателем (модель FreeBSD lockf)" t25
run_case 26 "D-02: живой дочерний мутатор сохраняет блокировку после TERM держателя (модель FreeBSD lockf)" t26
run_case 27 "D-07/D-12: ключ, записанный WebGUI во время обновления authorized_keys, сохраняется" t27
run_case 28 "D-07/D-12: удалённый через WebGUI ключ не воскрешается в authorized_keys" t28
run_case 29 "D-19: гибель ожидающего родителя не оставляет держателя блокировки" t29
run_case 30 "ND-02: первый ключ есть, второй добавляется; сохранность после перезаписи pfSense и идемпотентность" t30
run_case 31 "ND-02: обратный порядок ключей без дубликатов" t31
run_case 32 "ND-02: несколько ключей, CRLF/комментарии/повторы, пользовательские ключи сохраняются" t32
run_case 33 "ND-02: некорректная или конфликтующая строка отменяет всё обновление без ложного успеха" t33
run_case 34 "ND-02: расхождение XML и authorized_keys устраняется в обе стороны" t34
run_case 35 "ND-02: вывод PHP, сбой инспектора и строка-разделитель не дают ложного успеха" t35

echo "SUMMARY: PASS=$PASS_COUNT FAIL=$FAIL_COUNT SKIP=$SKIP_COUNT"
[ "$FAIL_COUNT" -eq 0 ]
