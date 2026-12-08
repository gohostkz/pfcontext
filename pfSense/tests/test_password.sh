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
FIXTURE_XML="$SCRIPT_DIR/fixtures/config.xml"
PFCTX_MODULES_DIR="${PFCTX_MODULES_DIR:-$REPO_DIR/etc/context.d/modules}"
export PFCTX_MODULES_DIR

PASS_COUNT=0
FAIL_COUNT=0
SKIP_COUNT=0


resolve_php_binary() { resolve_php_binary_from php php8.3 php8.2 php8.1 php8.0 php7.4 /opt/pf/php-tools/extracted/usr/bin/php8.3; }

PHP_REAL=$(resolve_php_binary || true)
if [ -z "$PHP_REAL" ]; then
    report_case "0" "Проверка зависимостей (PHP CLI)" "SKIP" "PHP binary not found (set PHP_BINARY)"
    echo "SUMMARY: PASS=$PASS_COUNT FAIL=$FAIL_COUNT SKIP=$SKIP_COUNT"
    exit 0
fi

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

for req in "$CONTEXT_ONLY" "$CHANGEPASS" "$SYNC_CONF" "$FIXTURE_XML"; do
    if [ ! -f "$req" ]; then
        report_case "0" "Проверка файлов проекта ($req)" "FAIL" "missing_required_file"
        echo "SUMMARY: PASS=$PASS_COUNT FAIL=$FAIL_COUNT SKIP=$SKIP_COUNT"
        exit 1
    fi
done

TMPDIR_ROOT=$(mktemp -d "${TMPDIR:-/tmp}/pfctx_tests.XXXXXX")
trap 'rm -rf "$TMPDIR_ROOT"' EXIT
export PFCTX_LOGLEVEL_FILE="$TMPDIR_ROOT/loglevel"

MOCK_BIN="$TMPDIR_ROOT/bin"
INC_DIR="$TMPDIR_ROOT/inc"
mkdir -p "$MOCK_BIN" "$INC_DIR"

# Mock pfSense include files for ChangePassTool
cat > "$INC_DIR/config.inc" <<'EOF'
<?php
$g = [];
function config_del_path($path) {}
function write_config($desc) {
    global $pfctx_new_hash, $pfctx_username;
    if (getenv('MOCK_WRITE_CONFIG_FAIL') === '1') {
        return false;
    }
    if (getenv('MOCK_CHANGEPASS_NOOP') === '1') {
        return ['noop' => true];
    }
    $bad_hash = getenv('MOCK_CHANGEPASS_BAD_HASH');
    $hash_to_write = ($bad_hash !== false && $bad_hash !== '') ? $bad_hash : $pfctx_new_hash;
    $path = getenv('MOCK_XML_FILE');
    $cmd = 'MOCK_REAL_XML=1 xml ed -L -u ' . escapeshellarg("//user[name='{$pfctx_username}']/bcrypt-hash")
         . ' -v ' . escapeshellarg($hash_to_write)
         . ' ' . escapeshellarg($path);
    $rc = 0;
    system($cmd, $rc);
    if ($rc !== 0) {
        return false;
    }
    if (getenv('MOCK_FAIL_AFTER_WRITE') === '1') {
        fwrite(STDERR, "Simulated failure after write_config\n");
        exit(1);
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
    $hash = trim((string)shell_exec('MOCK_REAL_XML=1 xml sel -t -m ' . escapeshellarg("//user[name='admin']") . ' -v "bcrypt-hash" -n ' . escapeshellarg($path)));
    $item = ['name' => $username, 'bcrypt-hash' => $hash];
    if (getenv('MOCK_USER_DISABLED') === '1') {
        $item['disabled'] = '';
    }
    if (getenv('MOCK_USER_EXPIRED') === '1') {
        $item['expires'] = '01/01/2020';
    }
    return ['idx' => 0, 'item' => $item];
}
function is_account_disabled($username) {
    return getenv('MOCK_USER_DISABLED') === '1';
}
function is_account_expired($username) {
    return getenv('MOCK_USER_EXPIRED') === '1';
}
function local_user_set_password(&$user_item_config, $password) {
    global $pfctx_new_hash;
    if (getenv('MOCK_SET_PW_FAIL') === '1') {
        return false;
    }
    $pfctx_new_hash = password_hash($password, PASSWORD_BCRYPT);
    $user_item_config['item']['bcrypt-hash'] = $pfctx_new_hash;
}
function local_user_set(&$user) {
    global $pfctx_new_hash;
    if (getenv('MOCK_SET_USER_FAIL') === '1') {
        return false;
    }
    $flag_file = getenv('MOCK_STATE_FILE');
    if ($flag_file !== false && $flag_file !== '') {
        $state = [
            'disabled_present' => isset($user['disabled']),
            'expires_present' => isset($user['expires']),
            'hash' => $pfctx_new_hash,
        ];
        file_put_contents($flag_file, json_encode($state));
    }
}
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

# Wrapper for php that logs argv and delegates to discovered PHP binary
cat > "$MOCK_BIN/php" <<EOF
#!/bin/sh
printf 'php_argv:' >> "\$ARGV_LOG"
for a in "\$@"; do
    printf ' [%s]' "\$a" >> "\$ARGV_LOG"
done
printf '\n' >> "\$ARGV_LOG"
exec "$PHP_REAL" "\$@"
EOF
chmod +x "$MOCK_BIN/php"

# Wrapper for pfSsh.php that counts calls, logs argv, and runs ChangePassTool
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
printf 'pfSsh_argv:' >> "\$ARGV_LOG"
for a in "\$@"; do
    printf ' [%s]' "\$a" >> "\$ARGV_LOG"
done
printf '\n' >> "\$ARGV_LOG"
if [ "\${FAIL_CHANGEPASS:-0}" = "1" ]; then
    echo "Mock ChangePassTool failure"
    exit 1
fi
exec "$PHP_REAL" -d "include_path=$INC_DIR" "$INC_DIR/pfSsh_runner.php" "\$@"
EOF
chmod +x "$MOCK_BIN/pfSsh.php"

# Wrapper for pfctl so reload-iface.sh tests never touch host PF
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

# Wrapper for xml (uses real xmlstarlet when installed unless fault-injected; otherwise Python ElementTree subset)
cat > "$MOCK_BIN/xml" <<'EOF'
#!/usr/bin/env python3
import os
import subprocess
import sys
import xml.etree.ElementTree as ET

args = sys.argv[1:]
real_bin = os.environ.get('REAL_XMLSTARLET_BIN', '')
real_mode = os.environ.get('MOCK_REAL_XML') == '1'
file_path = args[-1]

if not real_mode:
    fail_sel_file = os.environ.get('MOCK_FAIL_XML_SEL_FILE', '')
    fail_sel_hash_file = os.environ.get('MOCK_FAIL_XML_SEL_WITH_HASH_FILE', '')
    fail_sel_hash = os.environ.get('MOCK_FAIL_XML_SEL_HASH', '')
    fail_ed_file = os.environ.get('MOCK_FAIL_XML_ED_FILE', '')
    noop_ed_file = os.environ.get('MOCK_NOOP_XML_ED_FILE', '')
    if args[0] == 'sel' and fail_sel_hash_file and os.path.abspath(file_path) == os.path.abspath(fail_sel_hash_file):
        if fail_sel_hash:
            print(fail_sel_hash)
        sys.stderr.write('Simulated xml sel failure with stdout hash\n')
        sys.exit(1)
    if args[0] == 'sel' and fail_sel_file and os.path.abspath(file_path) == os.path.abspath(fail_sel_file):
        sys.stderr.write('Simulated xml sel failure\n')
        sys.exit(1)
    if args[0] == 'ed' and fail_ed_file and os.path.abspath(file_path) == os.path.abspath(fail_ed_file):
        sys.stderr.write('Simulated xml ed failure\n')
        sys.exit(1)
    if args[0] == 'ed' and noop_ed_file and os.path.abspath(file_path) == os.path.abspath(noop_ed_file):
        sys.exit(0)

if real_bin:
    res = subprocess.run([real_bin] + args)
    sys.exit(res.returncode)

if args[0] == 'sel':
    tree = ET.parse(file_path)
    root = tree.getroot()
    for user in root.findall('.//user'):
        name_el = user.find('name')
        if name_el is not None and name_el.text == 'admin':
            h = user.find('bcrypt-hash')
            if h is not None and h.text is not None:
                print(h.text)
                sys.exit(0)
    sys.exit(1)
elif args[0] == 'ed':
    val = None
    for i, a in enumerate(args):
        if a == '-v' and i + 1 < len(args):
            val = args[i + 1]
    tree = ET.parse(file_path)
    root = tree.getroot()
    for user in root.findall('.//user'):
        name_el = user.find('name')
        if name_el is not None and name_el.text == 'admin':
            h = user.find('bcrypt-hash')
            if h is None:
                h = ET.SubElement(user, 'bcrypt-hash')
            h.text = val
    tree.write(file_path, encoding='utf-8', xml_declaration=True)
    sys.exit(0)
sys.exit(1)
EOF
chmod +x "$MOCK_BIN/xml"

# Extract exact password section and tail exit/PID section from ContextOnly
PASS_BLOCK="$TMPDIR_ROOT/pass_block.sh"
sed -n '/^# --- Password override logic ---$/,/^# --- Gateway and default route configuration ---$/p' "$CONTEXT_ONLY" | sed '$d' > "$PASS_BLOCK"
TAIL_BLOCK="$TMPDIR_ROOT/tail_block.sh"
sed -n '/^# Remove the PID file after successful completion of operations/,$p' "$CONTEXT_ONLY" > "$TAIL_BLOCK"

export REAL_XMLSTARLET_BIN="$REAL_XMLSTARLET"
export PATH="$MOCK_BIN:$PATH"

make_xml() {
    target="$1"
    hash_val="$2"
    include_tag="$3"
    python3 - "$FIXTURE_XML" "$target" "$hash_val" "$include_tag" <<'PYEOF'
import sys
import xml.etree.ElementTree as ET

src, dst, hval, inc = sys.argv[1:5]
tree = ET.parse(src)
root = tree.getroot()
for user in root.findall('.//user'):
    name_el = user.find('name')
    if name_el is not None and name_el.text == 'admin':
        h = user.find('bcrypt-hash')
        if inc == 'yes':
            if h is None:
                h = ET.SubElement(user, 'bcrypt-hash')
            h.text = hval
        else:
            if h is not None:
                user.remove(h)
tree.write(dst, encoding='utf-8', xml_declaration=True)
PYEOF
}

get_xml_hash() {
    MOCK_REAL_XML=1 "$MOCK_BIN/xml" sel -t -m "//user[name='admin']" -v "bcrypt-hash" -n "$1" 2>/dev/null || true
}

get_call_count() {
    if [ -f "$1" ]; then
        cat "$1"
    else
        echo 0
    fi
}

verify_real_bcrypt() {
    pass="$1"
    hash="$2"
    printf '%s\n%s' "$hash" "$pass" | "$PHP_REAL" -r '
$in = stream_get_contents(STDIN);
$p = explode("\n", $in, 2);
exit((strlen($p[1]) <= 72 && password_verify($p[1], $p[0])) ? 0 : 1);
'
}

reset_fault_env() {
    export FAIL_CHANGEPASS=0
    export MOCK_FAIL_XML_SEL_FILE=""
    export MOCK_FAIL_XML_SEL_WITH_HASH_FILE=""
    export MOCK_FAIL_XML_SEL_HASH=""
    export MOCK_FAIL_XML_ED_FILE=""
    export MOCK_NOOP_XML_ED_FILE=""
    export MOCK_CHANGEPASS_NOOP=0
    export MOCK_CHANGEPASS_BAD_HASH=""
    export MOCK_WRITE_CONFIG_FAIL=0
    export MOCK_FAIL_AFTER_WRITE=0
    export MOCK_SET_PW_FAIL=0
    export MOCK_SET_USER_FAIL=0
    export MOCK_USER_DISABLED=0
    export MOCK_USER_EXPIRED=0
    export MOCK_STATE_FILE=""
    export RESTART_COUNT_FILE=""
    export PFCTL_COUNT_FILE=""
}

run_password_change_test() {
    num="$1"
    title="$2"
    test_pw="$3"

    case_dir="$TMPDIR_ROOT/case_$num"
    mkdir -p "$case_dir"
    xml_file="$case_dir/config.xml"
    backup_xml_file="$case_dir/backup.xml"
    LOG="$case_dir/context.log"
    ARGV_LOG="$case_dir/argv.log"
    CALL_COUNT_FILE="$case_dir/calls.cnt"
    : > "$LOG"
    : > "$ARGV_LOG"
    echo 0 > "$CALL_COUNT_FILE"

    init_hash=$("$PHP_REAL" -r 'echo password_hash("initial_password", PASSWORD_BCRYPT);')
    make_xml "$xml_file" "$init_hash" "yes"
    cp "$xml_file" "$backup_xml_file"

    reset_fault_env
    export MOCK_XML_FILE="$xml_file"
    export ARGV_LOG
    export CALL_COUNT_FILE

    PASSWORD_ROOT=""
    PASSWORD="$test_pw"
    . "$PASS_BLOCK"
    . "$SYNC_CONF"

    final_hash=$(get_xml_hash "$xml_file")
    calls=$(get_call_count "$CALL_COUNT_FILE")
    if [ "$final_hash" != "$init_hash" ] \
        && [ "$calls" -eq 1 ] \
        && [ "${PASSWORD_SYNC_FAILED:-}" = "NO" ] \
        && [ ! -f "$backup_xml_file" ] \
        && verify_real_bcrypt "$test_pw" "$final_hash" \
        && ! grep -Fq "$test_pw" "$LOG" \
        && ! grep -Fq "$test_pw" "$ARGV_LOG"; then
        report_case "$num" "$title" "PASS" "changed+verified+calls=1+no_leak"
    else
        report_case "$num" "$title" "FAIL" "verify_or_leak_failed(calls=$calls)"
    fi
}

# --- Original 20 scenarios ---
run_password_change_test "1" "Обычный буквенно-цифровой пароль" 'AlphaNum12345'
run_password_change_test "2" "Пароль с пробелами" 'pass with spaces inside'
run_password_change_test "3" "Пароль с одинарными кавычками" "pass'with'single'quotes"
run_password_change_test "4" "Пароль с двойными кавычками" 'pass"with"double"quotes'
run_password_change_test "5" "Пароль с символом \$" 'pa$$word$HOME$1'
run_password_change_test "6" "Пароль с обратной косой чертой" 'pass\with\\backslash\'
run_password_change_test "7" "Пароль с обратными кавычками" 'pass`whoami`backtick'
run_password_change_test "8" "Пароль с последовательностью \$()" 'pass$(id)subshell$(uname)'
run_password_change_test "9" "Пароль с точкой с запятой" 'pass;echo pwned;end'
run_password_change_test "10" "Пароль с кириллицей" 'ПарольКириллица123!'

# 11: Empty password
(
    case_dir="$TMPDIR_ROOT/case_11"
    mkdir -p "$case_dir"
    xml_file="$case_dir/config.xml"
    backup_xml_file="$case_dir/backup.xml"
    LOG="$case_dir/context.log"
    ARGV_LOG="$case_dir/argv.log"
    CALL_COUNT_FILE="$case_dir/calls.cnt"
    : > "$LOG"
    : > "$ARGV_LOG"
    echo 0 > "$CALL_COUNT_FILE"
    init_hash=$("$PHP_REAL" -r 'echo password_hash("initial_password", PASSWORD_BCRYPT);')
    make_xml "$xml_file" "$init_hash" "yes"
    cp "$xml_file" "$backup_xml_file"
    reset_fault_env
    export MOCK_XML_FILE="$xml_file" ARGV_LOG CALL_COUNT_FILE
    PASSWORD_ROOT=""
    PASSWORD=""
    . "$PASS_BLOCK"
    . "$SYNC_CONF"
    final_hash=$(get_xml_hash "$xml_file")
    calls=$(get_call_count "$CALL_COUNT_FILE")
    [ "$final_hash" = "$init_hash" ] && [ "$calls" -eq 0 ] && grep -q "Admin password not provided, skipping password change" "$LOG" && [ ! -s "$ARGV_LOG" ]
) && report_case "11" "Пустой пароль" "PASS" "skipped_calls=0" || report_case "11" "Пустой пароль" "FAIL" "unexpected_behavior"

# 12: Match existing bcrypt hash
(
    case_dir="$TMPDIR_ROOT/case_12"
    mkdir -p "$case_dir"
    xml_file="$case_dir/config.xml"
    backup_xml_file="$case_dir/backup.xml"
    LOG="$case_dir/context.log"
    ARGV_LOG="$case_dir/argv.log"
    CALL_COUNT_FILE="$case_dir/calls.cnt"
    : > "$LOG"
    : > "$ARGV_LOG"
    echo 0 > "$CALL_COUNT_FILE"
    pw='Same$Pass'\''123'
    init_hash=$(printf '%s' "$pw" | "$PHP_REAL" -r 'echo password_hash(stream_get_contents(STDIN), PASSWORD_BCRYPT);')
    make_xml "$xml_file" "$init_hash" "yes"
    cp "$xml_file" "$backup_xml_file"
    reset_fault_env
    export MOCK_XML_FILE="$xml_file" ARGV_LOG CALL_COUNT_FILE
    PASSWORD_ROOT=""
    PASSWORD="$pw"
    . "$PASS_BLOCK"
    . "$SYNC_CONF"
    final_hash=$(get_xml_hash "$xml_file")
    calls=$(get_call_count "$CALL_COUNT_FILE")
    [ "$final_hash" = "$init_hash" ] && [ "$calls" -eq 0 ] && grep -q "Admin password unchanged" "$LOG"
) && report_case "12" "Совпадение с существующим bcrypt-хэшем" "PASS" "unchanged_calls=0" || report_case "12" "Совпадение с существующим bcrypt-хэшем" "FAIL" "unexpected_behavior"

# 13: Mismatch with existing bcrypt hash
(
    case_dir="$TMPDIR_ROOT/case_13"
    mkdir -p "$case_dir"
    xml_file="$case_dir/config.xml"
    backup_xml_file="$case_dir/backup.xml"
    LOG="$case_dir/context.log"
    ARGV_LOG="$case_dir/argv.log"
    CALL_COUNT_FILE="$case_dir/calls.cnt"
    : > "$LOG"
    : > "$ARGV_LOG"
    echo 0 > "$CALL_COUNT_FILE"
    init_hash=$("$PHP_REAL" -r 'echo password_hash("old_pass", PASSWORD_BCRYPT);')
    make_xml "$xml_file" "$init_hash" "yes"
    cp "$xml_file" "$backup_xml_file"
    reset_fault_env
    export MOCK_XML_FILE="$xml_file" ARGV_LOG CALL_COUNT_FILE
    PASSWORD_ROOT=""
    PASSWORD="new_different_password"
    . "$PASS_BLOCK"
    . "$SYNC_CONF"
    final_hash=$(get_xml_hash "$xml_file")
    calls=$(get_call_count "$CALL_COUNT_FILE")
    [ "$final_hash" != "$init_hash" ] && [ "$calls" -eq 1 ] && verify_real_bcrypt "new_different_password" "$final_hash" && grep -q "Admin password changed" "$LOG"
) && report_case "13" "Несовпадение с существующим bcrypt-хэшем" "PASS" "changed_calls=1" || report_case "13" "Несовпадение с существующим bcrypt-хэшем" "FAIL" "unexpected_behavior"

# 14: Corrupted hash
(
    case_dir="$TMPDIR_ROOT/case_14"
    mkdir -p "$case_dir"
    xml_file="$case_dir/config.xml"
    backup_xml_file="$case_dir/backup.xml"
    LOG="$case_dir/context.log"
    ARGV_LOG="$case_dir/argv.log"
    CALL_COUNT_FILE="$case_dir/calls.cnt"
    : > "$LOG"
    : > "$ARGV_LOG"
    echo 0 > "$CALL_COUNT_FILE"
    corrupt_hash='$2y$10$corrupted_invalid_hash_value'
    make_xml "$xml_file" "$corrupt_hash" "yes"
    cp "$xml_file" "$backup_xml_file"
    reset_fault_env
    export MOCK_XML_FILE="$xml_file" ARGV_LOG CALL_COUNT_FILE
    PASSWORD_ROOT=""
    PASSWORD="new_password_attempt"
    . "$PASS_BLOCK"
    . "$SYNC_CONF"
    final_hash=$(get_xml_hash "$xml_file")
    calls=$(get_call_count "$CALL_COUNT_FILE")
    [ "$final_hash" = "$corrupt_hash" ] && [ "$calls" -eq 0 ] && grep -q "ERROR: failed to verify existing admin password hash (rc=3" "$LOG"
) && report_case "14" "Повреждённый хэш" "PASS" "rc=3_calls=0_no_change" || report_case "14" "Повреждённый хэш" "FAIL" "unexpected_behavior"

# 15: Missing hash
(
    case_dir="$TMPDIR_ROOT/case_15"
    mkdir -p "$case_dir"
    xml_file="$case_dir/config.xml"
    backup_xml_file="$case_dir/backup.xml"
    LOG="$case_dir/context.log"
    ARGV_LOG="$case_dir/argv.log"
    CALL_COUNT_FILE="$case_dir/calls.cnt"
    : > "$LOG"
    : > "$ARGV_LOG"
    echo 0 > "$CALL_COUNT_FILE"
    make_xml "$xml_file" "" "no"
    cp "$xml_file" "$backup_xml_file"
    reset_fault_env
    export MOCK_XML_FILE="$xml_file" ARGV_LOG CALL_COUNT_FILE
    PASSWORD_ROOT=""
    PASSWORD="new_password_attempt"
    . "$PASS_BLOCK"
    . "$SYNC_CONF"
    final_hash=$(get_xml_hash "$xml_file")
    calls=$(get_call_count "$CALL_COUNT_FILE")
    [ -z "$final_hash" ] && [ "$calls" -eq 0 ] && grep -q "ERROR: failed to verify existing admin password hash (rc=2" "$LOG"
) && report_case "15" "Отсутствующий хэш" "PASS" "rc=2_calls=0_no_change" || report_case "15" "Отсутствующий хэш" "FAIL" "unexpected_behavior"

# 16: Simultaneous PASSWORD_ROOT and PASSWORD
(
    case_dir="$TMPDIR_ROOT/case_16"
    mkdir -p "$case_dir"
    xml_file="$case_dir/config.xml"
    backup_xml_file="$case_dir/backup.xml"
    LOG="$case_dir/context.log"
    ARGV_LOG="$case_dir/argv.log"
    CALL_COUNT_FILE="$case_dir/calls.cnt"
    : > "$LOG"
    : > "$ARGV_LOG"
    echo 0 > "$CALL_COUNT_FILE"
    init_hash=$("$PHP_REAL" -r 'echo password_hash("initial_password", PASSWORD_BCRYPT);')
    make_xml "$xml_file" "$init_hash" "yes"
    cp "$xml_file" "$backup_xml_file"
    reset_fault_env
    export MOCK_XML_FILE="$xml_file" ARGV_LOG CALL_COUNT_FILE
    PASSWORD_ROOT='RootWins$123'
    PASSWORD='UserLoses$456'
    . "$PASS_BLOCK"
    . "$SYNC_CONF"
    final_hash=$(get_xml_hash "$xml_file")
    calls=$(get_call_count "$CALL_COUNT_FILE")
    [ "$calls" -eq 1 ] && verify_real_bcrypt 'RootWins$123' "$final_hash" && ! verify_real_bcrypt 'UserLoses$456' "$final_hash" && grep -q "PASSWORD_ROOT detected" "$LOG"
) && report_case "16" "Одновременная передача PASSWORD_ROOT и PASSWORD" "PASS" "password_root_priority_calls=1" || report_case "16" "Одновременная передача PASSWORD_ROOT и PASSWORD" "FAIL" "priority_failed"

# 17: Repeated application of the same context
(
    case_dir="$TMPDIR_ROOT/case_17"
    mkdir -p "$case_dir"
    xml_file="$case_dir/config.xml"
    backup_xml_file="$case_dir/backup.xml"
    LOG="$case_dir/context.log"
    ARGV_LOG="$case_dir/argv.log"
    CALL_COUNT_FILE="$case_dir/calls.cnt"
    : > "$LOG"
    : > "$ARGV_LOG"
    echo 0 > "$CALL_COUNT_FILE"
    init_hash=$("$PHP_REAL" -r 'echo password_hash("initial_password", PASSWORD_BCRYPT);')
    make_xml "$xml_file" "$init_hash" "yes"
    cp "$xml_file" "$backup_xml_file"
    reset_fault_env
    export MOCK_XML_FILE="$xml_file" ARGV_LOG CALL_COUNT_FILE
    pw='Idempotent$Pass!99'

    PASSWORD_ROOT=""
    PASSWORD="$pw"
    . "$PASS_BLOCK"
    . "$SYNC_CONF"
    hash_after_first=$(get_xml_hash "$xml_file")
    calls_first=$(get_call_count "$CALL_COUNT_FILE")

    : > "$LOG"
    : > "$ARGV_LOG"
    backup_xml_file="$case_dir/backup2.xml"
    cp "$xml_file" "$backup_xml_file"
    PASSWORD_ROOT=""
    PASSWORD="$pw"
    . "$PASS_BLOCK"
    . "$SYNC_CONF"
    hash_after_second=$(get_xml_hash "$xml_file")
    calls_total=$(get_call_count "$CALL_COUNT_FILE")

    [ "$calls_first" -eq 1 ] && [ "$calls_total" -eq 1 ] && [ "$hash_after_first" = "$hash_after_second" ] && grep -q "Admin password unchanged" "$LOG"
) && report_case "17" "Повторное применение одинакового контекста" "PASS" "idempotent_calls=1_then_0" || report_case "17" "Повторное применение одинакового контекста" "FAIL" "not_idempotent"

# 18: ChangePassTool failure
(
    case_dir="$TMPDIR_ROOT/case_18"
    mkdir -p "$case_dir"
    xml_file="$case_dir/config.xml"
    backup_xml_file="$case_dir/backup.xml"
    LOG="$case_dir/context.log"
    ARGV_LOG="$case_dir/argv.log"
    CALL_COUNT_FILE="$case_dir/calls.cnt"
    : > "$LOG"
    : > "$ARGV_LOG"
    echo 0 > "$CALL_COUNT_FILE"
    init_hash=$("$PHP_REAL" -r 'echo password_hash("initial_password", PASSWORD_BCRYPT);')
    make_xml "$xml_file" "$init_hash" "yes"
    cp "$xml_file" "$backup_xml_file"
    reset_fault_env
    export MOCK_XML_FILE="$xml_file" ARGV_LOG CALL_COUNT_FILE FAIL_CHANGEPASS=1
    PASSWORD_ROOT=""
    PASSWORD='SecretShouldNotLeak!1'
    . "$PASS_BLOCK"
    . "$SYNC_CONF"
    final_hash=$(get_xml_hash "$xml_file")
    calls=$(get_call_count "$CALL_COUNT_FILE")
    [ "$final_hash" = "$init_hash" ] && [ "$calls" -eq 1 ] && grep -q "ERROR: failed to change admin password via ChangePassTool" "$LOG" && ! grep -Fq 'SecretShouldNotLeak!1' "$LOG"
) && report_case "18" "Ошибка выполнения ChangePassTool" "PASS" "error_logged_hash_preserved" || report_case "18" "Ошибка выполнения ChangePassTool" "FAIL" "unexpected_behavior"

# 19: Preserved after sync-conf.sh (with simultaneous XML change)
(
    case_dir="$TMPDIR_ROOT/case_19"
    mkdir -p "$case_dir"
    xml_file="$case_dir/config.xml"
    backup_xml_file="$case_dir/backup.xml"
    LOG="$case_dir/context.log"
    ARGV_LOG="$case_dir/argv.log"
    CALL_COUNT_FILE="$case_dir/calls.cnt"
    : > "$LOG"
    : > "$ARGV_LOG"
    echo 0 > "$CALL_COUNT_FILE"
    init_hash=$("$PHP_REAL" -r 'echo password_hash("initial_password", PASSWORD_BCRYPT);')
    make_xml "$xml_file" "$init_hash" "yes"
    cp "$xml_file" "$backup_xml_file"
    sed 's|<hostname>pfsense-test</hostname>|<hostname>fw-updated</hostname>|' "$backup_xml_file" > "$backup_xml_file.tmp" && mv "$backup_xml_file.tmp" "$backup_xml_file"
    reset_fault_env
    export MOCK_XML_FILE="$xml_file" ARGV_LOG CALL_COUNT_FILE
    PASSWORD_ROOT=""
    PASSWORD='SyncPreserved$Pass!'
    . "$PASS_BLOCK"
    . "$SYNC_CONF"
    final_hash=$(get_xml_hash "$xml_file")
    verify_real_bcrypt 'SyncPreserved$Pass!' "$final_hash" && grep -q '<hostname>fw-updated</hostname>' "$xml_file"
) && report_case "19" "Сохранение нового пароля после синхронизации XML" "PASS" "preserved_with_hostname_diff" || report_case "19" "Сохранение нового пароля после синхронизации XML" "FAIL" "overwritten_by_sync"

# 20: No exposure in logs and argv
(
    case_dir="$TMPDIR_ROOT/case_20"
    mkdir -p "$case_dir"
    xml_file="$case_dir/config.xml"
    backup_xml_file="$case_dir/backup.xml"
    LOG="$case_dir/context.log"
    ARGV_LOG="$case_dir/argv.log"
    CALL_COUNT_FILE="$case_dir/calls.cnt"
    : > "$LOG"
    : > "$ARGV_LOG"
    echo 0 > "$CALL_COUNT_FILE"
    init_hash=$("$PHP_REAL" -r 'echo password_hash("initial_password", PASSWORD_BCRYPT);')
    make_xml "$xml_file" "$init_hash" "yes"
    cp "$xml_file" "$backup_xml_file"
    reset_fault_env
    export MOCK_XML_FILE="$xml_file" ARGV_LOG CALL_COUNT_FILE
    SECRET_PW='SuperSecretToken_NoLeak_987!'
    SECRET_ROOT='RootSecretToken_NoLeak_654!'
    PASSWORD_ROOT="$SECRET_ROOT"
    PASSWORD="$SECRET_PW"
    . "$PASS_BLOCK"
    . "$SYNC_CONF"
    final_hash=$(get_xml_hash "$xml_file")
    calls=$(get_call_count "$CALL_COUNT_FILE")
    [ "$calls" -eq 1 ] \
        && [ "$final_hash" != "$init_hash" ] \
        && [ "${PASSWORD_SYNC_FAILED:-}" = "NO" ] \
        && verify_real_bcrypt "$SECRET_ROOT" "$final_hash" \
        && ! grep -Fq "$SECRET_PW" "$LOG" \
        && ! grep -Fq "$SECRET_PW" "$ARGV_LOG" \
        && ! grep -Fq "$SECRET_ROOT" "$LOG" \
        && ! grep -Fq "$SECRET_ROOT" "$ARGV_LOG" \
        && ! grep -Fq "$final_hash" "$LOG"
) && report_case "20" "Отсутствие раскрытия паролей в журналах и аргументах процессов" "PASS" "absent_in_log_and_argv" || report_case "20" "Отсутствие раскрытия паролей в журналах и аргументах процессов" "FAIL" "secret_leaked"

# --- New Stage 2 stabilization scenarios ---

# 21: Error reading new bcrypt hash after ChangePassTool succeeds
(
    case_dir="$TMPDIR_ROOT/case_21"
    mkdir -p "$case_dir"
    xml_file="$case_dir/config.xml"
    backup_xml_file="$case_dir/backup.xml"
    LOG="$case_dir/context.log"
    ARGV_LOG="$case_dir/argv.log"
    CALL_COUNT_FILE="$case_dir/calls.cnt"
    : > "$LOG"
    : > "$ARGV_LOG"
    echo 0 > "$CALL_COUNT_FILE"
    init_hash=$("$PHP_REAL" -r 'echo password_hash("initial_password", PASSWORD_BCRYPT);')
    make_xml "$xml_file" "$init_hash" "yes"
    cp "$xml_file" "$backup_xml_file"
    reset_fault_env
    export MOCK_XML_FILE="$xml_file" ARGV_LOG CALL_COUNT_FILE MOCK_FAIL_XML_SEL_FILE="$xml_file"
    PASSWORD_ROOT=""
    PASSWORD='NewPassReadFail1!'
    . "$PASS_BLOCK"
    . "$SYNC_CONF"
    final_xml_hash=$(get_xml_hash "$xml_file")
    backup_hash=$(get_xml_hash "$backup_xml_file")
    [ "${PASSWORD_SYNC_FAILED:-}" = "YES" ] \
        && verify_real_bcrypt 'NewPassReadFail1!' "$final_xml_hash" \
        && [ "$backup_hash" = "$init_hash" ] \
        && [ -f "$backup_xml_file" ] \
        && grep -q "unable to read new admin bcrypt-hash" "$LOG" \
        && grep -q "skipping config.xml sync due to password hash sync failure" "$LOG"
) && report_case "21" "Ошибка чтения нового bcrypt-хэша после смены пароля" "PASS" "sync_aborted_new_hash_preserved" || report_case "21" "Ошибка чтения нового bcrypt-хэша после смены пароля" "FAIL" "sync_did_not_abort"

# 22: Error writing bcrypt hash into backup XML
(
    case_dir="$TMPDIR_ROOT/case_22"
    mkdir -p "$case_dir"
    xml_file="$case_dir/config.xml"
    backup_xml_file="$case_dir/backup.xml"
    LOG="$case_dir/context.log"
    ARGV_LOG="$case_dir/argv.log"
    CALL_COUNT_FILE="$case_dir/calls.cnt"
    : > "$LOG"
    : > "$ARGV_LOG"
    echo 0 > "$CALL_COUNT_FILE"
    init_hash=$("$PHP_REAL" -r 'echo password_hash("initial_password", PASSWORD_BCRYPT);')
    make_xml "$xml_file" "$init_hash" "yes"
    cp "$xml_file" "$backup_xml_file"
    reset_fault_env
    export MOCK_XML_FILE="$xml_file" ARGV_LOG CALL_COUNT_FILE MOCK_FAIL_XML_ED_FILE="$backup_xml_file"
    PASSWORD_ROOT=""
    PASSWORD='NewPassWriteFail2!'
    . "$PASS_BLOCK"
    . "$SYNC_CONF"
    final_xml_hash=$(get_xml_hash "$xml_file")
    [ "${PASSWORD_SYNC_FAILED:-}" = "YES" ] \
        && verify_real_bcrypt 'NewPassWriteFail2!' "$final_xml_hash" \
        && [ -f "$backup_xml_file" ] \
        && grep -q "failed to write admin bcrypt-hash into backup XML" "$LOG" \
        && grep -q "skipping config.xml sync due to password hash sync failure" "$LOG"
) && report_case "22" "Ошибка записи bcrypt-хэша в рабочую копию" "PASS" "sync_aborted_new_hash_preserved" || report_case "22" "Ошибка записи bcrypt-хэша в рабочую копию" "FAIL" "sync_did_not_abort"

# 23: xml ed exits 0, but backup XML value did not change
(
    case_dir="$TMPDIR_ROOT/case_23"
    mkdir -p "$case_dir"
    xml_file="$case_dir/config.xml"
    backup_xml_file="$case_dir/backup.xml"
    LOG="$case_dir/context.log"
    ARGV_LOG="$case_dir/argv.log"
    CALL_COUNT_FILE="$case_dir/calls.cnt"
    : > "$LOG"
    : > "$ARGV_LOG"
    echo 0 > "$CALL_COUNT_FILE"
    init_hash=$("$PHP_REAL" -r 'echo password_hash("initial_password", PASSWORD_BCRYPT);')
    make_xml "$xml_file" "$init_hash" "yes"
    cp "$xml_file" "$backup_xml_file"
    reset_fault_env
    export MOCK_XML_FILE="$xml_file" ARGV_LOG CALL_COUNT_FILE MOCK_NOOP_XML_ED_FILE="$backup_xml_file"
    PASSWORD_ROOT=""
    PASSWORD='SilentNoopWrite3!'
    . "$PASS_BLOCK"
    . "$SYNC_CONF"
    final_xml_hash=$(get_xml_hash "$xml_file")
    backup_hash=$(get_xml_hash "$backup_xml_file")
    [ "${PASSWORD_SYNC_FAILED:-}" = "YES" ] \
        && verify_real_bcrypt 'SilentNoopWrite3!' "$final_xml_hash" \
        && [ "$backup_hash" = "$init_hash" ] \
        && ! grep -q "Synced admin bcrypt-hash into backup XML" "$LOG" \
        && grep -q "backup XML bcrypt-hash verification failed after write" "$LOG"
) && report_case "23" "XML-операция завершилась успешно, но значение не изменилось" "PASS" "reread_caught_mismatch" || report_case "23" "XML-операция завершилась успешно, но значение не изменилось" "FAIL" "silent_noop_missed"

# 24: ChangePassTool exits 0, but password hash in config.xml did not change
(
    case_dir="$TMPDIR_ROOT/case_24"
    mkdir -p "$case_dir"
    xml_file="$case_dir/config.xml"
    backup_xml_file="$case_dir/backup.xml"
    LOG="$case_dir/context.log"
    ARGV_LOG="$case_dir/argv.log"
    CALL_COUNT_FILE="$case_dir/calls.cnt"
    : > "$LOG"
    : > "$ARGV_LOG"
    echo 0 > "$CALL_COUNT_FILE"
    init_hash=$("$PHP_REAL" -r 'echo password_hash("initial_password", PASSWORD_BCRYPT);')
    make_xml "$xml_file" "$init_hash" "yes"
    cp "$xml_file" "$backup_xml_file"
    reset_fault_env
    export MOCK_XML_FILE="$xml_file" ARGV_LOG CALL_COUNT_FILE MOCK_CHANGEPASS_NOOP=1
    PASSWORD_ROOT=""
    PASSWORD='WantedNewPass4!'
    . "$PASS_BLOCK"
    . "$SYNC_CONF"
    final_xml_hash=$(get_xml_hash "$xml_file")
    [ "${PASSWORD_SYNC_FAILED:-}" = "YES" ] \
        && [ "$final_xml_hash" = "$init_hash" ] \
        && ! grep -q "Admin password changed" "$LOG" \
        && grep -q "failed validation (rc=1)" "$LOG"
) && report_case "24" "ChangePassTool завершился с кодом 0, но пароль фактически не изменился" "PASS" "validation_caught_noop" || report_case "24" "ChangePassTool завершился с кодом 0, но пароль фактически не изменился" "FAIL" "false_success_reported"

# 25: Invalid format of new hash written by ChangePassTool
(
    case_dir="$TMPDIR_ROOT/case_25"
    mkdir -p "$case_dir"
    xml_file="$case_dir/config.xml"
    backup_xml_file="$case_dir/backup.xml"
    LOG="$case_dir/context.log"
    ARGV_LOG="$case_dir/argv.log"
    CALL_COUNT_FILE="$case_dir/calls.cnt"
    : > "$LOG"
    : > "$ARGV_LOG"
    echo 0 > "$CALL_COUNT_FILE"
    init_hash=$("$PHP_REAL" -r 'echo password_hash("initial_password", PASSWORD_BCRYPT);')
    make_xml "$xml_file" "$init_hash" "yes"
    cp "$xml_file" "$backup_xml_file"
    reset_fault_env
    export MOCK_XML_FILE="$xml_file" ARGV_LOG CALL_COUNT_FILE MOCK_CHANGEPASS_BAD_HASH='$5$rounds=5000$invalidformat'
    PASSWORD_ROOT=""
    PASSWORD='WantedNewPass5!'
    . "$PASS_BLOCK"
    . "$SYNC_CONF"
    [ "${PASSWORD_SYNC_FAILED:-}" = "YES" ] \
        && ! grep -q "Admin password changed" "$LOG" \
        && grep -q "failed validation (rc=3)" "$LOG" \
        && grep -q "skipping config.xml sync due to password hash sync failure" "$LOG"
) && report_case "25" "Некорректный формат нового хэша" "PASS" "invalid_format_rejected_rc3" || report_case "25" "Некорректный формат нового хэша" "FAIL" "unexpected_behavior"

# 26 & 27: Simultaneous password + network/config change on sync error, and no old password restoration via sync-conf.sh
{
    case_dir="$TMPDIR_ROOT/case_26"
    mkdir -p "$case_dir"
    xml_file="$case_dir/config.xml"
    backup_xml_file="$case_dir/backup.xml"
    LOG="$case_dir/context.log"
    ARGV_LOG="$case_dir/argv.log"
    CALL_COUNT_FILE="$case_dir/calls.cnt"
    : > "$LOG"
    : > "$ARGV_LOG"
    echo 0 > "$CALL_COUNT_FILE"
    init_hash=$("$PHP_REAL" -r 'echo password_hash("initial_password", PASSWORD_BCRYPT);')
    make_xml "$xml_file" "$init_hash" "yes"
    cp "$xml_file" "$backup_xml_file"
    # Simulate network/interface/hostname change in backup_xml_file
    sed 's|<interfaces[[:space:]]*/>|<interfaces><lan><ipaddr>10.0.0.1</ipaddr></lan></interfaces>|' "$backup_xml_file" > "$backup_xml_file.tmp" && mv "$backup_xml_file.tmp" "$backup_xml_file"
    reset_fault_env
    export MOCK_XML_FILE="$xml_file" ARGV_LOG CALL_COUNT_FILE MOCK_FAIL_XML_ED_FILE="$backup_xml_file"
    PASSWORD_ROOT=""
    PASSWORD='NewNetAndPass6!'
    . "$PASS_BLOCK"
    . "$SYNC_CONF"
    final_xml_hash=$(get_xml_hash "$xml_file")
    backup_hash=$(get_xml_hash "$backup_xml_file")
    if [ "${PASSWORD_SYNC_FAILED:-}" = "YES" ] \
        && verify_real_bcrypt 'NewNetAndPass6!' "$final_xml_hash" \
        && ! verify_real_bcrypt 'initial_password' "$final_xml_hash" \
        && [ "$backup_hash" = "$init_hash" ] \
        && [ -f "$backup_xml_file" ] \
        && ! grep -q '10.0.0.1' "$xml_file"; then
        report_case "26" "Одновременное изменение пароля и сетевой конфигурации при ошибке синхронизации" "PASS" "sync_skipped_xml_safe"
        report_case "27" "Отсутствие восстановления старого пароля через sync-conf.sh" "PASS" "new_hash_retained_in_config_xml"
    else
        report_case "26" "Одновременное изменение пароля и сетевой конфигурации при ошибке синхронизации" "FAIL" "sync_corrupted_state"
        report_case "27" "Отсутствие восстановления старого пароля через sync-conf.sh" "FAIL" "old_password_restored"
    fi
}

# 28: Retry after sync error
(
    case_dir="$TMPDIR_ROOT/case_28"
    mkdir -p "$case_dir"
    xml_file="$case_dir/config.xml"
    backup_xml_file="$case_dir/backup.xml"
    LOG="$case_dir/context.log"
    ARGV_LOG="$case_dir/argv.log"
    CALL_COUNT_FILE="$case_dir/calls.cnt"
    : > "$LOG"
    : > "$ARGV_LOG"
    echo 0 > "$CALL_COUNT_FILE"
    init_hash=$("$PHP_REAL" -r 'echo password_hash("initial_password", PASSWORD_BCRYPT);')
    make_xml "$xml_file" "$init_hash" "yes"
    cp "$xml_file" "$backup_xml_file"
    reset_fault_env
    export MOCK_XML_FILE="$xml_file" ARGV_LOG CALL_COUNT_FILE MOCK_FAIL_XML_ED_FILE="$backup_xml_file"
    PASSWORD_ROOT=""
    PASSWORD='RetryAfterSyncErr7!'
    . "$PASS_BLOCK"
    . "$SYNC_CONF"
    first_calls=$(get_call_count "$CALL_COUNT_FILE")

    # Second run (fault cleared, new backup created from config.xml just like ContextOnly line 14)
    reset_fault_env
    : > "$LOG"
    backup_xml_file="$case_dir/backup_retry.xml"
    cp "$xml_file" "$backup_xml_file"
    sed 's|<hostname>pfsense-test</hostname>|<hostname>retry-ok</hostname>|' "$backup_xml_file" > "$backup_xml_file.tmp" && mv "$backup_xml_file.tmp" "$backup_xml_file"
    PASSWORD_ROOT=""
    PASSWORD='RetryAfterSyncErr7!'
    . "$PASS_BLOCK"
    . "$SYNC_CONF"
    second_calls=$(get_call_count "$CALL_COUNT_FILE")
    final_hash=$(get_xml_hash "$xml_file")

    [ "$first_calls" -eq 1 ] && [ "$second_calls" -eq 1 ] \
        && [ "${PASSWORD_SYNC_FAILED:-}" = "NO" ] \
        && verify_real_bcrypt 'RetryAfterSyncErr7!' "$final_hash" \
        && grep -q "Admin password unchanged" "$LOG" \
        && grep -q '<hostname>retry-ok</hostname>' "$xml_file"
) && report_case "28" "Повторный запуск после ошибки синхронизации" "PASS" "recovered_idempotently_calls=1" || report_case "28" "Повторный запуск после ошибки синхронизации" "FAIL" "retry_failed"

# 29-35: bcrypt boundaries, whitespace, newlines
pw71=$(printf '%71s' '' | tr ' ' 'a')
pw72=$(printf '%72s' '' | tr ' ' 'b')
pw73a="${pw72}X"
pw73b="${pw72}Y"
pw_utf8_72='ЯЯЯЯЯЯЯЯЯЯЯЯЯЯЯЯЯЯЯЯЯЯЯЯЯЯЯЯЯЯЯЯЯЯЯЯ' # 36 Cyrillic chars = 72 UTF-8 bytes
pw_utf8_74="${pw_utf8_72}Я"                          # 37 Cyrillic chars = 74 UTF-8 bytes

run_password_change_test "29" "Граничная длина bcrypt: 71 байт" "$pw71"
run_password_change_test "30" "Граничная длина bcrypt: 72 байта" "$pw72"

# 31: 73 bytes rejected without silent truncation
(
    case_dir="$TMPDIR_ROOT/case_31"
    mkdir -p "$case_dir"
    xml_file="$case_dir/config.xml"
    backup_xml_file="$case_dir/backup.xml"
    LOG="$case_dir/context.log"
    ARGV_LOG="$case_dir/argv.log"
    CALL_COUNT_FILE="$case_dir/calls.cnt"
    : > "$LOG"
    : > "$ARGV_LOG"
    echo 0 > "$CALL_COUNT_FILE"
    init_hash=$("$PHP_REAL" -r 'echo password_hash("initial_password", PASSWORD_BCRYPT);')
    make_xml "$xml_file" "$init_hash" "yes"
    cp "$xml_file" "$backup_xml_file"
    reset_fault_env
    export MOCK_XML_FILE="$xml_file" ARGV_LOG CALL_COUNT_FILE
    PASSWORD_ROOT=""
    PASSWORD="$pw73a"
    . "$PASS_BLOCK"
    . "$SYNC_CONF"
    final_hash=$(get_xml_hash "$xml_file")
    calls=$(get_call_count "$CALL_COUNT_FILE")
    [ "$final_hash" = "$init_hash" ] && [ "$calls" -eq 0 ] && grep -q "exceeds maximum bcrypt length of 72 bytes" "$LOG" && ! grep -Fq "$pw73a" "$LOG"
) && report_case "31" "Граничная длина bcrypt: 73 байта (отклонение без усечения)" "PASS" "rejected_rc=4_calls=0" || report_case "31" "Граничная длина bcrypt: 73 байта (отклонение без усечения)" "FAIL" "accepted_or_truncated"

# 32: Passwords matching in first 72 bytes but differing at byte 73
(
    case_dir="$TMPDIR_ROOT/case_32"
    mkdir -p "$case_dir"
    xml_file="$case_dir/config.xml"
    backup_xml_file="$case_dir/backup.xml"
    LOG="$case_dir/context.log"
    ARGV_LOG="$case_dir/argv.log"
    CALL_COUNT_FILE="$case_dir/calls.cnt"
    : > "$LOG"
    : > "$ARGV_LOG"
    echo 0 > "$CALL_COUNT_FILE"
    init_hash=$(printf '%s' "$pw72" | "$PHP_REAL" -r 'echo password_hash(stream_get_contents(STDIN), PASSWORD_BCRYPT);')
    make_xml "$xml_file" "$init_hash" "yes"
    cp "$xml_file" "$backup_xml_file"
    reset_fault_env
    export MOCK_XML_FILE="$xml_file" ARGV_LOG CALL_COUNT_FILE
    PASSWORD_ROOT=""
    PASSWORD="$pw73b"
    . "$PASS_BLOCK"
    . "$SYNC_CONF"
    calls=$(get_call_count "$CALL_COUNT_FILE")
    [ "$calls" -eq 0 ] && grep -q "exceeds maximum bcrypt length of 72 bytes" "$LOG" && ! grep -q "Admin password unchanged" "$LOG"
) && report_case "32" "Совпадение первых 72 байт и отличие в 73-м байте" "PASS" "rejected_not_matched" || report_case "32" "Совпадение первых 72 байт и отличие в 73-м байте" "FAIL" "false_match_via_truncation"

# 33: Multi-byte UTF-8 boundary (72 bytes OK, 74 bytes rejected)
(
    case_dir="$TMPDIR_ROOT/case_33"
    mkdir -p "$case_dir"
    xml_file="$case_dir/config.xml"
    backup_xml_file="$case_dir/backup.xml"
    LOG="$case_dir/context.log"
    ARGV_LOG="$case_dir/argv.log"
    CALL_COUNT_FILE="$case_dir/calls.cnt"
    : > "$LOG"
    : > "$ARGV_LOG"
    echo 0 > "$CALL_COUNT_FILE"
    init_hash=$("$PHP_REAL" -r 'echo password_hash("initial_password", PASSWORD_BCRYPT);')
    make_xml "$xml_file" "$init_hash" "yes"
    cp "$xml_file" "$backup_xml_file"
    reset_fault_env
    export MOCK_XML_FILE="$xml_file" ARGV_LOG CALL_COUNT_FILE
    PASSWORD_ROOT=""
    PASSWORD="$pw_utf8_72"
    . "$PASS_BLOCK"
    . "$SYNC_CONF"
    h72=$(get_xml_hash "$xml_file")
    c1=$(get_call_count "$CALL_COUNT_FILE")

    : > "$LOG"
    backup_xml_file="$case_dir/backup2.xml"
    cp "$xml_file" "$backup_xml_file"
    PASSWORD="$pw_utf8_74"
    . "$PASS_BLOCK"
    . "$SYNC_CONF"
    h74=$(get_xml_hash "$xml_file")
    c2=$(get_call_count "$CALL_COUNT_FILE")

    [ "$c1" -eq 1 ] && [ "$c2" -eq 1 ] && [ "$h72" = "$h74" ] && verify_real_bcrypt "$pw_utf8_72" "$h72" && grep -q "exceeds maximum bcrypt length of 72 bytes" "$LOG"
) && report_case "33" "Многобайтовые UTF-8 пароли (72 байта OK / 74 байта отказ)" "PASS" "utf8_byte_limit_enforced" || report_case "33" "Многобайтовые UTF-8 пароли (72 байта OK / 74 байта отказ)" "FAIL" "utf8_boundary_failed"

# 34: Leading and trailing spaces preserved
(
    case_dir="$TMPDIR_ROOT/case_34"
    mkdir -p "$case_dir"
    xml_file="$case_dir/config.xml"
    backup_xml_file="$case_dir/backup.xml"
    LOG="$case_dir/context.log"
    ARGV_LOG="$case_dir/argv.log"
    CALL_COUNT_FILE="$case_dir/calls.cnt"
    : > "$LOG"
    : > "$ARGV_LOG"
    echo 0 > "$CALL_COUNT_FILE"
    init_hash=$("$PHP_REAL" -r 'echo password_hash("initial_password", PASSWORD_BCRYPT);')
    make_xml "$xml_file" "$init_hash" "yes"
    cp "$xml_file" "$backup_xml_file"
    reset_fault_env
    export MOCK_XML_FILE="$xml_file" ARGV_LOG CALL_COUNT_FILE
    pw_ws='  lead_and_trail_spaces  '
    PASSWORD_ROOT=""
    PASSWORD="$pw_ws"
    . "$PASS_BLOCK"
    . "$SYNC_CONF"
    h=$(get_xml_hash "$xml_file")
    verify_real_bcrypt "$pw_ws" "$h" && ! verify_real_bcrypt "lead_and_trail_spaces" "$h"
) && report_case "34" "Пароли с начальными и завершающими пробелами" "PASS" "spaces_preserved_verbatim" || report_case "34" "Пароли с начальными и завершающими пробелами" "FAIL" "spaces_trimmed"

# 35: Embedded and trailing newline preserved
(
    case_dir="$TMPDIR_ROOT/case_35"
    mkdir -p "$case_dir"
    xml_file="$case_dir/config.xml"
    backup_xml_file="$case_dir/backup.xml"
    LOG="$case_dir/context.log"
    ARGV_LOG="$case_dir/argv.log"
    CALL_COUNT_FILE="$case_dir/calls.cnt"
    : > "$LOG"
    : > "$ARGV_LOG"
    echo 0 > "$CALL_COUNT_FILE"
    init_hash=$("$PHP_REAL" -r 'echo password_hash("initial_password", PASSWORD_BCRYPT);')
    make_xml "$xml_file" "$init_hash" "yes"
    cp "$xml_file" "$backup_xml_file"
    reset_fault_env
    export MOCK_XML_FILE="$xml_file" ARGV_LOG CALL_COUNT_FILE
    pw_nl=$(printf 'line1\nline2\nX')
    # append trailing newline cleanly via subshell avoid strip: use raw printf in variable
    pw_nl="${pw_nl%X}"
    PASSWORD_ROOT=""
    PASSWORD="$pw_nl"
    . "$PASS_BLOCK"
    . "$SYNC_CONF"
    h=$(get_xml_hash "$xml_file")
    # Also verify second run is idempotent
    backup_xml_file="$case_dir/backup2.xml"
    cp "$xml_file" "$backup_xml_file"
    : > "$LOG"
    . "$PASS_BLOCK"
    . "$SYNC_CONF"
    c=$(get_call_count "$CALL_COUNT_FILE")
    [ "$c" -eq 1 ] && verify_real_bcrypt "$pw_nl" "$h" && ! verify_real_bcrypt "$(printf 'line1\nline2')" "$h" && grep -q "Admin password unchanged" "$LOG"
) && report_case "35" "Пароли со встроенным и завершающим переводом строки" "PASS" "newlines_preserved_and_idempotent" || report_case "35" "Пароли со встроенным и завершающим переводом строки" "FAIL" "newline_mangled"

# 36: Disabled account remains disabled
(
    case_dir="$TMPDIR_ROOT/case_36"
    mkdir -p "$case_dir"
    xml_file="$case_dir/config.xml"
    backup_xml_file="$case_dir/backup.xml"
    LOG="$case_dir/context.log"
    ARGV_LOG="$case_dir/argv.log"
    CALL_COUNT_FILE="$case_dir/calls.cnt"
    STATE_FILE="$case_dir/state.json"
    : > "$LOG"
    : > "$ARGV_LOG"
    echo 0 > "$CALL_COUNT_FILE"
    init_hash=$("$PHP_REAL" -r 'echo password_hash("initial_password", PASSWORD_BCRYPT);')
    make_xml "$xml_file" "$init_hash" "yes"
    cp "$xml_file" "$backup_xml_file"
    reset_fault_env
    export MOCK_XML_FILE="$xml_file" ARGV_LOG CALL_COUNT_FILE MOCK_USER_DISABLED=1 MOCK_STATE_FILE="$STATE_FILE"
    PASSWORD_ROOT=""
    PASSWORD='DisabledAccPass8!'
    . "$PASS_BLOCK"
    . "$SYNC_CONF"
    final_hash=$(get_xml_hash "$xml_file")
    verify_real_bcrypt 'DisabledAccPass8!' "$final_hash" \
        && grep -q '"disabled_present":true' "$STATE_FILE" \
        && grep -q "leaving disabled status unchanged" "$LOG"
) && report_case "36" "Отключённая учётная запись не активируется автоматически" "PASS" "disabled_flag_preserved" || report_case "36" "Отключённая учётная запись не активируется автоматически" "FAIL" "account_auto_enabled"

# 37: Expired account remains expired
(
    case_dir="$TMPDIR_ROOT/case_37"
    mkdir -p "$case_dir"
    xml_file="$case_dir/config.xml"
    backup_xml_file="$case_dir/backup.xml"
    LOG="$case_dir/context.log"
    ARGV_LOG="$case_dir/argv.log"
    CALL_COUNT_FILE="$case_dir/calls.cnt"
    STATE_FILE="$case_dir/state.json"
    : > "$LOG"
    : > "$ARGV_LOG"
    echo 0 > "$CALL_COUNT_FILE"
    init_hash=$("$PHP_REAL" -r 'echo password_hash("initial_password", PASSWORD_BCRYPT);')
    make_xml "$xml_file" "$init_hash" "yes"
    cp "$xml_file" "$backup_xml_file"
    reset_fault_env
    export MOCK_XML_FILE="$xml_file" ARGV_LOG CALL_COUNT_FILE MOCK_USER_EXPIRED=1 MOCK_STATE_FILE="$STATE_FILE"
    PASSWORD_ROOT=""
    PASSWORD='ExpiredAccPass9!'
    . "$PASS_BLOCK"
    . "$SYNC_CONF"
    final_hash=$(get_xml_hash "$xml_file")
    verify_real_bcrypt 'ExpiredAccPass9!' "$final_hash" \
        && grep -q '"expires_present":true' "$STATE_FILE" \
        && grep -q "leaving expiration date unchanged" "$LOG"
) && report_case "37" "Просроченная учётная запись не продлевается автоматически" "PASS" "expires_preserved" || report_case "37" "Просроченная учётная запись не продлевается автоматически" "FAIL" "expiration_cleared"

# 38: Non-interactive hang protection, legacy arg rejection, and pfSense function errors
(
    case_dir="$TMPDIR_ROOT/case_38"
    mkdir -p "$case_dir"
    xml_file="$case_dir/config.xml"
    LOG="$case_dir/context.log"
    ARGV_LOG="$case_dir/argv.log"
    : > "$LOG"
    : > "$ARGV_LOG"
    init_hash=$("$PHP_REAL" -r 'echo password_hash("initial_password", PASSWORD_BCRYPT);')
    make_xml "$xml_file" "$init_hash" "yes"
    reset_fault_env
    export MOCK_XML_FILE="$xml_file" ARGV_LOG

    # a) Legacy second argument rejected immediately without reading stdin
    rc_legacy=0
    out_legacy=$(pfSsh.php playback ChangePassTool admin legacy_arg </dev/null 2>&1) || rc_legacy=$?
    [ "$rc_legacy" -eq 1 ] && echo "$out_legacy" | grep -q "use stdin" || exit 1

    # b) Missing username rejected immediately
    rc_nouser=0
    out_nouser=$(printf 'abc' | pfSsh.php playback ChangePassTool 2>&1) || rc_nouser=$?
    [ "$rc_nouser" -eq 1 ] && echo "$out_nouser" | grep -q "Username argument is required" || exit 1

    # c) Open pipe without input times out cleanly via PFCTX_STDIN_TIMEOUT=1
    rc_timeout=0
    out_timeout=$( (sleep 3 | PFCTX_STDIN_TIMEOUT=1 pfSsh.php playback ChangePassTool admin) 2>&1 ) || rc_timeout=$?
    [ "$rc_timeout" -eq 1 ] && echo "$out_timeout" | grep -q "Timed out waiting for complete password on stdin" || exit 1

    # d) pfSense helper failure (write_config returns false) fails ChangePassTool
    rc_wfail=0
    out_wfail=$(printf 'ValidPass1!' | MOCK_WRITE_CONFIG_FAIL=1 pfSsh.php playback ChangePassTool admin 2>&1) || rc_wfail=$?
    [ "$rc_wfail" -eq 1 ] && echo "$out_wfail" | grep -q "Failed to write configuration"
) && report_case "38" "Отсутствие зависания неинтерактивного вызова и обработка отказов ChangePassTool" "PASS" "legacy_timeout_and_write_fail_handled" || report_case "38" "Отсутствие зависания неинтерактивного вызова и обработка отказов ChangePassTool" "FAIL" "hang_or_error_missed"

# --- New Stage 2 partial-failure and bounded-stdin scenarios (39-54) ---

# 39: ChangePassTool fails before modifying configuration
(
    case_dir="$TMPDIR_ROOT/case_39"
    mkdir -p "$case_dir"
    xml_file="$case_dir/config.xml"
    backup_xml_file="$case_dir/backup.xml"
    LOG="$case_dir/context.log"
    ARGV_LOG="$case_dir/argv.log"
    CALL_COUNT_FILE="$case_dir/calls.cnt"
    PID="$case_dir/net.pid"
    : > "$LOG"
    : > "$ARGV_LOG"
    echo 0 > "$CALL_COUNT_FILE"
    echo "add" > "$PID"
    init_hash=$("$PHP_REAL" -r 'echo password_hash("initial_password", PASSWORD_BCRYPT);')
    make_xml "$xml_file" "$init_hash" "yes"
    cp "$xml_file" "$backup_xml_file"
    sed 's|<hostname>pfsense-test</hostname>|<hostname>net-pending</hostname>|' "$backup_xml_file" > "$backup_xml_file.tmp" && mv "$backup_xml_file.tmp" "$backup_xml_file"
    reset_fault_env
    export MOCK_XML_FILE="$xml_file" ARGV_LOG CALL_COUNT_FILE MOCK_SET_PW_FAIL=1
    PASSWORD_ROOT=""
    PASSWORD='FailBeforeChange39!'
    RC_RELOAD_ALL="NO"
    RC_RELOAD_IFACE="YES"
    PFCTL=""
    . "$PASS_BLOCK"
    . "$SYNC_CONF"
    . "$RELOAD_IFACE"
    tail_rc=0
    ( . "$TAIL_BLOCK" ) || tail_rc=$?
    final_xml_hash=$(get_xml_hash "$xml_file")
    [ "$tail_rc" -eq 1 ] \
        && [ "${PASSWORD_SYNC_FAILED:-}" = "YES" ] \
        && [ "${CONTEXT_ERROR:-}" = "YES" ] \
        && [ "$final_xml_hash" = "$init_hash" ] \
        && [ -f "$PID" ] \
        && ! grep -q '<hostname>net-pending</hostname>' "$xml_file"
) && report_case "39" "ChangePassTool завершился с ошибкой до изменения конфигурации" "PASS" "rc=1_xml_untouched_sync_aborted" || report_case "39" "ChangePassTool завершился с ошибкой до изменения конфигурации" "FAIL" "unexpected_state"

# 40: ChangePassTool modified bcrypt-hash in config.xml, then returned non-zero
(
    case_dir="$TMPDIR_ROOT/case_40"
    mkdir -p "$case_dir"
    xml_file="$case_dir/config.xml"
    backup_xml_file="$case_dir/backup.xml"
    LOG="$case_dir/context.log"
    ARGV_LOG="$case_dir/argv.log"
    CALL_COUNT_FILE="$case_dir/calls.cnt"
    PID="$case_dir/net.pid"
    : > "$LOG"
    : > "$ARGV_LOG"
    echo 0 > "$CALL_COUNT_FILE"
    echo "add" > "$PID"
    init_hash=$("$PHP_REAL" -r 'echo password_hash("initial_password", PASSWORD_BCRYPT);')
    make_xml "$xml_file" "$init_hash" "yes"
    cp "$xml_file" "$backup_xml_file"
    sed 's|<hostname>pfsense-test</hostname>|<hostname>other-change</hostname>|' "$backup_xml_file" > "$backup_xml_file.tmp" && mv "$backup_xml_file.tmp" "$backup_xml_file"
    reset_fault_env
    export MOCK_XML_FILE="$xml_file" ARGV_LOG CALL_COUNT_FILE MOCK_FAIL_AFTER_WRITE=1
    PASSWORD_ROOT=""
    PASSWORD='ChangedThenFail40!'
    RC_RELOAD_ALL="NO"
    RC_RELOAD_IFACE="YES"
    PFCTL=""
    . "$PASS_BLOCK"
    . "$SYNC_CONF"
    . "$RELOAD_IFACE"
    tail_rc=0
    ( . "$TAIL_BLOCK" ) || tail_rc=$?
    final_xml_hash=$(get_xml_hash "$xml_file")
    backup_hash=$(get_xml_hash "$backup_xml_file")
    [ "$tail_rc" -eq 1 ] \
        && [ "${PASSWORD_SYNC_FAILED:-}" = "YES" ] \
        && verify_real_bcrypt 'ChangedThenFail40!' "$final_xml_hash" \
        && [ "$backup_hash" = "$init_hash" ] \
        && [ -f "$backup_xml_file" ] \
        && grep -q "after modifying" "$LOG" \
        && ! grep -q '<hostname>other-change</hostname>' "$xml_file"
) && report_case "40" "ChangePassTool изменил bcrypt-хэш, но вернул ненулевой код" "PASS" "new_hash_not_overwritten_by_stale_backup" || report_case "40" "ChangePassTool изменил bcrypt-хэш, но вернул ненулевой код" "FAIL" "new_hash_reverted_or_missed"

# 41: ChangePassTool partially modified account (local_user_set ran, write_config returned false)
(
    case_dir="$TMPDIR_ROOT/case_41"
    mkdir -p "$case_dir"
    xml_file="$case_dir/config.xml"
    backup_xml_file="$case_dir/backup.xml"
    LOG="$case_dir/context.log"
    ARGV_LOG="$case_dir/argv.log"
    CALL_COUNT_FILE="$case_dir/calls.cnt"
    STATE_FILE="$case_dir/state.json"
    PID="$case_dir/net.pid"
    : > "$LOG"
    : > "$ARGV_LOG"
    echo 0 > "$CALL_COUNT_FILE"
    echo "add" > "$PID"
    init_hash=$("$PHP_REAL" -r 'echo password_hash("initial_password", PASSWORD_BCRYPT);')
    make_xml "$xml_file" "$init_hash" "yes"
    cp "$xml_file" "$backup_xml_file"
    reset_fault_env
    export MOCK_XML_FILE="$xml_file" ARGV_LOG CALL_COUNT_FILE MOCK_WRITE_CONFIG_FAIL=1 MOCK_STATE_FILE="$STATE_FILE"
    PASSWORD_ROOT=""
    PASSWORD='PartialUserSet41!'
    RC_RELOAD_ALL="NO"
    RC_RELOAD_IFACE="YES"
    PFCTL=""
    . "$PASS_BLOCK"
    . "$SYNC_CONF"
    . "$RELOAD_IFACE"
    tail_rc=0
    ( . "$TAIL_BLOCK" ) || tail_rc=$?
    final_xml_hash=$(get_xml_hash "$xml_file")
    [ "$tail_rc" -eq 1 ] \
        && [ "${PASSWORD_SYNC_FAILED:-}" = "YES" ] \
        && [ -f "$STATE_FILE" ] \
        && [ "$final_xml_hash" = "$init_hash" ] \
        && [ -f "$PID" ] \
        && grep -q "Failed to write configuration" "$LOG"
) && report_case "41" "ChangePassTool частично изменил учётную запись" "PASS" "write_fail_safe_abort_rc=1" || report_case "41" "ChangePassTool частично изменил учётную запись" "FAIL" "partial_state_unhandled"

# 42: Unable to read working config.xml after ChangePassTool error
(
    case_dir="$TMPDIR_ROOT/case_42"
    mkdir -p "$case_dir"
    xml_file="$case_dir/config.xml"
    backup_xml_file="$case_dir/backup.xml"
    LOG="$case_dir/context.log"
    ARGV_LOG="$case_dir/argv.log"
    CALL_COUNT_FILE="$case_dir/calls.cnt"
    PID="$case_dir/net.pid"
    : > "$LOG"
    : > "$ARGV_LOG"
    echo 0 > "$CALL_COUNT_FILE"
    echo "add" > "$PID"
    init_hash=$("$PHP_REAL" -r 'echo password_hash("initial_password", PASSWORD_BCRYPT);')
    make_xml "$xml_file" "$init_hash" "yes"
    cp "$xml_file" "$backup_xml_file"
    reset_fault_env
    export MOCK_XML_FILE="$xml_file" ARGV_LOG CALL_COUNT_FILE FAIL_CHANGEPASS=1 MOCK_FAIL_XML_SEL_FILE="$xml_file"
    PASSWORD_ROOT=""
    PASSWORD='UnreadableAfterErr42!'
    RC_RELOAD_ALL="NO"
    RC_RELOAD_IFACE="YES"
    PFCTL=""
    . "$PASS_BLOCK"
    . "$SYNC_CONF"
    . "$RELOAD_IFACE"
    tail_rc=0
    ( . "$TAIL_BLOCK" ) || tail_rc=$?
    [ "$tail_rc" -eq 1 ] \
        && [ "${PASSWORD_SYNC_FAILED:-}" = "YES" ] \
        && [ "${CONTEXT_ERROR:-}" = "YES" ] \
        && [ -f "$backup_xml_file" ] \
        && grep -q "and unable to read" "$LOG"
) && report_case "42" "Невозможно прочитать рабочий config.xml после ошибки ChangePassTool" "PASS" "safe_fail_rc=1_backup_preserved" || report_case "42" "Невозможно прочитать рабочий config.xml после ошибки ChangePassTool" "FAIL" "unreadable_xml_unhandled"

# 43: xml sel fails (non-zero) while outputting a valid bcrypt hash on stdout
(
    case_dir="$TMPDIR_ROOT/case_43"
    mkdir -p "$case_dir"
    xml_file="$case_dir/config.xml"
    backup_xml_file="$case_dir/backup.xml"
    LOG="$case_dir/context.log"
    ARGV_LOG="$case_dir/argv.log"
    CALL_COUNT_FILE="$case_dir/calls.cnt"
    PID="$case_dir/net.pid"
    : > "$LOG"
    : > "$ARGV_LOG"
    echo 0 > "$CALL_COUNT_FILE"
    echo "add" > "$PID"
    init_hash=$("$PHP_REAL" -r 'echo password_hash("initial_password", PASSWORD_BCRYPT);')
    leaked_valid_hash=$("$PHP_REAL" -r 'echo password_hash("other_password", PASSWORD_BCRYPT);')
    make_xml "$xml_file" "$init_hash" "yes"
    cp "$xml_file" "$backup_xml_file"
    reset_fault_env
    export MOCK_XML_FILE="$xml_file" ARGV_LOG CALL_COUNT_FILE \
        MOCK_FAIL_XML_SEL_WITH_HASH_FILE="$backup_xml_file" \
        MOCK_FAIL_XML_SEL_HASH="$leaked_valid_hash"
    PASSWORD_ROOT=""
    PASSWORD='AttemptWithBadXmlSel43!'
    RC_RELOAD_ALL="NO"
    RC_RELOAD_IFACE="NO"
    PFCTL=""
    . "$PASS_BLOCK"
    . "$SYNC_CONF"
    . "$RELOAD_IFACE"
    tail_rc=0
    ( . "$TAIL_BLOCK" ) || tail_rc=$?
    calls=$(get_call_count "$CALL_COUNT_FILE")
    final_xml_hash=$(get_xml_hash "$xml_file")
    [ "$tail_rc" -eq 1 ] \
        && [ "$calls" -eq 0 ] \
        && [ "${CONTEXT_ERROR:-}" = "YES" ] \
        && [ "$final_xml_hash" = "$init_hash" ] \
        && grep -q "xml sel failed reading admin bcrypt-hash" "$LOG" \
        && ! grep -Fq "$leaked_valid_hash" "$LOG" \
        && ! grep -Fq 'AttemptWithBadXmlSel43!' "$LOG"
) && report_case "43" "Ошибка xml sel с одновременным выводом валидного bcrypt-хэша" "PASS" "stdout_discarded_calls=0_rc=1" || report_case "43" "Ошибка xml sel с одновременным выводом валидного bcrypt-хэша" "FAIL" "partial_xml_sel_used"

# 44 & 45 & 46: Sync error with interface changes, no unjustified reload, and exit code 1 + net.pid retained
{
    case_dir="$TMPDIR_ROOT/case_44"
    mkdir -p "$case_dir"
    xml_file="$case_dir/config.xml"
    backup_xml_file="$case_dir/backup.xml"
    LOG="$case_dir/context.log"
    ARGV_LOG="$case_dir/argv.log"
    CALL_COUNT_FILE="$case_dir/calls.cnt"
    RESTART_COUNT_FILE="$case_dir/restart.cnt"
    PFCTL_COUNT_FILE="$case_dir/pfctl.cnt"
    PID="$case_dir/net.pid"
    : > "$LOG"
    : > "$ARGV_LOG"
    echo 0 > "$CALL_COUNT_FILE"
    echo 0 > "$RESTART_COUNT_FILE"
    echo 0 > "$PFCTL_COUNT_FILE"
    echo "add" > "$PID"
    init_hash=$("$PHP_REAL" -r 'echo password_hash("initial_password", PASSWORD_BCRYPT);')
    make_xml "$xml_file" "$init_hash" "yes"
    cp "$xml_file" "$backup_xml_file"
    sed 's|<interfaces[[:space:]]*/>|<interfaces><lan><ipaddr>192.168.55.1</ipaddr></lan></interfaces>|' "$backup_xml_file" > "$backup_xml_file.tmp" && mv "$backup_xml_file.tmp" "$backup_xml_file"
    reset_fault_env
    export MOCK_XML_FILE="$xml_file" ARGV_LOG CALL_COUNT_FILE RESTART_COUNT_FILE PFCTL_COUNT_FILE MOCK_FAIL_XML_ED_FILE="$backup_xml_file"
    PASSWORD_ROOT=""
    PASSWORD='IfaceSyncFail44!'
    RC_RELOAD_ALL="YES"
    RC_RELOAD_IFACE="YES"
    PFCTL="NO"
    . "$PASS_BLOCK"
    . "$SYNC_CONF"
    . "$RELOAD_IFACE"
    tail_rc=0
    ( . "$TAIL_BLOCK" ) || tail_rc=$?
    final_xml_hash=$(get_xml_hash "$xml_file")
    restart_calls=$(get_call_count "$RESTART_COUNT_FILE")
    pfctl_calls=$(get_call_count "$PFCTL_COUNT_FILE")

    if [ "${PASSWORD_SYNC_FAILED:-}" = "YES" ] \
        && verify_real_bcrypt 'IfaceSyncFail44!' "$final_xml_hash" \
        && ! grep -q '192.168.55.1' "$xml_file" \
        && [ -f "$backup_xml_file" ]; then
        report_case "44" "Ошибка синхронизации при наличии изменений интерфейсов" "PASS" "config_xml_not_overwritten"
    else
        report_case "44" "Ошибка синхронизации при наличии изменений интерфейсов" "FAIL" "config_xml_corrupted"
    fi

    if [ "$restart_calls" -eq 0 ] \
        && [ "$pfctl_calls" -eq 0 ] \
        && [ "${RC_RELOAD_IFACE:-}" = "NO" ] \
        && [ "${RC_RELOAD_ALL:-}" = "NO" ] \
        && grep -q "skipping service and interface reload due to unsaved config.xml" "$LOG"; then
        report_case "45" "Отсутствие необоснованного перезапуска служб при несохранённой конфигурации" "PASS" "reload_and_pfctl_skipped"
    else
        report_case "45" "Отсутствие необоснованного перезапуска служб при несохранённой конфигурации" "FAIL" "services_reloaded_unsaved"
    fi

    if [ "$tail_rc" -eq 1 ] \
        && [ -f "$PID" ] \
        && grep -q "FINISH WITH ERRORS" "$LOG" \
        && ! grep -qE '\[ContextOnly\] \[RES:OK\] \[RC:0\] FINISH$' "$LOG"; then
        report_case "46" "Корректный итоговый код завершения при критической ошибке" "PASS" "exit_rc=1_pid_retained_finish_with_errors"
    else
        report_case "46" "Корректный итоговый код завершения при критической ошибке" "FAIL" "bad_exit_rc_or_pid_deleted"
    fi
}

# 47: Retry after partial failure (ChangePassTool modified XML then exited 1, followed by clean retry)
(
    case_dir="$TMPDIR_ROOT/case_47"
    mkdir -p "$case_dir"
    xml_file="$case_dir/config.xml"
    backup_xml_file="$case_dir/backup.xml"
    LOG="$case_dir/context.log"
    ARGV_LOG="$case_dir/argv.log"
    CALL_COUNT_FILE="$case_dir/calls.cnt"
    RESTART_COUNT_FILE="$case_dir/restart.cnt"
    PID="$case_dir/net.pid"
    : > "$LOG"
    : > "$ARGV_LOG"
    echo 0 > "$CALL_COUNT_FILE"
    echo 0 > "$RESTART_COUNT_FILE"
    echo "add" > "$PID"
    init_hash=$("$PHP_REAL" -r 'echo password_hash("initial_password", PASSWORD_BCRYPT);')
    make_xml "$xml_file" "$init_hash" "yes"
    cp "$xml_file" "$backup_xml_file"
    sed 's|<interfaces[[:space:]]*/>|<interfaces><lan><ipaddr>10.20.30.1</ipaddr></lan></interfaces>|' "$backup_xml_file" > "$backup_xml_file.tmp" && mv "$backup_xml_file.tmp" "$backup_xml_file"

    # Run 1: partial failure (writes new hash to config.xml then fails)
    reset_fault_env
    export MOCK_XML_FILE="$xml_file" ARGV_LOG CALL_COUNT_FILE RESTART_COUNT_FILE MOCK_FAIL_AFTER_WRITE=1
    PASSWORD_ROOT=""
    PASSWORD='PartialThenRetry47!'
    RC_RELOAD_ALL="NO"
    RC_RELOAD_IFACE="YES"
    PFCTL=""
    . "$PASS_BLOCK"
    . "$SYNC_CONF"
    . "$RELOAD_IFACE"
    rc1=0
    ( . "$TAIL_BLOCK" ) || rc1=$?
    calls1=$(get_call_count "$CALL_COUNT_FILE")
    restarts1=$(get_call_count "$RESTART_COUNT_FILE")

    # Run 2: retry (fresh backup copied from config.xml, iface change applied again)
    reset_fault_env
    export RESTART_COUNT_FILE="$case_dir/restart.cnt"
    : > "$LOG"
    backup_xml_file="$case_dir/backup_retry.xml"
    cp "$xml_file" "$backup_xml_file"
    sed 's|<interfaces[[:space:]]*/>|<interfaces><lan><ipaddr>10.20.30.1</ipaddr></lan></interfaces>|' "$backup_xml_file" > "$backup_xml_file.tmp" && mv "$backup_xml_file.tmp" "$backup_xml_file"
    RC_RELOAD_ALL="NO"
    RC_RELOAD_IFACE="YES"
    PFCTL=""
    . "$PASS_BLOCK"
    . "$SYNC_CONF"
    . "$RELOAD_IFACE"
    rc2=0
    . "$TAIL_BLOCK" || rc2=$?
    calls2=$(get_call_count "$CALL_COUNT_FILE")
    restarts2=$(get_call_count "$RESTART_COUNT_FILE")
    final_hash=$(get_xml_hash "$xml_file")

    [ "$rc1" -eq 1 ] && [ "$rc2" -eq 0 ] \
        && [ "$calls1" -eq 1 ] && [ "$calls2" -eq 1 ] \
        && [ "$restarts1" -eq 0 ] && [ "$restarts2" -eq 1 ] \
        && [ ! -f "$PID" ] \
        && verify_real_bcrypt 'PartialThenRetry47!' "$final_hash" \
        && grep -q '10.20.30.1' "$xml_file" \
        && grep -q "Admin password unchanged" "$LOG"
) && report_case "47" "Повторный запуск после частичного отказа" "PASS" "recovered_calls=1_restarts=1_pid_cleared" || report_case "47" "Повторный запуск после частичного отказа" "FAIL" "recovery_failed"

# 48-54: Bounded-time and bounded-size stdin tests in ChangePassTool
setup_changepass_case() {
    cdir="$1"
    mkdir -p "$cdir"
    xml_file="$cdir/config.xml"
    LOG="$cdir/context.log"
    ARGV_LOG="$cdir/argv.log"
    : > "$LOG"
    : > "$ARGV_LOG"
    init_hash=$("$PHP_REAL" -r 'echo password_hash("initial_password", PASSWORD_BCRYPT);')
    make_xml "$xml_file" "$init_hash" "yes"
    reset_fault_env
    export MOCK_XML_FILE="$xml_file" ARGV_LOG
}

# 48: stdin open, no data
(
    setup_changepass_case "$TMPDIR_ROOT/case_48"
    rc=0
    out=$( (sleep 1.5 | PFCTX_STDIN_TIMEOUT=0.4 pfSsh.php playback ChangePassTool admin) 2>&1 ) || rc=$?
    final_hash=$(get_xml_hash "$xml_file")
    [ "$rc" -eq 1 ] && [ "$final_hash" = "$init_hash" ] && echo "$out" | grep -q "Timed out waiting for complete password on stdin"
) && report_case "48" "stdin открыт, но данные отсутствуют" "PASS" "timeout_rc=1_xml_unchanged" || report_case "48" "stdin открыт, но данные отсутствуют" "FAIL" "hang_or_wrong_rc"

# 49: stdin sent partial data, not closed
(
    setup_changepass_case "$TMPDIR_ROOT/case_49"
    rc=0
    out=$( ( (printf 'partial_pw'; sleep 1.5) | PFCTX_STDIN_TIMEOUT=0.4 pfSsh.php playback ChangePassTool admin) 2>&1 ) || rc=$?
    final_hash=$(get_xml_hash "$xml_file")
    [ "$rc" -eq 1 ] && [ "$final_hash" = "$init_hash" ] && echo "$out" | grep -q "Timed out waiting for complete password on stdin" && ! echo "$out" | grep -Fq 'partial_pw'
) && report_case "49" "stdin передал часть данных, но не закрыт" "PASS" "incomplete_rejected_rc=1" || report_case "49" "stdin передал часть данных, но не закрыт" "FAIL" "partial_accepted_or_hung"

# 50: stdin trickles data slower than total timeout
(
    setup_changepass_case "$TMPDIR_ROOT/case_50"
    rc=0
    out=$( ( (printf 'a'; sleep 0.3; printf 'b'; sleep 0.3; printf 'c'; sleep 0.3) | PFCTX_STDIN_TIMEOUT=0.5 pfSsh.php playback ChangePassTool admin) 2>&1 ) || rc=$?
    final_hash=$(get_xml_hash "$xml_file")
    [ "$rc" -eq 1 ] && [ "$final_hash" = "$init_hash" ] && echo "$out" | grep -q "Timed out waiting for complete password on stdin"
) && report_case "50" "stdin передаёт данные медленнее допустимого общего таймаута" "PASS" "total_deadline_enforced_rc=1" || report_case "50" "stdin передаёт данные медленнее допустимого общего таймаута" "FAIL" "deadline_not_enforced"

# 51: stdin > 72 bytes
(
    setup_changepass_case "$TMPDIR_ROOT/case_51"
    pw73=$(printf '%73s' '' | tr ' ' 'z')
    rc=0
    out=$(printf '%s' "$pw73" | pfSsh.php playback ChangePassTool admin 2>&1) || rc=$?
    final_hash=$(get_xml_hash "$xml_file")
    [ "$rc" -eq 1 ] && [ "$final_hash" = "$init_hash" ] && echo "$out" | grep -q "exceeds maximum bcrypt length of 72 bytes" && ! echo "$out" | grep -Fq "$pw73"
) && report_case "51" "stdin содержит более 72 байт" "PASS" "rejected_over_72_rc=1" || report_case "51" "stdin содержит более 72 байт" "FAIL" "over_72_accepted"

# 52: stdin contains excessively large input (256 KiB)
(
    setup_changepass_case "$TMPDIR_ROOT/case_52"
    rc=0
    out=$( (dd if=/dev/zero bs=1024 count=256 2>/dev/null | tr '\0' 'A' | pfSsh.php playback ChangePassTool admin) 2>&1 ) || rc=$?
    final_hash=$(get_xml_hash "$xml_file")
    [ "$rc" -eq 1 ] && [ "$final_hash" = "$init_hash" ] && echo "$out" | grep -q "exceeds maximum bcrypt length of 72 bytes"
) && report_case "52" "stdin содержит чрезмерно большой объём данных" "PASS" "bounded_read_rejected_256kb_rc=1" || report_case "52" "stdin содержит чрезмерно большой объём данных" "FAIL" "large_input_not_rejected"

# 53: Valid password delivered in multiple sequential chunks within total timeout
(
    setup_changepass_case "$TMPDIR_ROOT/case_53"
    rc=0
    out=$( ( (printf 'chunk1_'; sleep 0.1; printf 'chunk2_'; sleep 0.1; printf 'chunk3!') | PFCTX_STDIN_TIMEOUT=2 pfSsh.php playback ChangePassTool admin) 2>&1 ) || rc=$?
    final_hash=$(get_xml_hash "$xml_file")
    [ "$rc" -eq 0 ] && verify_real_bcrypt 'chunk1_chunk2_chunk3!' "$final_hash" && ! echo "$out" | grep -Fq 'chunk1_'
) && report_case "53" "Корректный пароль передан несколькими последовательными порциями данных" "PASS" "chunks_reassembled_and_verified" || report_case "53" "Корректный пароль передан несколькими последовательными порциями данных" "FAIL" "chunked_read_failed"

# 54: EOF and empty password handling
(
    setup_changepass_case "$TMPDIR_ROOT/case_54"
    rc_eof=0
    out_eof=$(pfSsh.php playback ChangePassTool admin </dev/null 2>&1) || rc_eof=$?
    rc_empty=0
    out_empty=$(printf '' | pfSsh.php playback ChangePassTool admin 2>&1) || rc_empty=$?
    final_hash=$(get_xml_hash "$xml_file")
    [ "$rc_eof" -eq 1 ] && [ "$rc_empty" -eq 1 ] \
        && [ "$final_hash" = "$init_hash" ] \
        && echo "$out_eof" | grep -q "Password must not be empty" \
        && echo "$out_empty" | grep -q "Password must not be empty"
) && report_case "54" "Проверка обработки EOF и пустого пароля" "PASS" "eof_and_empty_rejected_rc=1" || report_case "54" "Проверка обработки EOF и пустого пароля" "FAIL" "eof_or_empty_failed"

# 55: D-10 write_config()=-1 failure AND Priority 1 revision/password metadata sync (empty username, XML entities, hasync/new_password without argv leak)
(
    # (a) D-10: write_config() returning -1 (stock pfSense failure code) MUST fail ChangePassTool with rc=1
    setup_changepass_case "$TMPDIR_ROOT/case_55a"
    cat > "$INC_DIR/config_neg1.inc" <<'PEOF'
<?php
$g = [];
function config_del_path($path) {}
function write_config($desc) { return -1; }
PEOF
    cp "$INC_DIR/config.inc" "$INC_DIR/config.inc.bak55"
    cp "$INC_DIR/config_neg1.inc" "$INC_DIR/config.inc"
    rc_neg1=0
    out_neg1=$(printf '%s' 'NegOneWriteFail55!' | pfSsh.php playback ChangePassTool admin 2>&1) || rc_neg1=$?
    mv "$INC_DIR/config.inc.bak55" "$INC_DIR/config.inc"
    rm -f "$INC_DIR/config_neg1.inc"
    [ "$rc_neg1" -eq 1 ] && echo "$out_neg1" | grep -q "Failed to write configuration" || exit 1

    # (b) Priority 1 + D-11: _ctx_sync_revision & _ctx_sync_pw_side_effects handle empty <username/>, XML entities (& < > '), and hasync/new_password without argv leak
    case_dir="$TMPDIR_ROOT/case_55b"
    mkdir -p "$case_dir"
    xml_file="$case_dir/config.xml"
    backup_xml_file="$case_dir/backup.xml"
    LOG="$case_dir/context.log"
    ARGV_LOG="$case_dir/argv.log"
    : > "$LOG"
    : > "$ARGV_LOG"
    post_xml="$case_dir/post.xml"
    cat > "$post_xml" <<'XEOF'
<?xml version="1.0"?>
<pfsense>
  <system><user><name>admin</name><bcrypt-hash>$2y$10$aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa</bcrypt-hash></user></system>
  <interfaces/>
  <revision>
    <time>1764240000</time>
    <description><![CDATA[(system): password changed for user 'admin' & <console>]]></description>
    <username/>
  </revision>
  <hasync><new_password>HaSecret&amp;&lt;55&gt;!</new_password></hasync>
</pfsense>
XEOF
    cat > "$backup_xml_file" <<'XEOF'
<?xml version="1.0"?>
<pfsense>
  <system><user><name>admin</name><bcrypt-hash>$2y$10$aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa</bcrypt-hash><password>legacy</password></user></system>
  <interfaces/>
  <revision>
    <time>1000</time>
    <description>old</description>
    <username>olduser</username>
  </revision>
</pfsense>
XEOF
    export ARGV_LOG
    (
        eval "$(sed -n '/^_ctx_xml_read_text()/,/^}/p' "$CONTEXT_ONLY")"
        eval "$(sed -n '/^_ctx_sync_revision()/,/^}/p' "$CONTEXT_ONLY")"
        eval "$(sed -n '/^_ctx_sync_pw_side_effects()/,/^}/p' "$CONTEXT_ONLY")"
        _ctx_sync_revision "$post_xml" "$backup_xml_file" && _ctx_sync_pw_side_effects "$post_xml" "$backup_xml_file"
    ) || exit 1
    desc_out=$(MOCK_REAL_XML=1 xml sel -T -t -v "/pfsense/revision/description" -o "X" "$backup_xml_file")
    user_out=$(MOCK_REAL_XML=1 xml sel -T -t -v "/pfsense/revision/username" -o "X" "$backup_xml_file")
    hy_out=$(MOCK_REAL_XML=1 xml sel -T -t -v "/pfsense/hasync/new_password" -o "X" "$backup_xml_file")
    leg_cnt=$(MOCK_REAL_XML=1 xml sel -t -v "count(/pfsense/system/user[name='admin']/password)" "$backup_xml_file")
    [ "${desc_out%X}" = "(system): password changed for user 'admin' & <console>" ] \
        && [ "${user_out%X}" = "" ] \
        && [ "${hy_out%X}" = "HaSecret&<55>!" ] \
        && [ "$leg_cnt" = "0" ] \
        && ! grep -Fq "HaSecret" "$ARGV_LOG"
) && report_case "55" "D-10 (write_config=-1) и Priority 1 (sync revision с пустым username, &/<>/CDATA и hasync без утечки в argv)" "PASS" "neg1_and_revision_sync_ok" || report_case "55" "D-10 (write_config=-1) и Priority 1 (sync revision с пустым username, &/<>/CDATA и hasync без утечки в argv)" "FAIL" "d10_or_revision_sync_failed"

# 56: D-11: PASSWORD/PASSWORD_ROOT must be unexported immediately after sourcing context.sh (invisible in child env)
(
    case_dir="$TMPDIR_ROOT/case_56"
    mkdir -p "$case_dir/mnt" "$case_dir/bak" "$case_dir/bin" "$case_dir/events"
    xml_file="$case_dir/config.xml"
    LOG="$case_dir/context.log"
    ENV_DUMP="$case_dir/child.env"
    : > "$LOG"
    init_hash=$("$PHP_REAL" -r 'echo password_hash("EnvSecret56!", PASSWORD_BCRYPT);')
    make_xml "$xml_file" "$init_hash" "yes"
    cat > "$case_dir/mnt/context.sh" <<'EOF'
SET_HOSTNAME="env-check-56"
PASSWORD="EnvSecret56!"
PASSWORD_ROOT="EnvSecret56!"
EOF
    cat > "$case_dir/bin/mount" <<EOF
#!/bin/sh
echo "/dev/cd0 on $case_dir/mnt (cd9660, read-only)"
exit 0
EOF
    cat > "$case_dir/bin/umount" <<'EOF'
#!/bin/sh
exit 0
EOF
    cat > "$case_dir/bin/ifconfig" <<'EOF'
#!/bin/sh
if [ "${1:-}" = "-l" ]; then echo "lo0"; exit 0; fi
exit 0
EOF
    cat > "$case_dir/bin/netstat" <<'EOF'
#!/bin/sh
echo "Internet:"
exit 0
EOF
    cat > "$case_dir/bin/uname" <<'EOF'
#!/bin/sh
if [ "${1:-}" = "-n" ]; then echo "old-host"; else /bin/uname "$@"; fi
EOF
    cat > "$case_dir/bin/hostname" <<EOF
#!/bin/sh
env > "$ENV_DUMP"
exit 0
EOF
    cat > "$case_dir/bin/pfctl" <<'EOF'
#!/bin/sh
if [ "${1:-}" = "-s" ]; then echo "Status: Disabled"; fi
exit 0
EOF
    ln -s "$REAL_XMLSTARLET" "$case_dir/bin/xml"
    ln -s "$PHP_REAL" "$case_dir/bin/php"
    chmod +x "$case_dir/bin/"*
    sed \
        -e "s|^PATH=.*|PATH=$case_dir/bin:/usr/sbin:/usr/bin:/sbin:/bin|" \
        -e "s|^CONTEXT_MOUNT=.*|CONTEXT_MOUNT=\"$case_dir/mnt\"|" \
        -e "s|^PID=.*|PID=\"$case_dir/net.pid\"|" \
        -e "s|^xml_file=.*|xml_file=\"$xml_file\"|" \
        -e "s|/cf/conf/backup/config.xml.|$case_dir/bak/config.xml.|g" \
        -e "s|\. /etc/context.d/modules/|. $PFCTX_MODULES_DIR/|g" \
        "$CONTEXT_ONLY" > "$case_dir/ContextOnly"
    chmod +x "$case_dir/ContextOnly"
    env -i PATH="/usr/sbin:/usr/bin:/sbin:/bin" HOME="$case_dir" TMPDIR="$case_dir" \
        PFCTX_LOG="$LOG" PFCTX_RUN_LOCK="$case_dir/run.lock" PFCTX_EVENT_DIR="$case_dir/events" \
        PFCTX_CONFIG_LOCK="$case_dir/cfg.lock" PFCTX_CONFIG_CACHE="$case_dir/cfg.cache" \
        PFCTX_FIRSTBOOT_FLAG="$case_dir/firstboot" PFCTX_LOGLEVEL_FILE="$case_dir/loglevel" PFCTX_PF_PID_FILE="$case_dir/pf.pid" \
        PFCTX_RESOLV_CONF="$case_dir/resolv.conf" PFCTX_DNS_PENDING_FILE="$case_dir/dns.pending" \
        PFCTX_APPLY_PENDING_FILE="$case_dir/apply.pending" \
        PFCTX_MODULES_DIR="$PFCTX_MODULES_DIR" \
        sh "$case_dir/ContextOnly" >/dev/null 2>&1 || exit 1
    [ -s "$ENV_DUMP" ] \
        && ! grep -Eq '^(PASSWORD|PASSWORD_ROOT|_pfctx_pw|_pfctx_pw_root)=' "$ENV_DUMP" \
        && ! grep -Fq 'EnvSecret56!' "$ENV_DUMP" \
        && ! grep -Fq 'EnvSecret56!' "$LOG"
) && report_case "56" "D-11: PASSWORD/PASSWORD_ROOT не экспортируются в окружение дочерних процессов" "PASS" "no_secret_in_child_env" || report_case "56" "D-11: PASSWORD/PASSWORD_ROOT не экспортируются в окружение дочерних процессов" "FAIL" "secret_leaked_to_child_env"

echo "SUMMARY: PASS=$PASS_COUNT FAIL=$FAIL_COUNT SKIP=$SKIP_COUNT"
[ "$FAIL_COUNT" -eq 0 ]
