#!/bin/sh
set -eu

SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
# shellcheck source=tests/lib_common.sh
. "$SCRIPT_DIR/lib_common.sh"
REPO_DIR=$(CDPATH= cd -- "$SCRIPT_DIR/.." && pwd)

CONTEXT_ONLY="$REPO_DIR/etc/context.d/ContextOnly"
CHANGEPASS="$REPO_DIR/etc/phpshellsessions/ChangePassTool"
SYNC_CONF="$REPO_DIR/etc/context.d/modules/sync-conf.sh"
RELOAD_IFACE="$REPO_DIR/etc/context.d/modules/reload-iface.sh"
ADDSSHKEY="$REPO_DIR/etc/context.d/modules/addsshkey.sh"
FIXTURE_XML="$SCRIPT_DIR/fixtures/config.xml"
PFCTX_MODULES_DIR="${PFCTX_MODULES_DIR:-$REPO_DIR/etc/context.d/modules}"
export PFCTX_MODULES_DIR

PASS_COUNT=0
FAIL_COUNT=0
SKIP_COUNT=0


resolve_php_binary() { resolve_php_binary_from php php8.3 php8.2 php8.1 /opt/pf/php-tools/extracted/usr/bin/php8.3 /opt/pf/php-tools/extracted/usr/bin/php; }


PHP_REAL=$(resolve_php_binary || true)
if [ -z "$PHP_REAL" ]; then
    report_case "0" "Проверка зависимостей (PHP CLI)" "SKIP" "PHP binary not found"
    echo "SUMMARY: PASS=$PASS_COUNT FAIL=$FAIL_COUNT SKIP=$SKIP_COUNT"
    exit 0
fi

REAL_XMLSTARLET=$(resolve_xmlstarlet_binary || true)
if [ -z "$REAL_XMLSTARLET" ]; then
    report_case "0" "Проверка зависимостей (real xmlstarlet)" "SKIP" "xmlstarlet binary not found"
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

TMPDIR_ROOT=$(mktemp -d "${TMPDIR:-/tmp}/pfctx_sync.XXXXXX")
trap 'rm -rf "$TMPDIR_ROOT"' EXIT
export PFCTX_LOGLEVEL_FILE="$TMPDIR_ROOT/loglevel"

MOCK_BIN="$TMPDIR_ROOT/bin"
INC_DIR="$TMPDIR_ROOT/inc"
mkdir -p "$MOCK_BIN" "$INC_DIR"

REAL_MKTEMP=$(command -v mktemp)
REAL_CP=$(command -v cp)
REAL_MV=$(command -v mv)
REAL_CHMOD=$(command -v chmod)
REAL_DIFF=$(command -v diff)

# Mock pfSense includes for ChangePassTool (case 16/17)
cat > "$INC_DIR/config.inc" <<'EOF'
<?php
$g = [];
function config_del_path($path) {}
function write_config($desc) {
    global $pfctx_new_hash, $pfctx_username;
    $path = getenv('MOCK_XML_FILE');
    $cmd = 'MOCK_REAL_XML=1 xml ed -L -u ' . escapeshellarg("//user[name='{$pfctx_username}']/bcrypt-hash")
         . ' -v ' . escapeshellarg($pfctx_new_hash)
         . ' ' . escapeshellarg($path);
    $rc = 0;
    system($cmd, $rc);
    if ($rc !== 0) {
        return false;
    }
    return ['written' => true];
}
EOF

cat > "$INC_DIR/auth.inc" <<'EOF'
<?php
function index_users() { return []; }
function getUserEntry($username) {
    global $pfctx_username;
    $pfctx_username = $username;
    $path = getenv('MOCK_XML_FILE');
    if ($username !== 'admin') {
        return ['item' => null];
    }
    $hash = trim((string)shell_exec('MOCK_REAL_XML=1 xml sel -t -m "//user[name=\'admin\']" -v "bcrypt-hash" -n ' . escapeshellarg($path) . ' 2>/dev/null'));
    $item = ['name' => 'admin', 'uid' => '0', 'bcrypt-hash' => $hash];
    return ['item' => $item];
}
function local_user_set_password(&$user_item_config, $password) {
    global $pfctx_new_hash;
    if (strlen($password) > 72) {
        return false;
    }
    $hash = password_hash($password, PASSWORD_BCRYPT);
    if ($hash === false) {
        return false;
    }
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
if (!function_exists('gettext')) {
    function gettext($s) { return $s; }
}
EOF

cat > "$INC_DIR/pfSsh_runner.php" <<EOF
<?php
\$code = file_get_contents('$CHANGEPASS');
eval(\$code);
EOF

cat > "$MOCK_BIN/php" <<EOF
#!/bin/sh
exec "$PHP_REAL" "\$@"
EOF
chmod +x "$MOCK_BIN/php"

cat > "$MOCK_BIN/pfSsh.php" <<EOF
#!/bin/sh
if [ "\${1:-}" = "playback" ] && [ "\${2:-}" = "restartallwan" ]; then
    if [ -n "\${RESTART_COUNT_FILE:-}" ]; then
        rcnt=0
        [ -f "\$RESTART_COUNT_FILE" ] && rcnt=\$(cat "\$RESTART_COUNT_FILE")
        echo \$((rcnt + 1)) > "\$RESTART_COUNT_FILE"
    fi
    exit 0
fi
if [ -n "\${CALL_COUNT_FILE:-}" ]; then
    cnt=0
    [ -f "\$CALL_COUNT_FILE" ] && cnt=\$(cat "\$CALL_COUNT_FILE")
    echo \$((cnt + 1)) > "\$CALL_COUNT_FILE"
fi
exec "$PHP_REAL" -d "include_path=$INC_DIR" "$INC_DIR/pfSsh_runner.php" "\$@"
EOF
chmod +x "$MOCK_BIN/pfSsh.php"

cat > "$MOCK_BIN/pfctl" <<'EOF'
#!/bin/sh
if [ -n "${PFCTL_COUNT_FILE:-}" ]; then
    pcnt=0
    [ -f "$PFCTL_COUNT_FILE" ] && pcnt=$(cat "$PFCTL_COUNT_FILE")
    echo $((pcnt + 1)) > "$PFCTL_COUNT_FILE"
fi
if [ "${1:-}" = "-s" ] && [ "${2:-}" = "info" ]; then
    echo "Status: Enabled"
fi
exit 0
EOF
chmod +x "$MOCK_BIN/pfctl"

cat > "$MOCK_BIN/xml" <<'EOF'
#!/bin/sh
# xml (xmlstarlet) wrapper with fault injection for "xml val"; MOCK_REAL_XML=1 disables the faults.
# MOCK_SLOW_VAL_PIDFILE: write this PID there and wait 5 s before validating (a run blocked in validation).
# MOCK_FAIL_XML_VAL=1: "xml val" fails.
if [ "${MOCK_REAL_XML:-}" != "1" ] && [ "${1:-}" = "val" ]; then
    if [ -n "${MOCK_SLOW_VAL_PIDFILE:-}" ]; then
        printf '%s' "$$" > "$MOCK_SLOW_VAL_PIDFILE"
        sleep 5
    fi
    if [ "${MOCK_FAIL_XML_VAL:-}" = "1" ]; then
        echo "Simulated xml val error" >&2
        exit 1
    fi
fi
exec "$REAL_XMLSTARLET_BIN" "$@"
EOF
chmod +x "$MOCK_BIN/xml"

cat > "$MOCK_BIN/mktemp" <<EOF
#!/bin/sh
if [ "\${MOCK_FAIL_MKTEMP:-0}" = "1" ]; then
    echo "Simulated mktemp failure" >&2
    exit 1
fi
out=\$( "$REAL_MKTEMP" "\$@" ) || exit \$?
if [ -n "\${MKTEMP_LOG:-}" ]; then
    printf '%s\n' "\$out" >> "\$MKTEMP_LOG"
fi
printf '%s\n' "\$out"
EOF
chmod +x "$MOCK_BIN/mktemp"

cat > "$MOCK_BIN/cp" <<EOF
#!/bin/sh
if [ "\${MOCK_FAIL_CP:-0}" = "1" ]; then
    echo "Simulated cp failure" >&2
    exit 1
fi
if [ "\${MOCK_EMPTY_CP:-0}" = "1" ]; then
    : > "\$2"
    exit 0
fi
if [ "\${MOCK_PARTIAL_CP:-0}" = "1" ]; then
    head -c 40 "\$1" > "\$2"
    exit 0
fi
exec "$REAL_CP" "\$@"
EOF
chmod +x "$MOCK_BIN/cp"

cat > "$MOCK_BIN/chmod" <<EOF
#!/bin/sh
if [ "\${MOCK_FAIL_CHMOD:-0}" = "1" ]; then
    echo "Simulated chmod failure" >&2
    exit 1
fi
exec "$REAL_CHMOD" "\$@"
EOF
chmod +x "$MOCK_BIN/chmod"

cat > "$MOCK_BIN/mv" <<EOF
#!/bin/sh
_mv_dest=""; for _mv_arg in "\$@"; do _mv_dest="\$_mv_arg"; done
# Keep the XML rename counter separate from apply-intent marker writes.
if [ -n "\${MV_COUNT_FILE:-}" ] && [ "\$_mv_dest" != "\${PFCTX_APPLY_PENDING_FILE:-}" ]; then
    mcnt=0
    [ -f "\$MV_COUNT_FILE" ] && mcnt=\$(cat "\$MV_COUNT_FILE")
    echo \$((mcnt + 1)) > "\$MV_COUNT_FILE"
fi
if [ "\${MOCK_FAIL_MV:-0}" = "1" ]; then
    echo "Simulated mv failure" >&2
    exit 1
fi
exec "$REAL_MV" "\$@"
EOF
chmod +x "$MOCK_BIN/mv"

cat > "$MOCK_BIN/diff" <<EOF
#!/bin/sh
if [ "\${MOCK_FAIL_DIFF_RC2:-0}" = "1" ]; then
    echo "Simulated diff fatal error" >&2
    exit 2
fi
exec "$REAL_DIFF" "\$@"
EOF
chmod +x "$MOCK_BIN/diff"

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

reset_fault_env() {
    export MOCK_REAL_XML=0
    export MOCK_FAIL_XML_VAL=0
    export MOCK_SLOW_VAL_PIDFILE=""
    export MOCK_FAIL_MKTEMP=0
    export MOCK_FAIL_CP=0
    export MOCK_EMPTY_CP=0
    export MOCK_PARTIAL_CP=0
    export MOCK_FAIL_CHMOD=0
    export MOCK_FAIL_MV=0
    export MOCK_FAIL_DIFF_RC2=0
    export PFCTX_FORCE_CHOWN=0
    export MKTEMP_LOG=""
    export MV_COUNT_FILE=""
    export RESTART_COUNT_FILE=""
    export PFCTL_COUNT_FILE=""
    export CALL_COUNT_FILE=""
    export MOCK_XML_FILE=""
    # Never empty: sync-conf.sh falls back to the host's /tmp/config.cache (and /root/.ssh for addsshkey.sh)
    # and removes the cache after every verified replace. A case that checks the cache sets its own.
    export PFCTX_CONFIG_CACHE="$TMPDIR_ROOT/config.cache"
    export AUTHORIZED_KEYS_FILE="$TMPDIR_ROOT/no_root_home/.ssh/authorized_keys"
    unset XML_BASELINE_HASH XML_BASELINE_TRACKED 2>/dev/null || true
    PASSWORD_SYNC_FAILED="NO"
    XML_SYNC_FAILED="NO"
    CONTEXT_ERROR="NO"
    RC_RELOAD_ALL="NO"
    RC_RELOAD_IFACE="NO"
    PFCTL=""
    PASSWORD_ROOT=""
    PASSWORD=""
    SSH_PUBLIC_KEY=""
    export PASSWORD_SYNC_FAILED XML_SYNC_FAILED CONTEXT_ERROR RC_RELOAD_ALL RC_RELOAD_IFACE
}

file_md5() {
    if command -v md5 >/dev/null 2>&1; then
        md5 -q "$1"
    else
        md5sum "$1" | awk '{print $1}'
    fi
}

file_mode() {
    t_file_mode "$1"
}

build_xml() {
    dst="$1"
    h=$( "$PHP_REAL" -r 'echo password_hash("initial_password", PASSWORD_BCRYPT);' )
    sed "s|__BCRYPT_HASH__|$h|" "$FIXTURE_XML" > "$dst"
}

init_case_env() {
    d="$1"
    "$REAL_CP" -f "$xml_file" "$backup_xml_file" 2>/dev/null || true
    : > "$LOG"
    echo "add" > "$PID"
    MV_COUNT_FILE="$d/mv.cnt"; echo 0 > "$MV_COUNT_FILE"
    RESTART_COUNT_FILE="$d/restart.cnt"; echo 0 > "$RESTART_COUNT_FILE"
    PFCTL_COUNT_FILE="$d/pfctl.cnt"; echo 0 > "$PFCTL_COUNT_FILE"
    export MV_COUNT_FILE RESTART_COUNT_FILE PFCTL_COUNT_FILE
}

run_sync_pipeline() {
    . "$SYNC_CONF"
    . "$RELOAD_IFACE"
    tail_rc=0
    ( . "$TAIL_BLOCK" ) || tail_rc=$?
}

count_own_tmp() {
    find "$1" -maxdepth 1 -name '.config.xml.tmp.*' | wc -l | awk '{print $1}'
}

# 1: Successful atomic XML save
(
    d="$TMPDIR_ROOT/s01"; mkdir -p "$d"
    xml_file="$d/config.xml"; backup_xml_file="$d/backup.xml"; LOG="$d/ctx.log"; PID="$d/net.pid"
    reset_fault_env
    build_xml "$xml_file"
    init_case_env "$d"
    sed 's|<hostname>pfsense-test</hostname>|<hostname>atomic-ok</hostname>|' "$backup_xml_file" > "$backup_xml_file.n" && "$REAL_MV" "$backup_xml_file.n" "$backup_xml_file"
    XML_BASELINE_HASH=$(file_md5 "$xml_file"); XML_BASELINE_TRACKED="YES"; export XML_BASELINE_HASH XML_BASELINE_TRACKED
    MKTEMP_LOG="$d/mktemp.log"; : > "$MKTEMP_LOG"; export MKTEMP_LOG
    PFCTX_CONFIG_CACHE="$d/config.cache"; : > "$PFCTX_CONFIG_CACHE"; export PFCTX_CONFIG_CACHE
    RC_RELOAD_IFACE="YES"
    run_sync_pipeline
    tmp_made=$(head -n 1 "$MKTEMP_LOG")
    [ "$tail_rc" -eq 0 ] \
        && [ "${XML_SYNC_FAILED}" = "NO" ] && [ "${CONTEXT_ERROR}" = "NO" ] \
        && [ "$(cat "$MV_COUNT_FILE")" -eq 1 ] \
        && [ "$(cat "$RESTART_COUNT_FILE")" -eq 1 ] \
        && [ ! -f "$PID" ] \
        && [ ! -e "$PFCTX_CONFIG_CACHE" ] \
        && [ "$(dirname -- "$tmp_made")" = "$d" ] \
        && [ "$(count_own_tmp "$d")" -eq 0 ] \
        && cmp -s "$backup_xml_file" "$xml_file" \
        && grep -q '<hostname>atomic-ok</hostname>' "$xml_file" \
        && grep -q "config.xml updated atomically" "$LOG"
) && report_case "1" "Успешное атомарное сохранение XML" "PASS" "atomic_mv=1_cache_cleared_clean" || report_case "1" "Успешное атомарное сохранение XML" "FAIL" "atomic_save_failed"

# 2: Re-applying unchanged configuration
(
    d="$TMPDIR_ROOT/s02"; mkdir -p "$d"
    xml_file="$d/config.xml"; backup_xml_file="$d/backup.xml"; LOG="$d/ctx.log"; PID="$d/net.pid"
    reset_fault_env
    build_xml "$xml_file"
    init_case_env "$d"
    md5_before=$(file_md5 "$xml_file")
    XML_BASELINE_HASH="$md5_before"; XML_BASELINE_TRACKED="YES"; export XML_BASELINE_HASH XML_BASELINE_TRACKED
    run_sync_pipeline
    [ "$tail_rc" -eq 0 ] \
        && [ "$(cat "$MV_COUNT_FILE")" -eq 0 ] \
        && [ "$(cat "$RESTART_COUNT_FILE")" -eq 0 ] \
        && [ "$md5_before" = "$(file_md5 "$xml_file")" ] \
        && [ ! -f "$backup_xml_file" ] \
        && grep -q "No changes in config.xml" "$LOG"
) && report_case "2" "Повторное применение неизменённой конфигурации" "PASS" "no_mv_no_reload_backup_removed" || report_case "2" "Повторное применение неизменённой конфигурации" "FAIL" "unchanged_rerun_failed"

# 3: Temp file creation failure
(
    d="$TMPDIR_ROOT/s03"; mkdir -p "$d"
    xml_file="$d/config.xml"; backup_xml_file="$d/backup.xml"; LOG="$d/ctx.log"; PID="$d/net.pid"
    reset_fault_env
    build_xml "$xml_file"
    init_case_env "$d"
    sed 's|<hostname>pfsense-test</hostname>|<hostname>must-not-write</hostname>|' "$backup_xml_file" > "$backup_xml_file.n" && "$REAL_MV" "$backup_xml_file.n" "$backup_xml_file"
    md5_before=$(file_md5 "$xml_file")
    export MOCK_FAIL_MKTEMP=1 RC_RELOAD_IFACE="YES"
    run_sync_pipeline
    [ "$tail_rc" -eq 1 ] && [ "${XML_SYNC_FAILED}" = "YES" ] && [ "${CONTEXT_ERROR}" = "YES" ] \
        && [ "${RC_RELOAD_IFACE}" = "NO" ] && [ "$(cat "$MV_COUNT_FILE")" -eq 0 ] \
        && [ "$(cat "$RESTART_COUNT_FILE")" -eq 0 ] \
        && [ "$md5_before" = "$(file_md5 "$xml_file")" ] \
        && [ -f "$backup_xml_file" ] && [ -f "$PID" ]
) && report_case "3" "Ошибка создания временного файла" "PASS" "mktemp_fail_safe_rc=1" || report_case "3" "Ошибка создания временного файла" "FAIL" "mktemp_fail_unhandled"

# 4: Copy into temp file failure
(
    d="$TMPDIR_ROOT/s04"; mkdir -p "$d"
    xml_file="$d/config.xml"; backup_xml_file="$d/backup.xml"; LOG="$d/ctx.log"; PID="$d/net.pid"
    reset_fault_env
    build_xml "$xml_file"
    init_case_env "$d"
    sed 's|<hostname>pfsense-test</hostname>|<hostname>cp-fail</hostname>|' "$backup_xml_file" > "$backup_xml_file.n" && "$REAL_MV" "$backup_xml_file.n" "$backup_xml_file"
    md5_before=$(file_md5 "$xml_file")
    export MOCK_FAIL_CP=1 RC_RELOAD_IFACE="YES"
    run_sync_pipeline
    [ "$tail_rc" -eq 1 ] && [ "${XML_SYNC_FAILED}" = "YES" ] && [ "${CONTEXT_ERROR}" = "YES" ] \
        && [ "$(cat "$MV_COUNT_FILE")" -eq 0 ] && [ "$(count_own_tmp "$d")" -eq 0 ] \
        && [ "$md5_before" = "$(file_md5 "$xml_file")" ] && [ -f "$backup_xml_file" ]
) && report_case "4" "Ошибка копирования во временный файл" "PASS" "cp_fail_cleaned_tmp_rc=1" || report_case "4" "Ошибка копирования во временный файл" "FAIL" "cp_fail_unhandled"

# 5: Partial write of temp file
(
    d="$TMPDIR_ROOT/s05"; mkdir -p "$d"
    xml_file="$d/config.xml"; backup_xml_file="$d/backup.xml"; LOG="$d/ctx.log"; PID="$d/net.pid"
    reset_fault_env
    build_xml "$xml_file"
    init_case_env "$d"
    sed 's|<hostname>pfsense-test</hostname>|<hostname>partial-cp</hostname>|' "$backup_xml_file" > "$backup_xml_file.n" && "$REAL_MV" "$backup_xml_file.n" "$backup_xml_file"
    md5_before=$(file_md5 "$xml_file")
    export MOCK_PARTIAL_CP=1 RC_RELOAD_IFACE="YES"
    run_sync_pipeline
    [ "$tail_rc" -eq 1 ] && [ "${XML_SYNC_FAILED}" = "YES" ] && [ "${CONTEXT_ERROR}" = "YES" ] \
        && [ "$(cat "$MV_COUNT_FILE")" -eq 0 ] && [ "$(count_own_tmp "$d")" -eq 0 ] \
        && [ "$md5_before" = "$(file_md5 "$xml_file")" ] && grep -q "does not match" "$LOG"
) && report_case "5" "Частичная запись временного файла" "PASS" "partial_write_caught_by_cmp" || report_case "5" "Частичная запись временного файла" "FAIL" "partial_write_missed"

# 6: Empty temp file
(
    d="$TMPDIR_ROOT/s06"; mkdir -p "$d"
    xml_file="$d/config.xml"; backup_xml_file="$d/backup.xml"; LOG="$d/ctx.log"; PID="$d/net.pid"
    reset_fault_env
    build_xml "$xml_file"
    init_case_env "$d"
    sed 's|<hostname>pfsense-test</hostname>|<hostname>empty-cp</hostname>|' "$backup_xml_file" > "$backup_xml_file.n" && "$REAL_MV" "$backup_xml_file.n" "$backup_xml_file"
    md5_before=$(file_md5 "$xml_file")
    export MOCK_EMPTY_CP=1 RC_RELOAD_IFACE="YES"
    run_sync_pipeline
    [ "$tail_rc" -eq 1 ] && [ "${XML_SYNC_FAILED}" = "YES" ] && [ "${CONTEXT_ERROR}" = "YES" ] \
        && [ "$(cat "$MV_COUNT_FILE")" -eq 0 ] && [ "$(count_own_tmp "$d")" -eq 0 ] \
        && [ "$md5_before" = "$(file_md5 "$xml_file")" ] && grep -q "is empty after copy" "$LOG"
) && report_case "6" "Пустой временный файл" "PASS" "empty_tmp_caught_rc=1" || report_case "6" "Пустой временный файл" "FAIL" "empty_tmp_missed"

# 7: Corrupted XML rejected by real xmlstarlet
(
    d="$TMPDIR_ROOT/s07"; mkdir -p "$d"
    xml_file="$d/config.xml"; backup_xml_file="$d/backup.xml"; LOG="$d/ctx.log"; PID="$d/net.pid"
    reset_fault_env
    build_xml "$xml_file"
    init_case_env "$d"
    printf '<pfsense><system><hostname>broken</hostname>' > "$backup_xml_file"
    md5_before=$(file_md5 "$xml_file")
    run_sync_pipeline
    [ "$tail_rc" -eq 1 ] && [ "${XML_SYNC_FAILED}" = "YES" ] && [ "${CONTEXT_ERROR}" = "YES" ] \
        && [ "$(cat "$MV_COUNT_FILE")" -eq 0 ] && [ "$(count_own_tmp "$d")" -eq 0 ] \
        && [ "$md5_before" = "$(file_md5 "$xml_file")" ] && "$REAL_XMLSTARLET" val -q "$xml_file"
) && report_case "7" "Повреждённый XML" "PASS" "real_xmlstarlet_rejected_corrupt" || report_case "7" "Повреждённый XML" "FAIL" "corrupt_xml_accepted"

# 8: Well-formed XML with wrong root element
(
    d="$TMPDIR_ROOT/s08"; mkdir -p "$d"
    xml_file="$d/config.xml"; backup_xml_file="$d/backup.xml"; LOG="$d/ctx.log"; PID="$d/net.pid"
    reset_fault_env
    build_xml "$xml_file"
    init_case_env "$d"
    sed -e 's|<pfsense>|<wrongroot>|' -e 's|</pfsense>|</wrongroot>|' "$xml_file" > "$backup_xml_file"
    md5_before=$(file_md5 "$xml_file")
    run_sync_pipeline
    [ "$tail_rc" -eq 1 ] && [ "${XML_SYNC_FAILED}" = "YES" ] && [ "${CONTEXT_ERROR}" = "YES" ] \
        && [ "$(cat "$MV_COUNT_FILE")" -eq 0 ] && [ "$(count_own_tmp "$d")" -eq 0 ] \
        && [ "$md5_before" = "$(file_md5 "$xml_file")" ] && [ "$("$REAL_XMLSTARLET" sel -t -v "name(/*)" "$xml_file")" = "pfsense" ]
) && report_case "8" "Валидный XML с неправильным корневым элементом" "PASS" "wrong_root_rejected_rc=1" || report_case "8" "Валидный XML с неправильным корневым элементом" "FAIL" "wrong_root_accepted"

# 9: XML validation command error
(
    d="$TMPDIR_ROOT/s09"; mkdir -p "$d"
    xml_file="$d/config.xml"; backup_xml_file="$d/backup.xml"; LOG="$d/ctx.log"; PID="$d/net.pid"
    reset_fault_env
    build_xml "$xml_file"
    init_case_env "$d"
    sed 's|<hostname>pfsense-test</hostname>|<hostname>val-err</hostname>|' "$backup_xml_file" > "$backup_xml_file.n" && "$REAL_MV" "$backup_xml_file.n" "$backup_xml_file"
    md5_before=$(file_md5 "$xml_file")
    export MOCK_FAIL_XML_VAL=1
    run_sync_pipeline
    [ "$tail_rc" -eq 1 ] && [ "${XML_SYNC_FAILED}" = "YES" ] && [ "${CONTEXT_ERROR}" = "YES" ] \
        && [ "$(cat "$MV_COUNT_FILE")" -eq 0 ] && [ "$(count_own_tmp "$d")" -eq 0 ] \
        && [ "$md5_before" = "$(file_md5 "$xml_file")" ] && grep -q "XML validation failed" "$LOG"
) && report_case "9" "Ошибка проверки XML" "PASS" "xml_val_error_aborted_rc=1" || report_case "9" "Ошибка проверки XML" "FAIL" "xml_val_error_unhandled"

# 10: Permission copy failure
(
    d="$TMPDIR_ROOT/s10"; mkdir -p "$d"
    xml_file="$d/config.xml"; backup_xml_file="$d/backup.xml"; LOG="$d/ctx.log"; PID="$d/net.pid"
    reset_fault_env
    build_xml "$xml_file"
    "$REAL_CHMOD" 0640 "$xml_file"
    init_case_env "$d"
    sed 's|<hostname>pfsense-test</hostname>|<hostname>chmod-err</hostname>|' "$backup_xml_file" > "$backup_xml_file.n" && "$REAL_MV" "$backup_xml_file.n" "$backup_xml_file"
    md5_before=$(file_md5 "$xml_file")
    export MOCK_FAIL_CHMOD=1
    run_sync_pipeline
    [ "$tail_rc" -eq 1 ] && [ "${XML_SYNC_FAILED}" = "YES" ] && [ "${CONTEXT_ERROR}" = "YES" ] \
        && [ "$(cat "$MV_COUNT_FILE")" -eq 0 ] && [ "$(count_own_tmp "$d")" -eq 0 ] \
        && [ "$md5_before" = "$(file_md5 "$xml_file")" ] && [ "$(file_mode "$xml_file")" = "640" ] \
        && grep -q "failed preserving permissions/ownership" "$LOG"
) && report_case "10" "Ошибка установки прав доступа" "PASS" "chmod_fail_aborted_rc=1" || report_case "10" "Ошибка установки прав доступа" "FAIL" "chmod_fail_unhandled"

# 11: rename/mv failure
(
    d="$TMPDIR_ROOT/s11"; mkdir -p "$d"
    xml_file="$d/config.xml"; backup_xml_file="$d/backup.xml"; LOG="$d/ctx.log"; PID="$d/net.pid"
    reset_fault_env
    build_xml "$xml_file"
    init_case_env "$d"
    sed 's|<hostname>pfsense-test</hostname>|<hostname>mv-err</hostname>|' "$backup_xml_file" > "$backup_xml_file.n" && "$REAL_MV" "$backup_xml_file.n" "$backup_xml_file"
    md5_before=$(file_md5 "$xml_file")
    export MOCK_FAIL_MV=1 RC_RELOAD_IFACE="YES" RC_RELOAD_ALL="YES"
    run_sync_pipeline
    [ "$tail_rc" -eq 1 ] && [ "${XML_SYNC_FAILED}" = "YES" ] && [ "${CONTEXT_ERROR}" = "YES" ] \
        && [ "${RC_RELOAD_IFACE}" = "NO" ] && [ "${RC_RELOAD_ALL}" = "NO" ] \
        && [ "$(cat "$MV_COUNT_FILE")" -eq 1 ] && [ "$(count_own_tmp "$d")" -eq 0 ] \
        && [ "$md5_before" = "$(file_md5 "$xml_file")" ] && [ -f "$backup_xml_file" ]
) && report_case "11" "Ошибка операции rename" "PASS" "mv_fail_cleaned_tmp_preserved_orig" || report_case "11" "Ошибка операции rename" "FAIL" "mv_fail_unhandled"

# 12: Process interrupted by SIGTERM before rename
(
    d="$TMPDIR_ROOT/s12"; mkdir -p "$d"
    xml_file="$d/config.xml"; backup_xml_file="$d/backup.xml"; LOG="$d/ctx.log"; PID="$d/net.pid"
    reset_fault_env
    build_xml "$xml_file"
    init_case_env "$d"
    sed 's|<hostname>pfsense-test</hostname>|<hostname>sigterm-abort</hostname>|' "$backup_xml_file" > "$backup_xml_file.n" && "$REAL_MV" "$backup_xml_file.n" "$backup_xml_file"
    md5_before=$(file_md5 "$xml_file")
    slow_pidfile="$d/val.pid"
    (
        export MOCK_SLOW_VAL_PIDFILE="$slow_pidfile" xml_file backup_xml_file LOG PID MV_COUNT_FILE
        . "$SYNC_CONF"
    ) &
    child_pid=$!
    waited=0
    while [ "$waited" -lt 50 ]; do
        if [ -s "$slow_pidfile" ] && [ "$(count_own_tmp "$d")" -eq 1 ]; then
            break
        fi
        sleep 0.1
        waited=$((waited + 1))
    done
    # The precondition must hold: the run is blocked in validation with its own temp file created.
    # Otherwise an early exit before mktemp would pass the SIGTERM cleanup checks below vacuously.
    [ -s "$slow_pidfile" ] && [ "$(count_own_tmp "$d")" -eq 1 ] || { kill -TERM "$child_pid" 2>/dev/null || true; exit 1; }
    kill -TERM "$child_pid" 2>/dev/null || true
    # Wait briefly for trap cleanup and also terminate helper sleep child
    if [ -s "$slow_pidfile" ]; then
        kill -TERM "$(cat "$slow_pidfile")" 2>/dev/null || true
    fi
    child_rc=0
    wait "$child_pid" 2>/dev/null || child_rc=$?
    [ "$child_rc" -ne 0 ] \
        && [ "$(cat "$MV_COUNT_FILE")" -eq 0 ] \
        && [ "$(count_own_tmp "$d")" -eq 0 ] \
        && [ "$md5_before" = "$(file_md5 "$xml_file")" ] \
        && [ -f "$backup_xml_file" ]
) && report_case "12" "Прерывание процесса до rename" "PASS" "sigterm_cleaned_tmp_orig_intact" || report_case "12" "Прерывание процесса до rename" "FAIL" "sigterm_leaked_or_corrupted"

# 13: Original config.xml preserved unchanged across all pre-rename failures
(
    d="$TMPDIR_ROOT/s13"; mkdir -p "$d"
    xml_file="$d/config.xml"; backup_xml_file="$d/backup.xml"; LOG="$d/ctx.log"; PID="$d/net.pid"
    build_xml "$xml_file"
    "$REAL_CHMOD" 0640 "$xml_file"
    orig_bytes=$(cat "$xml_file")
    orig_md5=$(file_md5 "$xml_file")
    for mode_fault in MOCK_FAIL_MKTEMP MOCK_FAIL_CP MOCK_FAIL_XML_VAL MOCK_FAIL_CHMOD; do
        reset_fault_env
        init_case_env "$d"
        sed 's|<hostname>pfsense-test</hostname>|<hostname>pre-rename-fail</hostname>|' "$backup_xml_file" > "$backup_xml_file.n" && "$REAL_MV" "$backup_xml_file.n" "$backup_xml_file"
        eval "export ${mode_fault}=1"
        run_sync_pipeline
        [ "$tail_rc" -eq 1 ] || exit 1
        [ "$orig_md5" = "$(file_md5 "$xml_file")" ] || exit 1
        [ "$orig_bytes" = "$(cat "$xml_file")" ] || exit 1
        [ "$(file_mode "$xml_file")" = "640" ] || exit 1
    done
    true
) && report_case "13" "Сохранение исходного config.xml при ошибках до rename" "PASS" "md5_bytes_mode_intact_all_4_faults" || report_case "13" "Сохранение исходного config.xml при ошибках до rename" "FAIL" "original_modified"

# 14: Permissions preserved after successful atomic write
(
    d="$TMPDIR_ROOT/s14"; mkdir -p "$d"
    xml_file="$d/config.xml"; backup_xml_file="$d/backup.xml"; LOG="$d/ctx.log"; PID="$d/net.pid"
    reset_fault_env
    build_xml "$xml_file"
    "$REAL_CHMOD" 0640 "$xml_file"
    init_case_env "$d"
    sed 's|<hostname>pfsense-test</hostname>|<hostname>perm-640</hostname>|' "$backup_xml_file" > "$backup_xml_file.n" && "$REAL_MV" "$backup_xml_file.n" "$backup_xml_file"
    run_sync_pipeline
    [ "$tail_rc" -eq 0 ] \
        && [ "$(cat "$MV_COUNT_FILE")" -eq 1 ] \
        && [ "$(file_mode "$xml_file")" = "640" ] \
        && grep -q '<hostname>perm-640</hostname>' "$xml_file"
) && report_case "14" "Сохранение прав доступа после успешной записи" "PASS" "mode_640_preserved_after_mv" || report_case "14" "Сохранение прав доступа после успешной записи" "FAIL" "permissions_lost"

# 15: Concurrent external modification of config.xml detected & not overwritten
(
    d="$TMPDIR_ROOT/s15"; mkdir -p "$d"
    xml_file="$d/config.xml"; backup_xml_file="$d/backup.xml"; LOG="$d/ctx.log"; PID="$d/net.pid"
    reset_fault_env
    build_xml "$xml_file"
    init_case_env "$d"
    XML_BASELINE_HASH=$(file_md5 "$xml_file"); XML_BASELINE_TRACKED="YES"; export XML_BASELINE_HASH XML_BASELINE_TRACKED
    # Prepare context change in backup_xml_file
    sed 's|<hostname>pfsense-test</hostname>|<hostname>context-change</hostname>|' "$backup_xml_file" > "$backup_xml_file.n" && "$REAL_MV" "$backup_xml_file.n" "$backup_xml_file"
    # Concurrent external modification (e.g. WebGUI save)
    sed 's|<hostname>pfsense-test</hostname>|<hostname>webgui-concurrent</hostname>|' "$xml_file" > "$xml_file.n" && "$REAL_MV" "$xml_file.n" "$xml_file"
    ext_md5=$(file_md5 "$xml_file")
    RC_RELOAD_IFACE="YES"; RC_RELOAD_ALL="YES"; PFCTL="NO"
    run_sync_pipeline
    [ "$tail_rc" -eq 1 ] && [ "${XML_SYNC_FAILED}" = "YES" ] && [ "${CONTEXT_ERROR}" = "YES" ] \
        && [ "${RC_RELOAD_IFACE}" = "NO" ] && [ "${RC_RELOAD_ALL}" = "NO" ] \
        && [ "$(cat "$MV_COUNT_FILE")" -eq 0 ] \
        && [ "$(cat "$RESTART_COUNT_FILE")" -eq 0 ] \
        && [ "$(cat "$PFCTL_COUNT_FILE")" -eq 0 ] \
        && [ "$ext_md5" = "$(file_md5 "$xml_file")" ] \
        && grep -q '<hostname>webgui-concurrent</hostname>' "$xml_file" \
        && grep -q "concurrent modification of $xml_file detected" "$LOG" \
        && [ -f "$backup_xml_file" ] && [ -f "$PID" ]
) && report_case "15" "Параллельное изменение config.xml сторонним процессом" "PASS" "concurrent_edit_protected_rc=1" || report_case "15" "Параллельное изменение config.xml сторонним процессом" "FAIL" "concurrent_edit_clobbered"

# 16: Expected modification of config.xml by ChangePassTool allowed
(
    d="$TMPDIR_ROOT/s16"; mkdir -p "$d"
    xml_file="$d/config.xml"; backup_xml_file="$d/backup.xml"; LOG="$d/ctx.log"; PID="$d/net.pid"
    reset_fault_env
    build_xml "$xml_file"
    init_case_env "$d"
    CALL_COUNT_FILE="$d/calls.cnt"; echo 0 > "$CALL_COUNT_FILE"
    export MOCK_XML_FILE="$xml_file" CALL_COUNT_FILE
    XML_BASELINE_HASH=$(file_md5 "$xml_file"); XML_BASELINE_TRACKED="YES"; export XML_BASELINE_HASH XML_BASELINE_TRACKED
    sed 's|<hostname>pfsense-test</hostname>|<hostname>with-changepass</hostname>|' "$backup_xml_file" > "$backup_xml_file.n" && "$REAL_MV" "$backup_xml_file.n" "$backup_xml_file"
    PASSWORD='ValidNewPass16!'
    RC_RELOAD_IFACE="YES"
    . "$PASS_BLOCK"
    run_sync_pipeline
    [ "$tail_rc" -eq 0 ] && [ "${PASSWORD_SYNC_FAILED}" = "NO" ] && [ "${XML_SYNC_FAILED}" = "NO" ] \
        && [ "$(cat "$CALL_COUNT_FILE")" -eq 1 ] && [ "$(cat "$MV_COUNT_FILE")" -eq 1 ] \
        && ! grep -q "concurrent modification" "$LOG" \
        && grep -q '<hostname>with-changepass</hostname>' "$xml_file"
) && report_case "16" "Изменение config.xml штатным ChangePassTool" "PASS" "changepass_not_flagged_as_concurrent" || report_case "16" "Изменение config.xml штатным ChangePassTool" "FAIL" "changepass_false_positive"

# 17: Preserving new bcrypt-hash after ChangePassTool + atomic sync
(
    d="$TMPDIR_ROOT/s17"; mkdir -p "$d"
    xml_file="$d/config.xml"; backup_xml_file="$d/backup.xml"; LOG="$d/ctx.log"; PID="$d/net.pid"
    reset_fault_env
    build_xml "$xml_file"
    init_case_env "$d"
    CALL_COUNT_FILE="$d/calls.cnt"; echo 0 > "$CALL_COUNT_FILE"
    export MOCK_XML_FILE="$xml_file" CALL_COUNT_FILE
    XML_BASELINE_HASH=$(file_md5 "$xml_file"); XML_BASELINE_TRACKED="YES"; export XML_BASELINE_HASH XML_BASELINE_TRACKED
    sed 's|<hostname>pfsense-test</hostname>|<hostname>hash-kept</hostname>|' "$backup_xml_file" > "$backup_xml_file.n" && "$REAL_MV" "$backup_xml_file.n" "$backup_xml_file"
    PASSWORD='NewBcrypt17!Safe'
    . "$PASS_BLOCK"
    run_sync_pipeline
    final_hash=$("$REAL_XMLSTARLET" sel -t -m "//user[name='admin']" -v "bcrypt-hash" -n "$xml_file")
    verify_new=0
    printf '%s\n%s' "$final_hash" 'NewBcrypt17!Safe' | "$PHP_REAL" -r '$p = explode("\n", stream_get_contents(STDIN), 2); exit(password_verify($p[1], $p[0]) ? 0 : 1);' || verify_new=$?
    verify_old=0
    printf '%s\n%s' "$final_hash" 'initial_password' | "$PHP_REAL" -r '$p = explode("\n", stream_get_contents(STDIN), 2); exit(password_verify($p[1], $p[0]) ? 0 : 1);' || verify_old=$?
    [ "$tail_rc" -eq 0 ] && [ "$verify_new" -eq 0 ] && [ "$verify_old" -ne 0 ] && grep -q '<hostname>hash-kept</hostname>' "$xml_file"
) && report_case "17" "Сохранение нового bcrypt-хэша" "PASS" "new_bcrypt_verified_in_xml" || report_case "17" "Сохранение нового bcrypt-хэша" "FAIL" "bcrypt_hash_lost"

# 18: Preserving existing SSH keys (both sync-conf.sh and addsshkey.sh, plus blocking on XML_SYNC_FAILED)
(
    d="$TMPDIR_ROOT/s18"; mkdir -p "$d"
    xml_file="$d/config.xml"; backup_xml_file="$d/backup.xml"; LOG="$d/ctx.log"; PID="$d/net.pid"
    reset_fault_env
    build_xml "$xml_file"
    init_case_env "$d"
    k1="ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIExistingAdminKey1 existing@host"
    k2="ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAINewContextKey2 ctx@host"
    k1_b64=$(printf '%s\n' "$k1" | base64 | tr -d '\n')
    "$REAL_XMLSTARLET" ed -L -s "//user[name='admin']" -t elem -n "authorizedkeys" -v "$k1_b64" "$xml_file"
    # Even if backup_xml_file lacked authorizedkeys and changed hostname, sync-conf.sh preserves k1_b64
    sed 's|<hostname>pfsense-test</hostname>|<hostname>ssh-preserved</hostname>|' "$backup_xml_file" > "$backup_xml_file.n" && "$REAL_MV" "$backup_xml_file.n" "$backup_xml_file"
    run_sync_pipeline
    [ "$tail_rc" -eq 0 ] || exit 1
    # Now add k2 via addsshkey.sh
    export AUTHORIZED_KEYS_FILE="$d/.ssh/authorized_keys"
    SSH_PUBLIC_KEY="$k2"
    . "$ADDSSHKEY"
    ak_b64=$("$REAL_XMLSTARLET" sel -t -m "//user[name='admin']" -v "authorizedkeys" "$xml_file")
    ak_decoded=$(printf '%s' "$ak_b64" | base64 -d)
    printf '%s\n' "$ak_decoded" | grep -Fxq "$k1" || exit 1
    printf '%s\n' "$ak_decoded" | grep -Fxq "$k2" || exit 1
    grep -Fxq "$k2" "$AUTHORIZED_KEYS_FILE" || exit 1
    [ "$(file_mode "$AUTHORIZED_KEYS_FILE")" = "600" ] || exit 1
    # And when XML_SYNC_FAILED=YES, addsshkey.sh must NOT modify xml_file or authorized_keys
    k3="ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIShouldNotBeAdded3 fail@host"
    XML_SYNC_FAILED="YES"
    SSH_PUBLIC_KEY="$k3"
    . "$ADDSSHKEY"
    ! grep -Fq "$k3" "$AUTHORIZED_KEYS_FILE" && ! "$REAL_XMLSTARLET" sel -t -m "//user[name='admin']" -v "authorizedkeys" "$xml_file" | base64 -d | grep -Fq "$k3"
) && report_case "18" "Сохранение существующих SSH-ключей" "PASS" "existing_and_new_keys_preserved_guarded" || report_case "18" "Сохранение существующих SSH-ключей" "FAIL" "ssh_keys_lost_or_unguarded"

# 19: No service restart when save fails
(
    d="$TMPDIR_ROOT/s19"; mkdir -p "$d"
    xml_file="$d/config.xml"; backup_xml_file="$d/backup.xml"; LOG="$d/ctx.log"; PID="$d/net.pid"
    reset_fault_env
    build_xml "$xml_file"
    init_case_env "$d"
    sed 's|<hostname>pfsense-test</hostname>|<hostname>no-restart</hostname>|' "$backup_xml_file" > "$backup_xml_file.n" && "$REAL_MV" "$backup_xml_file.n" "$backup_xml_file"
    export MOCK_FAIL_MV=1 RC_RELOAD_ALL="YES" RC_RELOAD_IFACE="YES"
    run_sync_pipeline
    [ "$tail_rc" -eq 1 ] && [ "${RC_RELOAD_ALL}" = "NO" ] && [ "${RC_RELOAD_IFACE}" = "NO" ] \
        && [ "$(cat "$RESTART_COUNT_FILE")" -eq 0 ] \
        && ! grep -q "pfSense services reloaded" "$LOG" \
        && ! grep -q "pfSense services restarted" "$LOG" \
        && grep -q "skipping service and interface reload due to unsaved config.xml" "$LOG"
) && report_case "19" "Отсутствие перезапуска служб при ошибке сохранения" "PASS" "restarts=0_all_and_iface_NO" || report_case "19" "Отсутствие перезапуска служб при ошибке сохранения" "FAIL" "services_restarted_on_error"

# 20: No PF switch when save fails
(
    d="$TMPDIR_ROOT/s20"; mkdir -p "$d"
    xml_file="$d/config.xml"; backup_xml_file="$d/backup.xml"; LOG="$d/ctx.log"; PID="$d/net.pid"
    reset_fault_env
    build_xml "$xml_file"
    init_case_env "$d"
    sed 's|<hostname>pfsense-test</hostname>|<hostname>no-pfctl</hostname>|' "$backup_xml_file" > "$backup_xml_file.n" && "$REAL_MV" "$backup_xml_file.n" "$backup_xml_file"
    export MOCK_FAIL_XML_VAL=1 PFCTL="NO"
    run_sync_pipeline
    [ "$tail_rc" -eq 1 ] && [ "$(cat "$PFCTL_COUNT_FILE")" -eq 0 ] \
        && ! grep -q "pfSense firewall" "$LOG" \
        && grep -q "skipping service and interface reload due to unsaved config.xml" "$LOG"
) && report_case "20" "Отсутствие переключения PF при ошибке сохранения" "PASS" "pfctl_calls=0" || report_case "20" "Отсутствие переключения PF при ошибке сохранения" "FAIL" "pfctl_invoked_on_error"

# 21: Diagnostic configuration preserved on error
(
    d="$TMPDIR_ROOT/s21"; mkdir -p "$d"
    xml_file="$d/config.xml"; backup_xml_file="$d/backup.xml"; LOG="$d/ctx.log"; PID="$d/net.pid"
    reset_fault_env
    build_xml "$xml_file"
    init_case_env "$d"
    sed 's|<hostname>pfsense-test</hostname>|<hostname>diag-preserved</hostname>|' "$backup_xml_file" > "$backup_xml_file.n" && "$REAL_MV" "$backup_xml_file.n" "$backup_xml_file"
    export MOCK_FAIL_MV=1
    run_sync_pipeline
    [ "$tail_rc" -eq 1 ] && [ -s "$backup_xml_file" ] \
        && grep -q '<hostname>diag-preserved</hostname>' "$backup_xml_file" \
        && [ -f "$PID" ] && grep -q "FINISH WITH ERRORS" "$LOG"
) && report_case "21" "Сохранение диагностической конфигурации" "PASS" "diagnostic_backup_and_pid_kept" || report_case "21" "Сохранение диагностической конфигурации" "FAIL" "diagnostic_lost"

# 22: Retry after failure recovers cleanly and subsequent identical run is idempotent
(
    d="$TMPDIR_ROOT/s22"; mkdir -p "$d"
    xml_file="$d/config.xml"; backup_xml_file="$d/backup.xml"; LOG="$d/ctx.log"; PID="$d/net.pid"
    reset_fault_env
    build_xml "$xml_file"
    init_case_env "$d"
    sed 's|<hostname>pfsense-test</hostname>|<hostname>retry-recover</hostname>|' "$backup_xml_file" > "$backup_xml_file.n" && "$REAL_MV" "$backup_xml_file.n" "$backup_xml_file"
    export MOCK_FAIL_MV=1 RC_RELOAD_IFACE="YES"
    run_sync_pipeline
    [ "$tail_rc" -eq 1 ] && [ -f "$PID" ] && [ "$(cat "$RESTART_COUNT_FILE")" -eq 0 ] || exit 1

    # Retry without fault
    reset_fault_env
    backup_xml_file="$d/backup_retry.xml"
    "$REAL_CP" "$xml_file" "$backup_xml_file"
    sed 's|<hostname>pfsense-test</hostname>|<hostname>retry-recover</hostname>|' "$backup_xml_file" > "$backup_xml_file.n" && "$REAL_MV" "$backup_xml_file.n" "$backup_xml_file"
    MV_COUNT_FILE="$d/mv.cnt"; RESTART_COUNT_FILE="$d/restart.cnt"; export MV_COUNT_FILE RESTART_COUNT_FILE
    RC_RELOAD_IFACE="YES"
    run_sync_pipeline
    [ "$tail_rc" -eq 0 ] && [ ! -f "$PID" ] && [ "$(cat "$RESTART_COUNT_FILE")" -eq 1 ] \
        && grep -q '<hostname>retry-recover</hostname>' "$xml_file" || exit 1

    # Third identical run -> no mv, no restart
    reset_fault_env
    backup_xml_file="$d/backup_3.xml"
    "$REAL_CP" "$xml_file" "$backup_xml_file"
    MV_COUNT_FILE="$d/mv.cnt"; RESTART_COUNT_FILE="$d/restart.cnt"; export MV_COUNT_FILE RESTART_COUNT_FILE
    mv_before=$(cat "$MV_COUNT_FILE")
    run_sync_pipeline
    [ "$tail_rc" -eq 0 ] && [ "$(cat "$MV_COUNT_FILE")" -eq "$mv_before" ] && [ "$(cat "$RESTART_COUNT_FILE")" -eq 1 ] && [ ! -f "$backup_xml_file" ]
) && report_case "22" "Повторный запуск после ошибки" "PASS" "recovered_then_idempotent" || report_case "22" "Повторный запуск после ошибки" "FAIL" "retry_recovery_failed"

# 23: No temp/backup filename collisions when invoked multiple times within the same second
# The real code is executed: the backup-name block of ContextOnly and the mktemp line of sync-conf.sh are
# cut out of the sources (not re-typed here), so removing the collision loop or the random suffix fails this case.
(
    d="$TMPDIR_ROOT/s23"; mkdir -p "$d/backup"
    name_snippet="$d/name_snippet.sh"
    sed -n '/^_ctx_ts=/,/^fi$/p' "$CONTEXT_ONLY" | sed 's|/cf/conf/backup|'"$d/backup"'|g' > "$name_snippet"
    # The block must hold the timestamp+PID name and the collision loop, and must not reach outside $d.
    # shellcheck disable=SC2016 # Literal source text of ContextOnly, not an expansion.
    grep -q '^backup_xml_file="' "$name_snippet" && grep -q '_ctx_seq=\$((_ctx_seq + 1))' "$name_snippet" || exit 1
    ! grep -q '/cf/conf' "$name_snippet" || exit 1
    # Two concurrent shells in the same second get different names (the PID is part of the name).
    b1=$(sh -c ". '$name_snippet'; printf '%s' \"\$backup_xml_file\"")
    b2=$(sh -c ". '$name_snippet'; printf '%s' \"\$backup_xml_file\"")
    [ -n "$b1" ] && [ -n "$b2" ] && [ "$b1" != "$b2" ] || exit 1
    # Same PID and same second (date is fixed here): an existing name gets .1, then .2, never an overwrite.
    seq_out=$(sh -c 'date() { printf "2026-11-25_13-00-00"; }
        . "$1"; first="$backup_xml_file"; : > "$first"
        . "$1"; second="$backup_xml_file"; : > "$second"
        . "$1"; printf "%s\n%s\n%s\n" "$first" "$second" "$backup_xml_file"' sh "$name_snippet")
    [ "$(printf '%s\n' "$seq_out" | wc -l | tr -d ' ')" -eq 3 ] || exit 1
    s1=$(printf '%s\n' "$seq_out" | sed -n 1p); s2=$(printf '%s\n' "$seq_out" | sed -n 2p); s3=$(printf '%s\n' "$seq_out" | sed -n 3p)
    case "$s1" in "$d"/backup/config.xml.2026-11-25_13-00-00.*) ;; *) exit 1 ;; esac
    [ "$s2" = "$s1.1" ] && [ "$s3" = "$s1.2" ] || exit 1
    # The two temporary names of sync-conf.sh come from its own mktemp line and are distinct.
    mk_line="$d/mk_line.sh"
    # shellcheck disable=SC2016 # Literal source text of sync-conf.sh, not an expansion.
    grep '^    _sync_own_tmp=\$(mktemp ' "$SYNC_CONF" > "$mk_line"
    [ "$(wc -l < "$mk_line" | tr -d ' ')" -eq 1 ] || exit 1
    t12=$(sh -c '_target_dir="$2"
        . "$1"; t1="$_sync_own_tmp"
        . "$1"; t2="$_sync_own_tmp"
        printf "%s\n%s\n" "$t1" "$t2"' sh "$mk_line" "$d")
    t1=$(printf '%s\n' "$t12" | sed -n 1p); t2=$(printf '%s\n' "$t12" | sed -n 2p)
    [ -n "$t1" ] && [ -n "$t2" ] && [ "$t1" != "$t2" ] && [ -f "$t1" ] && [ -f "$t2" ] || exit 1
    rm -f "$t1" "$t2"
) && report_case "23" "Отсутствие коллизий временных файлов" "PASS" "distinct_pid_and_seq_names" || report_case "23" "Отсутствие коллизий временных файлов" "FAIL" "filename_collision"

# 24: Foreign temporary and existing backup files are never deleted
(
    d="$TMPDIR_ROOT/s24"; mkdir -p "$d"
    xml_file="$d/config.xml"; backup_xml_file="$d/backup.xml"; LOG="$d/ctx.log"; PID="$d/net.pid"
    reset_fault_env
    build_xml "$xml_file"
    init_case_env "$d"
    sed 's|<hostname>pfsense-test</hostname>|<hostname>keep-foreign</hostname>|' "$backup_xml_file" > "$backup_xml_file.n" && "$REAL_MV" "$backup_xml_file.n" "$backup_xml_file"
    foreign_tmp="$d/.config.xml.tmp.99999.foreign"
    foreign_bak="$d/config-1700000000.xml"
    foreign_ctx="$d/config.xml.2026-11-25_00-00-00.99999"
    echo "FOREIGN_TMP" > "$foreign_tmp"
    echo "FOREIGN_BAK" > "$foreign_bak"
    echo "FOREIGN_CTX" > "$foreign_ctx"
    # First run fails (cp error), second succeeds
    export MOCK_FAIL_CP=1
    run_sync_pipeline
    [ -f "$foreign_tmp" ] && [ -f "$foreign_bak" ] && [ -f "$foreign_ctx" ] || exit 1
    reset_fault_env
    init_case_env "$d"
    sed 's|<hostname>pfsense-test</hostname>|<hostname>keep-foreign</hostname>|' "$backup_xml_file" > "$backup_xml_file.n" && "$REAL_MV" "$backup_xml_file.n" "$backup_xml_file"
    run_sync_pipeline
    [ "$tail_rc" -eq 0 ] \
        && [ "$(cat "$foreign_tmp")" = "FOREIGN_TMP" ] \
        && [ "$(cat "$foreign_bak")" = "FOREIGN_BAK" ] \
        && [ "$(cat "$foreign_ctx")" = "FOREIGN_CTX" ] \
        && [ "$(find "$d" -maxdepth 1 -name ".config.xml.tmp.$$.*" | wc -l | awk '{print $1}')" -eq 0 ]
) && report_case "24" "Отсутствие удаления чужих временных файлов" "PASS" "foreign_tmp_and_backups_untouched" || report_case "24" "Отсутствие удаления чужих временных файлов" "FAIL" "foreign_files_deleted"

# 25: Clean abort on diff error (rc >= 2)
(
    d="$TMPDIR_ROOT/s25"; mkdir -p "$d"
    xml_file="$d/config.xml"; backup_xml_file="$d/backup.xml"; LOG="$d/ctx.log"; PID="$d/net.pid"
    reset_fault_env
    build_xml "$xml_file"
    init_case_env "$d"
    sed 's|<hostname>pfsense-test</hostname>|<hostname>diff-err</hostname>|' "$backup_xml_file" > "$backup_xml_file.n" && "$REAL_MV" "$backup_xml_file.n" "$backup_xml_file"
    md5_before=$(file_md5 "$xml_file")
    export MOCK_FAIL_DIFF_RC2=1 RC_RELOAD_IFACE="YES" RC_RELOAD_ALL="YES" PFCTL="NO"
    run_sync_pipeline
    [ "$tail_rc" -eq 1 ] && [ "${XML_SYNC_FAILED}" = "YES" ] && [ "${CONTEXT_ERROR}" = "YES" ] \
        && [ "${RC_RELOAD_IFACE}" = "NO" ] && [ "${RC_RELOAD_ALL}" = "NO" ] \
        && [ "$(cat "$MV_COUNT_FILE")" -eq 0 ] \
        && [ "$(cat "$RESTART_COUNT_FILE")" -eq 0 ] \
        && [ "$(cat "$PFCTL_COUNT_FILE")" -eq 0 ] \
        && [ "$md5_before" = "$(file_md5 "$xml_file")" ] \
        && [ -f "$PID" ] && grep -q "ERROR: diff failed" "$LOG"
) && report_case "25" "Корректное завершение при ошибке diff с rc >= 2" "PASS" "diff_rc2_aborted_cleanly" || report_case "25" "Корректное завершение при ошибке diff с rc >= 2" "FAIL" "diff_rc2_mishandled"

# 26: Symlink handling (temp file on target dir/fs, target atomically replaced, symlink preserved)
(
    d="$TMPDIR_ROOT/s26"; mkdir -p "$d/cf_conf" "$d/real_conf"
    real_target="$d/real_conf/config.xml"
    xml_file="$d/cf_conf/config.xml"
    backup_xml_file="$d/backup.xml"; LOG="$d/ctx.log"; PID="$d/net.pid"
    reset_fault_env
    build_xml "$real_target"
    "$REAL_CHMOD" 0640 "$real_target"
    ln -s ../real_conf/config.xml "$xml_file"
    init_case_env "$d"
    sed 's|<hostname>pfsense-test</hostname>|<hostname>symlink-target-ok</hostname>|' "$backup_xml_file" > "$backup_xml_file.n" && "$REAL_MV" "$backup_xml_file.n" "$backup_xml_file"
    MKTEMP_LOG="$d/mktemp.log"; : > "$MKTEMP_LOG"; export MKTEMP_LOG
    RC_RELOAD_IFACE="YES"
    run_sync_pipeline
    tmp_made=$(head -n 1 "$MKTEMP_LOG")
    [ "$tail_rc" -eq 0 ] \
        && [ -L "$xml_file" ] \
        && [ "$(readlink "$xml_file")" = "../real_conf/config.xml" ] \
        && [ "$(dirname -- "$tmp_made")" = "$d/real_conf" ] \
        && [ "$(count_own_tmp "$d/real_conf")" -eq 0 ] \
        && [ "$(count_own_tmp "$d/cf_conf")" -eq 0 ] \
        && [ "$(file_mode "$real_target")" = "640" ] \
        && grep -q '<hostname>symlink-target-ok</hostname>' "$real_target" \
        && cmp -s "$backup_xml_file" "$xml_file"
) && report_case "26" "Обработка символической ссылки" "PASS" "symlink_preserved_target_updated_same_dir" || report_case "26" "Обработка символической ссылки" "FAIL" "symlink_broken_or_wrong_dir"

# 27: D-09 bounded retention of pfcontext working backups while preserving pfSense native backups
(
    d="$TMPDIR_ROOT/s27"; mkdir -p "$d/backup"
    xml_file="$d/config.xml"
    backup_xml_file="$d/backup/config.xml.2026-11-27_15-00-05.999"
    LOG="$d/ctx.log"; PID="$d/net.pid"
    reset_fault_env
    build_xml "$xml_file"
    # Seed 4 older pfcontext working backups + 1 native pfSense epoch backup
    for ts in 2026-11-27_15-00-01.101 2026-11-27_15-00-02.102 2026-11-27_15-00-03.103 2026-11-27_15-00-04.104; do
        cp "$xml_file" "$d/backup/config.xml.${ts}"
    done
    cp "$xml_file" "$d/backup/config-1732700000.xml"
    init_case_env "$d"
    sed 's|<hostname>pfsense-test</hostname>|<hostname>prune-ok-27</hostname>|' "$backup_xml_file" > "$backup_xml_file.n" && "$REAL_MV" "$backup_xml_file.n" "$backup_xml_file"
    export PFCTX_BACKUP_KEEP=2
    run_sync_pipeline
    rem_pfctx=$(find "$d/backup" -maxdepth 1 -type f -name 'config.xml.2026-*' | wc -l | awk '{print $1}')
    [ "$tail_rc" -eq 0 ] \
        && [ "$rem_pfctx" -eq 2 ] \
        && [ -f "$backup_xml_file" ] \
        && [ -f "$d/backup/config.xml.2026-11-27_15-00-04.104" ] \
        && [ ! -e "$d/backup/config.xml.2026-11-27_15-00-01.101" ] \
        && [ -f "$d/backup/config-1732700000.xml" ]
) && report_case "27" "D-09: ограниченная ротация рабочих backup pfcontext с сохранением штатных backup pfSense" "PASS" "bounded_retention_ok" || report_case "27" "D-09: ограниченная ротация рабочих backup pfcontext с сохранением штатных backup pfSense" "FAIL" "retention_failed"

echo "SUMMARY: PASS=$PASS_COUNT FAIL=$FAIL_COUNT SKIP=$SKIP_COUNT"
[ "$FAIL_COUNT" -eq 0 ]
