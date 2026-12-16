#!/bin/sh
# Stage 6.0 (0.4.14): Native pfSense rc.d boot service (/usr/local/etc/rc.d/pfcontext.sh),
# once-per-boot atomic guard, ResizeZfs -> ContextOnly boot ordering, removal of rc.initial
# and uptime/cron @reboot 180s hacks, first-boot marker persistence, queue-runner.sh SIGTERM/SIGINT
# handling, and INSTALL upgrade contract (16 cases).
set -u

SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
# shellcheck source=tests/lib_common.sh
. "$SCRIPT_DIR/lib_common.sh"
REPO_DIR=$(CDPATH= cd -- "$SCRIPT_DIR/.." && pwd)
SRC_DIR="${PFCTX_SRC_DIR:-$REPO_DIR}"

CONTEXT_ONLY="$SRC_DIR/etc/context.d/ContextOnly"
QUEUE_RUNNER="$SRC_DIR/etc/context.d/modules/queue-runner.sh"
RC_SERVICE="$SRC_DIR/usr/local/etc/rc.d/pfcontext.sh"
CRON_FILE="$SRC_DIR/etc/cron.d/context"
DEVD_CONF="$SRC_DIR/etc/devd/context.conf"
INSTALL_DOC="$SRC_DIR/INSTALL.md"
CHANGEPASS="$SRC_DIR/etc/phpshellsessions/ChangePassTool"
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

for req in "$CONTEXT_ONLY" "$QUEUE_RUNNER" "$CHANGEPASS" "$FIXTURE_XML"; do
    if [ ! -f "$req" ]; then
        report_case "0" "Проверка файлов проекта ($req)" "FAIL" "missing_required_file"
        echo "SUMMARY: PASS=$PASS_COUNT FAIL=$FAIL_COUNT SKIP=$SKIP_COUNT"
        exit 1
    fi
done

TMPDIR_ROOT=$(umask 077 && mktemp -d "${TMPDIR:-/tmp}/pfctx_boot.XXXXXX")
trap 'rm -rf "$TMPDIR_ROOT"' EXIT

MOCK_BIN="$TMPDIR_ROOT/bin"
INC_DIR="$TMPDIR_ROOT/inc"
mkdir -p "$MOCK_BIN" "$INC_DIR"

REAL_MV=$(command -v mv)
REAL_SED=$(command -v sed)
REAL_DATE=$(command -v date)
REAL_UNAME=$(command -v uname)

cat > "$INC_DIR/config.inc" <<'EOF'
<?php
$g = [];
function config_del_path($path) {}
function write_config($desc) { return ['written' => true]; }
EOF
cat > "$INC_DIR/auth.inc" <<'EOF'
<?php
function index_users() { return []; }
function getUserEntry($username) { return ['item' => null]; }
function local_user_set_password(&$user_item_config, $password) { return true; }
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

# Synchronization barrier for t14/t15 (SIGTERM/SIGINT while queue-runner.sh holds PFCTX_RUN_LOCK):
# pfctx_log always invokes date(1) inside the lock-held window (unlike sed, which the fast-path skips).
cat > "$MOCK_BIN/date" <<EOF
#!/bin/sh
if [ -n "\${MOCK_QR_SIG_HOOK:-}" ] && [ -n "\${PFCTX_RUN_LOCK:-}" ]; then
    if ! "$T_LOCK_BIN" $T_LOCK_NB "\$PFCTX_RUN_LOCK" true 2>/dev/null; then
        if [ -n "\${MOCK_QR_READY_FILE:-}" ] && mkdir "\${MOCK_QR_READY_FILE}.once" 2>/dev/null; then
            : > "\$MOCK_QR_READY_FILE"
            _sq_i=0
            while [ ! -e "\${MOCK_QR_GO_FILE:-/nonexistent}" ] && [ "\$_sq_i" -lt 200 ]; do
                sleep 0.05
                _sq_i=\$((_sq_i + 1))
            done
        fi
    fi
fi
exec "$REAL_DATE" "\$@"
EOF

cat > "$MOCK_BIN/mv" <<EOF
#!/bin/sh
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
if [ "${MOCK_FAIL_MOUNT:-0}" = "1" ]; then
    exit 1
fi
if [ -n "${MOCK_MNT_DIR:-}" ]; then
    mkdir -p "$MOCK_MNT_DIR"
    if [ -n "${MOCK_MNT_STATE:-}" ]; then
        : > "$MOCK_MNT_STATE"
    fi
fi
exit 0
EOF

cat > "$MOCK_BIN/umount" <<'EOF'
#!/bin/sh
if [ -n "${MOCK_MNT_STATE:-}" ]; then
    rm -f "$MOCK_MNT_STATE"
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
if [ "${1:-}" = "-l" ]; then
    echo ""
fi
exit 0
EOF

cat > "$MOCK_BIN/netstat" <<'EOF'
#!/bin/sh
echo "Routing tables"
echo "Internet:"
echo "Destination        Gateway            Netif"
[ -f "${MOCK_ROUTES_FILE:-}" ] && cat "$MOCK_ROUTES_FILE"
exit 0
EOF

cat > "$MOCK_BIN/route" <<'EOF'
#!/bin/sh
exit 0
EOF

cat > "$MOCK_BIN/pfSsh.php" <<EOF
#!/bin/sh
if [ "\${1:-}" = "playback" ] && [ "\${2:-}" = "restartallwan" ]; then
    [ -n "\${RESTART_COUNT_FILE:-}" ] && echo 1 >> "\$RESTART_COUNT_FILE"
    exit 0
fi
"$PHP_REAL" -d "include_path=$INC_DIR" "$INC_DIR/pfSsh_runner.php" "\$@"
EOF

cat > "$MOCK_BIN/rc.reload_all" <<'EOF'
#!/bin/sh
[ -n "${RELOAD_ALL_COUNT_FILE:-}" ] && echo 1 >> "$RELOAD_ALL_COUNT_FILE"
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
export PATH="$MOCK_BIN:$PATH"

xsel() { "$REAL_XMLSTARLET" sel -t -v "$1" "$2"; }
count_lines() { if [ -f "$1" ]; then wc -l < "$1" | awk '{print $1}'; else echo 0; fi; }
run_lock_free() { t_lock_try "$PFCTX_RUN_LOCK"; }
boot_lock_free() { t_lock_try "$PFCTX_BOOT_LOCK"; }
cur_hostname() { cat "$MOCK_HOSTNAME_FILE" 2>/dev/null; }

state_field() {
    [ -r "$1" ] || return 0
    "$REAL_SED" -n "s/^${2}=//p" "$1" 2>/dev/null | head -n 1
}

wait_for_boot_done() {
    _wb_i=0
    while [ "$_wb_i" -lt 200 ]; do
        if [ -f "$PFCTX_BOOT_STATE" ]; then
            _wb_st=$(state_field "$PFCTX_BOOT_STATE" "state")
            case "$_wb_st" in
                COMPLETED|PARTIAL|DEFERRED|FAILED) return 0 ;;
            esac
        fi
        sleep 0.05
        _wb_i=$((_wb_i + 1))
    done
    return 1
}

build_xml() {
    h=$("$PHP_REAL" -r 'echo password_hash("initial_password", PASSWORD_BCRYPT);')
    "$REAL_SED" "s|__BCRYPT_HASH__|$h|" "$FIXTURE_XML" | awk '/<\/pfsense>/{print "  <revision><time>1000</time><description>old</description><username>init</username></revision>"} {print}' > "$1"
}

reset_env() {
    for v in MOCK_RESIZE_FAIL MOCK_RESIZE_HOLD_FILE MOCK_RESIZE_RUNNING_FILE \
             MOCK_CTX_FORCE_EXIT MOCK_HOSTNAME_HOOK MOCK_QR_SIG_HOOK \
             MOCK_QR_READY_FILE MOCK_QR_GO_FILE MOCK_FAIL_MOUNT \
             PFCTX_BOOT_ID PFCTX_EVENT_TYPE PFCTX_MAX_RERUNS PFCTX_RERUN_COUNT \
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
    mkdir -p "$d/backup" "$d/tmp" "$d/mnt" "$d/modules" "$d/net" "$d/varrun/pfcontext.events"
    reset_env
    xml_file="$d/config.xml"
    LOG="$d/ctx.log"
    PID="$d/net.pid"
    build_xml "$xml_file"
    : > "$LOG"
    printf 'old-host\n' > "$d/net/hostname"
    printf 'default\t10.0.0.1\twan\n' > "$d/net/routes"
    printf 'nameserver 1.1.1.1\n' > "$d/resolv.conf"

    export TMPDIR="$d/tmp"
    export PFCTX_CONFIG_LOCK="$d/config.lock"
    export PFCTX_CONFIG_CACHE="$d/config.cache"
    export PFCTX_RUN_LOCK="$d/varrun/pfcontext.lock"
    export PFCTX_EVENT_DIR="$d/varrun/pfcontext.events"
    export PFCTX_BOOT_LOCK="$d/varrun/pfcontext.boot.lock"
    export PFCTX_BOOT_STATE="$d/varrun/pfcontext.boot.state"
    export PFCTX_BOOT_LOCK_TIMEOUT=5
    export PFCTX_FIRSTBOOT_FLAG="$d/firstboot"
    export PFCTX_LOGLEVEL_FILE="$d/loglevel"
    export PFCTX_PF_PID_FILE="$d/varrun/pfctlcontext.pid"
    export PFCTX_LOCK_TIMEOUT=5
    export PFCTX_MODULES_DIR="$d/modules"
    export PFCTX_RESIZE_BIN="$d/ResizeZfs"
    export PFCTX_CONTEXT_BIN="$d/ContextOnly"
    export PFCTX_LOG="$LOG"
    export PFCTX_BOOT_ID="boot-uuid-1"

    export MOCK_XML_FILE="$xml_file"
    export MOCK_NET_DIR="$d/net"
    export MOCK_HOSTNAME_FILE="$d/net/hostname"
    export MOCK_ROUTES_FILE="$d/net/routes"
    export MOCK_MNT_DIR="$d/mnt"
    export MOCK_MNT_STATE="$d/mnt.mounted"
    export MOCK_PFCTL_STATE_FILE="$d/pfctl.state"
    echo "Enabled" > "$MOCK_PFCTL_STATE_FILE"

    export RESIZE_COUNT_FILE="$d/resize.cnt"
    export CTX_RUN_COUNT_FILE="$d/ctx.cnt"
    export SEQ_LOG="$d/seq.log"
    export CTX_EVENTS_LOG="$d/ctx.events"
    export HOSTNAME_LOG="$d/hostname.log"
    export RESTART_COUNT_FILE="$d/restart.cnt"
    export RELOAD_ALL_COUNT_FILE="$d/reload_all.cnt"
    : > "$RESIZE_COUNT_FILE"; : > "$CTX_RUN_COUNT_FILE"; : > "$SEQ_LOG"; : > "$CTX_EVENTS_LOG"
    : > "$HOSTNAME_LOG"; : > "$RESTART_COUNT_FILE"; : > "$RELOAD_ALL_COUNT_FILE"

    for m in "$SRC_DIR/etc/context.d/modules/"*.sh; do
        [ -f "$m" ] || continue
        mb=$(basename "$m")
        "$REAL_SED" \
            -e "s|/etc/context.d/modules/|$d/modules/|g" \
            -e "s|/etc/context.d/ContextOnly|$d/ContextOnly|g" \
            -e "s|/var/run/pfcontext.lock|$d/varrun/pfcontext.lock|g" \
            -e "s|/var/run/pfcontext.events|$d/varrun/pfcontext.events|g" \
            -e "s|/var/run/pfctlcontext.pid|$d/varrun/pfctlcontext.pid|g" \
            -e "s|/etc/rc.reload_all|$MOCK_BIN/rc.reload_all|g" \
            -e "s|/var/log/context.log|$d/ctx.log|g" \
            -e "s|/etc/resolv.conf|$d/resolv.conf|g" \
            -e "s|^PATH=.*|PATH=$MOCK_BIN:$T_SYS_PATH|" \
            "$m" > "$d/modules/$mb"
        chmod +x "$d/modules/$mb"
    done
    [ -f "$SRC_DIR/etc/context.d/VERSION" ] && cp "$SRC_DIR/etc/context.d/VERSION" "$d/VERSION"

    "$REAL_SED" \
        -e "s|/cf/conf/config.xml|$d/config.xml|g" \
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

    cat > "$d/ResizeZfs" <<EOF
#!/bin/sh
echo "RESIZE_START" >> "$SEQ_LOG"
echo 1 >> "$RESIZE_COUNT_FILE"
if [ -n "\${MOCK_RESIZE_RUNNING_FILE:-}" ]; then
    : > "\$MOCK_RESIZE_RUNNING_FILE"
fi
if [ -n "\${MOCK_RESIZE_HOLD_FILE:-}" ]; then
    _rhi=0
    while [ ! -e "\$MOCK_RESIZE_HOLD_FILE" ] && [ "\$_rhi" -lt 200 ]; do
        sleep 0.05
        _rhi=\$((_rhi + 1))
    done
fi
if [ "\${MOCK_RESIZE_FAIL:-0}" = "1" ]; then
    echo "RESIZE_END_FAIL" >> "$SEQ_LOG"
    exit 1
fi
echo "RESIZE_END" >> "$SEQ_LOG"
exit 0
EOF

    cat > "$d/ContextOnly" <<EOF
#!/bin/sh
echo "CTX_START" >> "$SEQ_LOG"
echo "\${PFCTX_EVENT_TYPE:-unset}" >> "$CTX_EVENTS_LOG"
echo 1 >> "$CTX_RUN_COUNT_FILE"
if [ -n "\${MOCK_CTX_FORCE_EXIT:-}" ]; then
    echo "CTX_END_FORCED" >> "$SEQ_LOG"
    exit "\$MOCK_CTX_FORCE_EXIT"
fi
_cr=0
sh "$d/ContextOnly.real" "\$@" || _cr=\$?
echo "CTX_END" >> "$SEQ_LOG"
exit "\$_cr"
EOF
    chmod +x "$d/ContextOnly" "$d/ContextOnly.real" "$d/ResizeZfs"

    if [ -f "$RC_SERVICE" ]; then
        "$REAL_SED" \
            -e "s|^PATH=.*|PATH=$MOCK_BIN:$T_SYS_PATH|" \
            "$RC_SERVICE" > "$d/pfcontext.sh"
        chmod +x "$d/pfcontext.sh"
    fi
}

run_service() {
    [ -x "$d/pfcontext.sh" ] || return 127
    sh "$d/pfcontext.sh" "$@"
}

# ---------------------------------------------------------------- 1
# Structural contract: no rc.initial, no uptime/cron @reboot 180s, rc.d service & INSTALL present
t01() {
    [ ! -e "$SRC_DIR/etc/rc.initial" ] || return 1
    [ -f "$RC_SERVICE" ] && [ -x "$RC_SERVICE" ] || return 1
    ! grep -v '^[[:space:]]*#' "$RC_SERVICE" | grep -qE 'uptime|kern\.boottime' || return 1
    [ -f "$CRON_FILE" ] || return 1
    ! grep -q '@reboot' "$CRON_FILE" || return 1
    ! grep -q 'sleep 180' "$CRON_FILE" || return 1
    grep -q 'pfctl_off' "$CRON_FILE" && grep -q 'queue-runner.sh' "$CRON_FILE" || return 1
    [ -f "$DEVD_CONF" ] || return 1
    grep -q 'PFCTX_EVENT_TYPE=cdrom' "$DEVD_CONF" \
        && grep -q 'ResizeZfs' "$DEVD_CONF" \
        && grep -q 'PFCTX_EVENT_TYPE=ifattach' "$DEVD_CONF" \
        && grep -q 'PFCTX_EVENT_TYPE=ifdetach' "$DEVD_CONF" || return 1
    [ -f "$INSTALL_DOC" ] || return 1
    grep -q 'pfcontext.sh' "$INSTALL_DOC"
}

# ---------------------------------------------------------------- 2
# Normal boot: non-blocking start, ResizeZfs strictly before ContextOnly, no daemon left running
t02() {
    setup_sandbox t02
    cat > "$d/mnt/context.sh" <<'EOF'
SET_HOSTNAME="boot-ok-02"
EOF
    export MOCK_RESIZE_RUNNING_FILE="$d/resize.running"
    export MOCK_RESIZE_HOLD_FILE="$d/resize.go"
    run_service start || return 1
    # Non-blocking proof: start returned 0 while ResizeZfs has not even been released yet
    wait_for_file "$d/resize.running" || { : > "$d/resize.go"; return 1; }
    [ "$(count_lines "$CTX_RUN_COUNT_FILE")" -eq 0 ] || { : > "$d/resize.go"; return 1; }
    : > "$d/resize.go"
    wait_for_boot_done || return 1
    wpid=$(state_field "$PFCTX_BOOT_STATE" "worker_pid")
    dispatched_wpid=$("$REAL_SED" -n 's/.*Dispatched one-shot boot worker (worker_pid=\([0-9]*\),.*/\1/p' "$LOG" | head -n 1)
    [ -n "$wpid" ] && [ "$wpid" = "$dispatched_wpid" ] && wait_for_pid_exit "$wpid" || return 1
    seq_joined=$(tr '\n' ',' < "$SEQ_LOG")
    [ "$seq_joined" = "RESIZE_START,RESIZE_END,CTX_START,CTX_END," ] \
        && [ "$(state_field "$PFCTX_BOOT_STATE" "state")" = "COMPLETED" ] \
        && [ "$(state_field "$PFCTX_BOOT_STATE" "resize_rc")" = "0" ] \
        && [ "$(state_field "$PFCTX_BOOT_STATE" "context_rc")" = "0" ] \
        && grep -qx 'boot' "$CTX_EVENTS_LOG" \
        && [ "$(cur_hostname)" = "boot-ok-02" ] \
        && [ "$(xsel '//system/hostname' "$xml_file")" = "boot-ok-02" ] \
        && [ -f "$PFCTX_FIRSTBOOT_FLAG" ] \
        && run_service status >/dev/null \
        && boot_lock_free && run_lock_free
}

# ---------------------------------------------------------------- 3
# Repeated calls in same boot run ResizeZfs + ContextOnly strictly once
t03() {
    setup_sandbox t03
    cat > "$d/mnt/context.sh" <<'EOF'
SET_HOSTNAME="boot-once-03"
EOF
    run_service start || return 1
    wait_for_boot_done || return 1
    run_service start || return 1
    run_service onestart || return 1
    run_service faststart || return 1
    run_service "" || return 1
    run_service stop || return 1
    run_service start || return 1
    run_service restart || return 1
    [ "$(count_lines "$RESIZE_COUNT_FILE")" -eq 1 ] \
        && [ "$(count_lines "$CTX_RUN_COUNT_FILE")" -eq 1 ] \
        && [ -f "$PFCTX_BOOT_STATE" ] \
        && [ "$(state_field "$PFCTX_BOOT_STATE" "state")" = "COMPLETED" ]
}

# ---------------------------------------------------------------- 4
# Concurrent invocations (5x parallel start) serialize cleanly and execute once
t04() {
    setup_sandbox t04
    cat > "$d/mnt/context.sh" <<'EOF'
SET_HOSTNAME="boot-conc-04"
EOF
    pids=""
    for i in 1 2 3 4 5; do
        ( run_service start; echo $? > "$d/s$i.rc" ) &
        pids="$pids $!"
    done
    for p in $pids; do wait "$p" || return 1; done
    for i in 1 2 3 4 5; do
        [ "$(cat "$d/s$i.rc")" -eq 0 ] || return 1
    done
    wait_for_boot_done || return 1
    wpid=$(state_field "$PFCTX_BOOT_STATE" "worker_pid")
    dispatched_wpid=$("$REAL_SED" -n 's/.*Dispatched one-shot boot worker (worker_pid=\([0-9]*\),.*/\1/p' "$LOG" | head -n 1)
    [ -n "$wpid" ] && [ "$wpid" = "$dispatched_wpid" ] && wait_for_pid_exit "$wpid" || return 1
    [ "$(count_lines "$RESIZE_COUNT_FILE")" -eq 1 ] \
        && [ "$(count_lines "$CTX_RUN_COUNT_FILE")" -eq 1 ] \
        && [ "$(cur_hostname)" = "boot-conc-04" ] \
        && boot_lock_free && run_lock_free
}

# ---------------------------------------------------------------- 5
# ResizeZfs failure does NOT block ContextOnly; boot state = PARTIAL, status=0
t05() {
    setup_sandbox t05
    cat > "$d/mnt/context.sh" <<'EOF'
SET_HOSTNAME="resize-fail-05"
EOF
    export MOCK_RESIZE_FAIL=1
    run_service start || return 1
    wait_for_boot_done || return 1
    [ "$(count_lines "$RESIZE_COUNT_FILE")" -eq 1 ] \
        && [ "$(count_lines "$CTX_RUN_COUNT_FILE")" -eq 1 ] \
        && [ "$(state_field "$PFCTX_BOOT_STATE" "state")" = "PARTIAL" ] \
        && [ "$(state_field "$PFCTX_BOOT_STATE" "resize_rc")" = "1" ] \
        && [ "$(state_field "$PFCTX_BOOT_STATE" "context_rc")" = "0" ] \
        && [ "$(cur_hostname)" = "resize-fail-05" ] \
        && [ -f "$PFCTX_FIRSTBOOT_FLAG" ] \
        && run_service status >/dev/null || return 1
    unset MOCK_RESIZE_FAIL
    run_service start || return 1
    [ "$(count_lines "$RESIZE_COUNT_FILE")" -eq 1 ] && [ "$(count_lines "$CTX_RUN_COUNT_FILE")" -eq 1 ]
}

# ---------------------------------------------------------------- 6
# Transient ContextOnly failure at boot + automatic queue-runner.sh recovery + delayed firstboot creation
t06() {
    setup_sandbox t06
    rm -f "$d/mnt/context.sh"
    export PFCTX_NOW_EPOCH=1000
    export PFCTX_RETRY_BASE_DELAY=60
    run_service start || return 1
    wait_for_boot_done || return 1
    [ "$(state_field "$PFCTX_BOOT_STATE" "state")" = "FAILED" ] \
        && [ "$(state_field "$PFCTX_BOOT_STATE" "context_rc")" = "1" ] \
        && [ ! -e "$PFCTX_FIRSTBOOT_FLAG" ] \
        && [ "$(ev_count -name 'retry.*')" -eq 1 ] || return 1
    st_rc=0; run_service status >/dev/null || st_rc=$?
    [ "$st_rc" -eq 1 ] || return 1
    # Repeated service start in same boot must NOT re-run ResizeZfs/ContextOnly
    run_service start || return 1
    [ "$(count_lines "$RESIZE_COUNT_FILE")" -eq 1 ] && [ "$(count_lines "$CTX_RUN_COUNT_FILE")" -eq 1 ] || return 1

    # Now context.sh appears and queue-runner fires after backoff
    cat > "$d/mnt/context.sh" <<'EOF'
SET_HOSTNAME="boot-recovered-06"
EOF
    export PFCTX_NOW_EPOCH=1100
    sh "$d/modules/queue-runner.sh" || return 1
    [ "$(count_lines "$CTX_RUN_COUNT_FILE")" -eq 2 ] \
        && [ "$(cur_hostname)" = "boot-recovered-06" ] \
        && [ "$(xsel '//system/hostname' "$xml_file")" = "boot-recovered-06" ] \
        && [ "$(ev_count -name 'ev.*' -o -name 'inflight.*' -o -name 'retry.*')" -eq 0 ] \
        && [ -f "$PFCTX_FIRSTBOOT_FLAG" ]
}

# ---------------------------------------------------------------- 7
# Pre-lock / crash ContextOnly failure at boot schedules bounded retry without infinite loop
t07() {
    setup_sandbox t07
    export PFCTX_NOW_EPOCH=2000
    export PFCTX_MAX_RETRIES=2
    export PFCTX_RETRY_BASE_DELAY=30
    export MOCK_CTX_FORCE_EXIT=1
    run_service start || return 1
    wait_for_boot_done || return 1
    [ "$(state_field "$PFCTX_BOOT_STATE" "state")" = "FAILED" ] \
        && [ "$(ev_count -name 'retry.*')" -eq 1 ] \
        && [ "$(ev_count -name 'failed.*')" -eq 0 ] || return 1
    rf=$(find "$PFCTX_EVENT_DIR" -maxdepth 1 -name 'retry.*' | head -n 1)
    [ "$(state_field "$rf" "attempts")" = "1" ] || return 1
    # Second attempt (via real ContextOnly failing mount) hits PFCTX_MAX_RETRIES=2 -> promoted to failed.*, 0 further runs
    unset MOCK_CTX_FORCE_EXIT
    export MOCK_FAIL_MOUNT=1
    export PFCTX_NOW_EPOCH=2100
    rc2=0; sh "$d/modules/queue-runner.sh" || rc2=$?
    # The second attempt must fail on the mount it is about, not earlier (a snapshot stop would also be promoted).
    [ "$rc2" -ne 0 ] && grep -q 'reason=cdrom_mount_failed' "$LOG" \
        && [ "$(ev_count -name 'retry.*')" -eq 0 ] \
        && [ "$(ev_count -name 'failed.*')" -eq 1 ] || return 1
    export PFCTX_NOW_EPOCH=2500
    sh "$d/modules/queue-runner.sh" || return 1
    [ "$(count_lines "$CTX_RUN_COUNT_FILE")" -eq 2 ]
}

# ---------------------------------------------------------------- 8
# Permanent ContextOnly failure at boot writes failed.* without extra retry.* and does not loop
t08() {
    setup_sandbox t08
    cat > "$d/mnt/context.sh" <<'EOF'
SET_HOSTNAME="perm-fail-08"
WAN_GATEWAY="999.999.999.999"
EOF
    run_service start || return 1
    wait_for_boot_done || return 1
    [ "$(state_field "$PFCTX_BOOT_STATE" "state")" = "FAILED" ] \
        && [ ! -e "$PFCTX_FIRSTBOOT_FLAG" ] \
        && [ "$(ev_count -name 'retry.*')" -eq 0 ] \
        && [ "$(ev_count -name 'failed.*')" -eq 1 ] || return 1
    sh "$d/modules/queue-runner.sh" && sh "$d/modules/queue-runner.sh" && sh "$d/modules/queue-runner.sh" || return 1
    [ "$(count_lines "$CTX_RUN_COUNT_FILE")" -eq 1 ]
}

# ---------------------------------------------------------------- 9
# Concurrency between boot service and active devd ContextOnly: deferred boot event processed cleanly
t09() {
    setup_sandbox t09
    cat > "$d/mnt/context.sh" <<'EOF'
SET_HOSTNAME="devd-first-09"
EOF
    export MOCK_HOSTNAME_HOOK="if mkdir '$d/hold_once' 2>/dev/null; then : > '$d/a_held'; while [ ! -e '$d/a_go' ]; do sleep 0.05; done; fi"
    ( PFCTX_EVENT_TYPE=cdrom sh "$d/ContextOnly"; echo $? > "$d/devd.rc" ) &
    pa=$!
    wait_for_file "$d/a_held" || { : > "$d/a_go"; wait "$pa" 2>/dev/null; return 1; }

    cat > "$d/mnt/context.sh" <<'EOF'
SET_HOSTNAME="boot-deferred-09"
EOF
    run_service start || { : > "$d/a_go"; wait "$pa" 2>/dev/null; return 1; }
    wait_for_boot_done || { : > "$d/a_go"; wait "$pa" 2>/dev/null; return 1; }
    [ "$(state_field "$PFCTX_BOOT_STATE" "state")" = "DEFERRED" ] \
        && [ "$(state_field "$PFCTX_BOOT_STATE" "context_rc")" = "75" ] \
        && [ "$(ev_count -name 'ev.*')" -ge 1 ] || { : > "$d/a_go"; wait "$pa" 2>/dev/null; return 1; }

    : > "$d/a_go"
    wait "$pa" 2>/dev/null || return 1
    [ "$(cat "$d/devd.rc")" -eq 0 ] \
        && [ "$(cur_hostname)" = "boot-deferred-09" ] \
        && [ "$(xsel '//system/hostname' "$xml_file")" = "boot-deferred-09" ] \
        && [ "$(ev_count -name 'ev.*' -o -name 'inflight.*' -o -name 'retry.*')" -eq 0 ] \
        && [ -f "$PFCTX_FIRSTBOOT_FLAG" ] \
        && boot_lock_free && run_lock_free
}

# ---------------------------------------------------------------- 10
# OS Reboot Scenario A: /var/run wiped across reboot while persistent firstboot flag preserved (non-override boot_id)
t10() {
    setup_sandbox t10
    unset PFCTX_BOOT_ID
    cat > "$d/mnt/context.sh" <<'EOF'
SET_HOSTNAME="reboot-a-10"
EOF
    run_service start || return 1
    wait_for_boot_done || return 1
    bid1=$(state_field "$PFCTX_BOOT_STATE" "boot_id")
    [ -n "$bid1" ] \
        && [ -f "$PFCTX_FIRSTBOOT_FLAG" ] \
        && grep -q '^state=INITIALIZED$' "$PFCTX_FIRSTBOOT_FLAG" \
        && grep -q 'First boot operations completed' "$LOG" || return 1

    # Simulate OS reboot: /var/run is cleared, /etc/context.d/firstboot persists (boot_id remains identical as on FreeBSD "varrun")
    rm -rf "$d/varrun"
    mkdir -p "$d/varrun" "$PFCTX_EVENT_DIR"
    run_service start || return 1
    wait_for_boot_done || return 1
    bid2=$(state_field "$PFCTX_BOOT_STATE" "boot_id")
    [ "$(count_lines "$RESIZE_COUNT_FILE")" -eq 2 ] \
        && [ "$(count_lines "$CTX_RUN_COUNT_FILE")" -eq 2 ] \
        && grep -q 'Not first boot' "$LOG" \
        && [ -n "$bid2" ] && [ "$bid1" = "$bid2" ]
}

# ---------------------------------------------------------------- 11
# OS Reboot Scenario B: PFCTX_BOOT_ID changes even when boot state file persists on disk
t11() {
    setup_sandbox t11
    cat > "$d/mnt/context.sh" <<'EOF'
SET_HOSTNAME="reboot-b-11"
EOF
    export PFCTX_BOOT_ID="uuid-boot-1"
    run_service start || return 1
    wait_for_boot_done || return 1
    run_service start || return 1
    [ "$(count_lines "$RESIZE_COUNT_FILE")" -eq 1 ] && [ "$(count_lines "$CTX_RUN_COUNT_FILE")" -eq 1 ] || return 1

    export PFCTX_BOOT_ID="uuid-boot-2"
    run_service start || return 1
    wait_for_boot_done || return 1
    run_service start || return 1
    [ "$(count_lines "$RESIZE_COUNT_FILE")" -eq 2 ] \
        && [ "$(count_lines "$CTX_RUN_COUNT_FILE")" -eq 2 ] \
        && [ "$(state_field "$PFCTX_BOOT_STATE" "boot_id")" = "uuid-boot-2" ]
}

# ---------------------------------------------------------------- 12
# first-boot marker lifecycle without cron @reboot / 180s delay + context.sh override protection
t12() {
    setup_sandbox t12
    cat > "$d/mnt/context.sh" <<EOF
SET_HOSTNAME="firstboot-12"
PFCTX_FIRSTBOOT_FLAG="$d/evil_firstboot"
FIRSTBOOT_FLAG="$d/evil_firstboot2"
EOF
    sh "$d/ContextOnly" || return 1
    [ -f "$PFCTX_FIRSTBOOT_FLAG" ] \
        && [ ! -e "$d/evil_firstboot" ] \
        && [ ! -e "$d/evil_firstboot2" ] \
        && grep -q '^state=INITIALIZED$' "$PFCTX_FIRSTBOOT_FLAG" \
        && grep -q 'First boot operations completed' "$LOG" || return 1

    # Immediate second run (no 180s wait): skips first boot
    : > "$LOG"
    cat > "$d/mnt/context.sh" <<'EOF'
SET_HOSTNAME="firstboot-12"
EOF
    sh "$d/ContextOnly" || return 1
    grep -q 'Not first boot' "$LOG" && ! grep -q 'First boot operations completed' "$LOG" && ! grep -q 'FIRST_BOOT' "$LOG" || return 1

    # FIRST_BOOT is no longer read: the value changes nothing, the marker stays
    : > "$LOG"
    cat > "$d/mnt/context.sh" <<'EOF'
SET_HOSTNAME="firstboot-12"
FIRST_BOOT="YES"
EOF
    sh "$d/ContextOnly" || return 1
    grep -q 'Not first boot' "$LOG" && ! grep -q 'First boot operations completed' "$LOG" \
        && ! grep -q 'FIRST_BOOT' "$LOG" && grep -q '^state=INITIALIZED$' "$PFCTX_FIRSTBOOT_FLAG"
}

# ---------------------------------------------------------------- 13
# Symlink / security rejection on boot state, boot lock, and firstboot flag
t13() {
    # (a) Symlink PFCTX_BOOT_STATE
    setup_sandbox t13a
    ln -s "$d/target_state" "$PFCTX_BOOT_STATE"
    rc_a=0; run_service start >/dev/null 2>&1 || rc_a=$?
    [ "$rc_a" -ne 0 ] && [ ! -e "$d/target_state" ] \
        && [ "$(count_lines "$RESIZE_COUNT_FILE")" -eq 0 ] \
        && [ "$(count_lines "$CTX_RUN_COUNT_FILE")" -eq 0 ] || return 1

    # (b) Symlink PFCTX_BOOT_LOCK
    setup_sandbox t13b
    ln -s "$d/target_lock" "$PFCTX_BOOT_LOCK"
    rc_b=0; run_service start >/dev/null 2>&1 || rc_b=$?
    [ "$rc_b" -ne 0 ] && [ ! -e "$d/target_lock" ] \
        && [ "$(count_lines "$RESIZE_COUNT_FILE")" -eq 0 ] \
        && [ "$(count_lines "$CTX_RUN_COUNT_FILE")" -eq 0 ] || return 1

    # (c) Symlink FIRSTBOOT_FLAG -> ContextOnly exits 1 with PERMANENT failed.*
    setup_sandbox t13c
    cat > "$d/mnt/context.sh" <<'EOF'
SET_HOSTNAME="symlink-fb-13c"
EOF
    ln -s "$d/target_fb" "$PFCTX_FIRSTBOOT_FLAG"
    rc_c=0; sh "$d/ContextOnly" >/dev/null 2>&1 || rc_c=$?
    [ "$rc_c" -eq 1 ] && [ ! -e "$d/target_fb" ] && [ "$(ev_count -name 'failed.*')" -eq 1 ]
}

# ---------------------------------------------------------------- 14
# queue-runner.sh SIGTERM while holding PFCTX_RUN_LOCK exits non-zero and does NOT launch ContextOnly
t14() {
    setup_sandbox t14
    cat > "$d/mnt/context.sh" <<'EOF'
SET_HOSTNAME="qr-sigterm-14"
EOF
    export PFCTX_NOW_EPOCH=5000
    printf 'state=RETRY_PENDING\ntype=cdrom\npid=14\nattempts=1\nnext_retry_at=4900\n' > "$PFCTX_EVENT_DIR/retry.4900.14"
    export MOCK_QR_SIG_HOOK=1
    export MOCK_QR_READY_FILE="$d/qr.ready"
    export MOCK_QR_GO_FILE="$d/qr.go"
    t_php_has_pcntl "$PHP_REAL" || { skip_case "php has no pcntl: cannot reset SIGINT for the background run"; return; }
    t_exec_dfl "$PHP_REAL" INT "$d/modules/queue-runner.sh" &
    qp=$!
    wait_for_file "$d/qr.ready" || { : > "$d/qr.go"; wait "$qp" 2>/dev/null; return 1; }
    kill -TERM "$qp"
    : > "$d/qr.go"
    qr_rc=0; wait "$qp" 2>/dev/null || qr_rc=$?
    [ "$qr_rc" -eq 143 ] \
        && grep -q 'Interrupted by signal TERM' "$LOG" \
        && [ "$(count_lines "$CTX_RUN_COUNT_FILE")" -eq 0 ] \
        && run_lock_free
}

# ---------------------------------------------------------------- 15
# queue-runner.sh SIGINT while holding PFCTX_RUN_LOCK exits 130 and does NOT launch ContextOnly
t15() {
    setup_sandbox t15
    cat > "$d/mnt/context.sh" <<'EOF'
SET_HOSTNAME="qr-sigint-15"
EOF
    export PFCTX_NOW_EPOCH=5000
    printf 'state=RETRY_PENDING\ntype=cdrom\npid=15\nattempts=1\nnext_retry_at=4900\n' > "$PFCTX_EVENT_DIR/retry.4900.15"
    export MOCK_QR_SIG_HOOK=1
    export MOCK_QR_READY_FILE="$d/qr.ready"
    export MOCK_QR_GO_FILE="$d/qr.go"
    t_php_has_pcntl "$PHP_REAL" || { skip_case "php has no pcntl: cannot reset SIGINT for the background run"; return; }
    t_exec_dfl "$PHP_REAL" INT "$d/modules/queue-runner.sh" &
    qp=$!
    wait_for_file "$d/qr.ready" || { : > "$d/qr.go"; wait "$qp" 2>/dev/null; return 1; }
    kill -INT "$qp"
    : > "$d/qr.go"
    qr_rc=0; wait "$qp" 2>/dev/null || qr_rc=$?
    [ "$qr_rc" -eq 130 ] \
        && grep -q 'Interrupted by signal INT' "$LOG" \
        && [ "$(count_lines "$CTX_RUN_COUNT_FILE")" -eq 0 ] \
        && run_lock_free
}

# ---------------------------------------------------------------- 16
# Service status before boot exits 3; invalid subcommand exits 2 without side effects
t16() {
    setup_sandbox t16
    rc_st=0; run_service status >/dev/null 2>&1 || rc_st=$?
    rc_bad=0; run_service bogus >/dev/null 2>&1 || rc_bad=$?
    [ "$rc_st" -eq 3 ] && [ "$rc_bad" -eq 2 ] \
        && [ "$(count_lines "$RESIZE_COUNT_FILE")" -eq 0 ] \
        && [ "$(count_lines "$CTX_RUN_COUNT_FILE")" -eq 0 ]
}

# ---------------------------------------------------------------- 17
# D-03 RED/GREEN: stale STARTED state (dead/0 worker_pid, free worker lock) fails status and recovers on start
t17() {
    setup_sandbox t17
    cat > "$d/mnt/context.sh" <<'EOF'
SET_HOSTNAME="stale-recovered-17"
EOF
    cat > "$PFCTX_BOOT_STATE" <<EOF
state=STARTED
boot_id=$PFCTX_BOOT_ID
worker_pid=0
resize_rc=pending
context_rc=pending
detail=dispatched
updated_at=1000
EOF
    # status MUST NOT report 0 for stale STARTED with no live worker
    rc_st=0; run_service status >/dev/null 2>&1 || rc_st=$?
    [ "$rc_st" -eq 1 ] || return 1

    # start MUST recover stale STARTED, run worker once, and reach COMPLETED
    run_service start || return 1
    wait_for_boot_done || return 1
    [ "$(state_field "$PFCTX_BOOT_STATE" "state")" = "COMPLETED" ] \
        && [ "$(count_lines "$RESIZE_COUNT_FILE")" -eq 1 ] \
        && [ "$(count_lines "$CTX_RUN_COUNT_FILE")" -eq 1 ] \
        && run_service status >/dev/null 2>&1
}

# ---------------------------------------------------------------- 18
# D-03 RED/GREEN: live boot worker is NEVER double-launched by concurrent/repeat start, and status returns 0
t18() {
    setup_sandbox t18
    cat > "$d/mnt/context.sh" <<'EOF'
SET_HOSTNAME="live-worker-18"
EOF
    export MOCK_HOSTNAME_HOOK="if mkdir '$d/w_once' 2>/dev/null; then : > '$d/w_held'; while [ ! -e '$d/w_go' ]; do sleep 0.05; done; fi"
    run_service start || return 1
    wait_for_file "$d/w_held" || { : > "$d/w_go"; return 1; }
    # While worker is alive, status MUST return 0 and a second start MUST skip without spawning a 2nd worker
    run_service status >/dev/null 2>&1 || { : > "$d/w_go"; return 1; }
    run_service start || { : > "$d/w_go"; return 1; }
    : > "$d/w_go"
    wait_for_boot_done || return 1
    [ "$(state_field "$PFCTX_BOOT_STATE" "state")" = "COMPLETED" ] \
        && [ "$(count_lines "$RESIZE_COUNT_FILE")" -eq 1 ] \
        && [ "$(count_lines "$CTX_RUN_COUNT_FILE")" -eq 1 ]
}

# ---------------------------------------------------------------- 19
# D-05 RED/GREEN: devd IFNET DETACH must not preempt pfSense native USB ue* (prio 0) or PPPoE (prio 100),
# and boot worker uses event-driven readiness without fixed sleep delays
t19() {
    devd_conf="$SRC_DIR/etc/devd/context.conf"
    [ -f "$devd_conf" ] || return 1
    # Extract the IFNET DETACH notify block and verify priority 0 + physical NIC subsystem match (not matching ue0/pppoe0)
    awk '
        /^notify[[:space:]]+[0-9]+[[:space:]]*\{/ { blk=$0; prio=$2; in_blk=1; next }
        in_blk { blk=blk "\n" $0 }
        in_blk && /^\};/ {
            if (blk ~ /"IFNET"/ && blk ~ /"DETACH"/) {
                found=1
                if (prio + 0 != 0) exit 2
                if (blk !~ /match[[:space:]]+"subsystem"/) exit 3
                if (blk ~ /ue\[/ || blk ~ /pppoe\[/) exit 4
            }
            in_blk=0
        }
        END { if (!found) exit 5 }
    ' "$devd_conf" || return 1

    # Verify GEOM SIZECHANGE and DEVFS CDEV CREATE iso9660/CONTEXT rules remain intact
    grep -q '"iso9660/CONTEXT"' "$devd_conf" \
        && grep -q '(vtbd|da|ada|nda|nvd|xbd)' "$devd_conf" \
        && ! grep -Eq '^[[:space:]]*sleep[[:space:]]+[0-9]' "$RC_SERVICE"
}

# run_case() and skip_case() come from lib_common.sh. The cases share state, so they run one by one.
# shellcheck disable=SC2034 # Read by run_case() in lib_common.sh.
PFCTX_CASE_JOBS=1

run_case 1  "Контракт структуры: нет rc.initial/uptime/cron @reboot 180s, есть rc.d и INSTALL" t01
run_case 2  "Штатная загрузка: неблокирующий start, ResizeZfs строго до ContextOnly, нет демона" t02
run_case 3  "Повторные вызовы службы в одной загрузке выполняются ровно один раз" t03
run_case 4  "Конкурентные вызовы службы (5x start) сериализуются атомарно" t04
run_case 5  "Ошибка ResizeZfs не блокирует ContextOnly (state=PARTIAL, status=0)" t05
run_case 6  "Временный сбой ContextOnly при загрузке -> retry и восстановление queue-runner.sh" t06
run_case 7  "Pre-lock сбой ContextOnly при загрузке ставит ограниченный retry без зацикливания" t07
run_case 8  "Постоянная ошибка ContextOnly при загрузке не создаёт повторный цикл" t08
run_case 9  "Конкуренция загрузки с devd ContextOnly: отложенный boot обрабатывается без потерь" t09
run_case 10 "Перезагрузка ОС (очистка /var/run при сохранённом firstboot)" t10
run_case 11 "Перезагрузка ОС (смена PFCTX_BOOT_ID при наличии файла состояния)" t11
run_case 12 "Жизненный цикл маркера firstboot без cron @reboot/180s, защита от подмены, FIRST_BOOT игнорируется" t12
run_case 13 "Отказ при симлинках boot state, boot lock и firstboot" t13
run_case 14 "queue-runner.sh: SIGTERM под блокировкой освобождает lock и не запускает ContextOnly" t14
run_case 15 "queue-runner.sh: SIGINT под блокировкой завершается с 130 и не запускает ContextOnly" t15
run_case 16 "Коды возврата status до запуска (3) и неизвестной команды (2)" t16
run_case 17 "D-03: восстановление stale STARTED (мёртвый/нулевой worker_pid) и status=1" t17
run_case 18 "D-03: исключение повторного запуска живого boot-worker и status=0" t18
run_case 19 "D-05: приоритеты devd (без вытеснения USB ue*/PPPoE) и отсутствие фиксированных sleep" t19

echo "SUMMARY: PASS=$PASS_COUNT FAIL=$FAIL_COUNT SKIP=$SKIP_COUNT"
[ "$FAIL_COUNT" -eq 0 ]
