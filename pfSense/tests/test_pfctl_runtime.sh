#!/bin/sh
# Stage 5.4 (0.4.13): reload-iface.sh and pfctl_off runtime PF hardening —
# strict pfctl -s info parsing, return code & post-state verification,
# zero false success logs, symlink-safe pfctlcontext.pid handling,
# cron race serialization via PFCTX_RUN_LOCK, and PFCTL=YES/NO semantics (16 cases).
set -u

SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
# shellcheck source=tests/lib_common.sh
. "$SCRIPT_DIR/lib_common.sh"
REPO_DIR=$(CDPATH= cd -- "$SCRIPT_DIR/.." && pwd)
SRC_DIR="${PFCTX_SRC_DIR:-$REPO_DIR}"

CONTEXT_ONLY="$SRC_DIR/etc/context.d/ContextOnly"
PFCTL_OFF="$SRC_DIR/etc/context.d/modules/pfctl_off"
RELOAD_IFACE="$SRC_DIR/etc/context.d/modules/reload-iface.sh"
LOCK_MOD="$SRC_DIR/etc/context.d/modules/lock.sh"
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

for req in "$CONTEXT_ONLY" "$PFCTL_OFF" "$RELOAD_IFACE" "$LOCK_MOD" "$FIXTURE_XML"; do
    if [ ! -f "$req" ]; then
        report_case "0" "Проверка файлов проекта ($req)" "FAIL" "missing_required_file"
        echo "SUMMARY: PASS=$PASS_COUNT FAIL=$FAIL_COUNT SKIP=$SKIP_COUNT"
        exit 1
    fi
done

TMPDIR_ROOT=$(umask 077 && mktemp -d "${TMPDIR:-/tmp}/pfctx_pfrt.XXXXXX")
trap 'rm -rf "$TMPDIR_ROOT"' EXIT
export PFCTX_LOGLEVEL_FILE="$TMPDIR_ROOT/loglevel"

MOCK_BIN="$TMPDIR_ROOT/bin"
mkdir -p "$MOCK_BIN"

REAL_SED=$(command -v sed)
REAL_UNAME=$(command -v uname)

cat > "$MOCK_BIN/$T_LOCK_TOOL" <<EOF
#!/bin/sh
# MOCK_FLOCK_ON_ACQ_HOOK runs on a lock attempt of lock.sh: "flock -x ..." or "lockf -s ..." (lockf polls,
# so the hook may run more than once; it must be idempotent).
if [ -n "\${MOCK_FLOCK_ON_ACQ_HOOK:-}" ]; then
    case " \$* " in
        *" -x "*|*" -s "*) sh -c "\$MOCK_FLOCK_ON_ACQ_HOOK" ;;
    esac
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
    cat "${MOCK_HOSTNAME_FILE:-/etc/hostname}"
    exit 0
fi
if [ -n "${MOCK_HOSTNAME_HOOK:-}" ]; then
    sh -c "$MOCK_HOSTNAME_HOOK" sh "$1"
fi
printf '%s\n' "$1" > "$MOCK_HOSTNAME_FILE"
exit 0
EOF

cat > "$MOCK_BIN/ifconfig" <<'EOF'
#!/bin/sh
[ "${1:-}" = "-l" ] && { echo ""; exit 0; }
exit 0
EOF

cat > "$MOCK_BIN/netstat" <<'EOF'
#!/bin/sh
exit 0
EOF

cat > "$MOCK_BIN/route" <<'EOF'
#!/bin/sh
exit 0
EOF

cat > "$MOCK_BIN/pfSsh.php" <<'EOF'
#!/bin/sh
exit 0
EOF

cat > "$MOCK_BIN/rc.reload_all" <<'EOF'
#!/bin/sh
exit 0
EOF

cat > "$MOCK_BIN/pfctl" <<'EOF'
#!/bin/sh
echo "pfctl $*" >> "${PFCTL_LOG:-/dev/null}"
_pfs="${MOCK_PFCTL_STATE_FILE:-}"
if [ "${1:-}" = "-s" ] && [ "${2:-}" = "info" ]; then
    if [ -n "${MOCK_PFCTL_INFO_HOOK:-}" ]; then
        sh -c "$MOCK_PFCTL_INFO_HOOK"
    fi
    if [ "${MOCK_FAIL_PFCTL_INFO:-0}" = "1" ]; then
        echo "pfctl: /dev/pf: Permission denied" >&2
        exit 1
    fi
    if [ "${MOCK_PFCTL_INFO_SET:-0}" = "1" ]; then
        printf '%s' "${MOCK_PFCTL_INFO_OUT:-}"
        exit 0
    fi
    _st="Enabled"
    [ -n "$_pfs" ] && [ -f "$_pfs" ] && _st=$(cat "$_pfs")
    if [ "${MOCK_PFCTL_FREEBSD_INFO:-0}" = "1" ]; then
        printf 'Status: %s for 0 days 01:23:45  Debug: Urgent\n' "$_st"
    else
        printf 'Status: %s\n' "$_st"
    fi
    exit 0
fi
if [ "${1:-}" = "-d" ]; then
    if [ "${MOCK_FAIL_PFCTL_D:-0}" = "1" ]; then
        echo "pfctl: DIOCSTOP: Operation not permitted" >&2
        exit 1
    fi
    if [ "${MOCK_NOOP_PFCTL_D:-0}" != "1" ] && [ -n "$_pfs" ]; then
        echo "Disabled" > "$_pfs"
    fi
    exit 0
fi
if [ "${1:-}" = "-e" ]; then
    if [ "${MOCK_FAIL_PFCTL_E:-0}" = "1" ]; then
        echo "pfctl: DIOCSTART: Operation not permitted" >&2
        exit 1
    fi
    if [ "${MOCK_NOOP_PFCTL_E:-0}" != "1" ] && [ -n "$_pfs" ]; then
        echo "Enabled" > "$_pfs"
    fi
    exit 0
fi
exit 0
EOF

chmod +x "$MOCK_BIN"/*
t_hash_tools_install "$MOCK_BIN" || exit 1
export PATH="$MOCK_BIN:$PATH"

count_lines() { if [ -f "$1" ]; then wc -l < "$1" | awk '{print $1}'; else echo 0; fi; }
file_stamp() { stat -c '%i:%Y:%y:%s' "$1" 2>/dev/null || stat -f '%i:%Fm:%z' "$1" 2>/dev/null; }
pf_state() { cat "$MOCK_PFCTL_STATE_FILE" 2>/dev/null; }

build_xml() {
    h=$("$PHP_REAL" -r 'echo password_hash("initial_password", PASSWORD_BCRYPT);')
    sed "s|__BCRYPT_HASH__|$h|" "$FIXTURE_XML" | awk '/<\/pfsense>/{print "  <revision><time>1000</time><description>old</description><username>init</username></revision>"} {print}' > "$1"
}

reset_faults() {
    for v in MOCK_FAIL_PFCTL_INFO MOCK_PFCTL_INFO_SET MOCK_PFCTL_INFO_OUT MOCK_PFCTL_FREEBSD_INFO \
             MOCK_PFCTL_INFO_HOOK MOCK_FAIL_PFCTL_D MOCK_NOOP_PFCTL_D MOCK_FAIL_PFCTL_E MOCK_NOOP_PFCTL_E \
             MOCK_HOSTNAME_HOOK MOCK_FLOCK_ON_ACQ_HOOK \
             PFCTX_EVENT_TYPE PFCTX_MAX_RERUNS PFCTX_RERUN_COUNT PFCTX_CLAIMED_EVENTS \
             PFCTX_LOCK_INHERITED _pfctx_rl_dir _pfctx_rl_pid \
             PFCTX_ERROR_CLASS PFCTX_ERROR_REASON \
             PFCTX_NET_SNAPSHOT_DIR PFCTX_NET_JOURNAL PFCTX_RECOVERY_STATE \
             _PFCTX_COMMIT_BASELINE_HASH XML_BASELINE_FILE XML_BASELINE_HASH XML_BASELINE_TRACKED; do
        unset "$v" 2>/dev/null || true
    done
}

setup_sandbox() {
    d="$TMPDIR_ROOT/$1"
    mkdir -p "$d/backup" "$d/tmp" "$d/mnt" "$d/modules" "$d/events"
    reset_faults
    xml_file="$d/config.xml"
    LOG="$d/ctx.log"
    PID="$d/net.pid"
    PFPID="$d/pfctlcontext.pid"
    build_xml "$xml_file"
    : > "$LOG"
    : > "$d/firstboot"
    printf 'nameserver 1.1.1.1\nnameserver 8.8.8.8\n' > "$d/resolv.conf"
    printf 'pfsense-test\n' > "$d/hostname"

    export TMPDIR="$d/tmp"
    export PFCTX_CONFIG_LOCK="$d/config.lock"
    export PFCTX_CONFIG_CACHE="$d/config.cache"
    export PFCTX_RUN_LOCK="$d/pfcontext.lock"
    export PFCTX_EVENT_DIR="$d/events"
    export PFCTX_LOCK_TIMEOUT=5
    export PFCTX_MODULES_DIR="$d/modules"
    export PFCTX_CONTEXT_BIN="$d/ContextOnly"
    export PFCTX_PF_PID_FILE="$PFPID"
    export PFCTX_LOG="$LOG"
    export MOCK_HOSTNAME_FILE="$d/hostname"
    export MOCK_PFCTL_STATE_FILE="$d/pfctl.state"
    export PFCTL_LOG="$d/pfctl.log"
    echo "Enabled" > "$MOCK_PFCTL_STATE_FILE"
    : > "$PFCTL_LOG"

    for m in "$SRC_DIR/etc/context.d/modules/"*; do
        [ -f "$m" ] || continue
        mb=$(basename "$m")
        sed -e "s|/etc/context.d/modules/|$d/modules/|g" \
            -e "s|/etc/context.d/ContextOnly|$d/ContextOnly|g" \
            -e "s|/var/run/pfcontext.lock|$d/pfcontext.lock|g" \
            -e "s|/var/run/pfctlcontext.pid|$d/pfctlcontext.pid|g" \
            -e "s|/etc/rc.reload_all|$MOCK_BIN/rc.reload_all|g" \
            -e "s|/var/log/context.log|$d/ctx.log|g" \
            -e "s|/etc/resolv.conf|$d/resolv.conf|g" \
            -e "s|^PATH=.*|PATH=$MOCK_BIN:$T_SYS_PATH|" \
            -e "s|^export PATH=.*|export PATH=$MOCK_BIN:$T_SYS_PATH|" \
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

run_sandbox() {
    sh "$d/ContextOnly"
}

run_pfctl_off() {
    sh "$d/modules/pfctl_off"
}

# ---------------------------------------------------------------- 1
# PFCTL=NO and PFCTL=0 disable Enabled PF (incl. FreeBSD multi-word Status line) and create pfctlcontext.pid
t01() {
    setup_sandbox t01
    export MOCK_PFCTL_FREEBSD_INFO=1
    cat > "$d/mnt/context.sh" <<'EOF'
PFCTL="NO"
EOF
    run_sandbox || return 1
    [ "$(pf_state)" = "Disabled" ] \
        && [ -f "$PFPID" ] && [ ! -L "$PFPID" ] \
        && grep -q 'pfSense firewall disabled$' "$LOG" || return 1

    echo "Enabled" > "$MOCK_PFCTL_STATE_FILE"
    rm -f "$PFPID"
    : > "$LOG"
    cat > "$d/mnt/context.sh" <<'EOF'
PFCTL="0"
EOF
    run_sandbox || return 1
    [ "$(pf_state)" = "Disabled" ] \
        && [ -f "$PFPID" ] \
        && grep -q 'pfSense firewall disabled$' "$LOG"
}

# ---------------------------------------------------------------- 2
# PFCTL=NO when PF already DISABLED: 0 pfctl -d calls, PID created once, 2nd run does not rewrite PID
t02() {
    setup_sandbox t02
    echo "Disabled" > "$MOCK_PFCTL_STATE_FILE"
    cat > "$d/mnt/context.sh" <<'EOF'
PFCTL="NO"
EOF
    run_sandbox || return 1
    [ -f "$PFPID" ] \
        && ! grep -q -- '-d' "$PFCTL_LOG" \
        && grep -q 'pfSense firewall already disabled' "$LOG" || return 1
    st1=$(file_stamp "$PFPID")
    sleep 1
    : > "$PFCTL_LOG"
    run_sandbox || return 1
    [ "$(file_stamp "$PFPID")" = "$st1" ] && ! grep -q -- '-d' "$PFCTL_LOG"
}

# ---------------------------------------------------------------- 3
# PFCTL=YES and PFCTL=1 remove pfctlcontext.pid, enable Disabled PF, verify post-state
t03() {
    setup_sandbox t03
    export MOCK_PFCTL_FREEBSD_INFO=1
    echo "Disabled" > "$MOCK_PFCTL_STATE_FILE"
    echo "1234" > "$PFPID"
    cat > "$d/mnt/context.sh" <<'EOF'
PFCTL="YES"
EOF
    run_sandbox || return 1
    [ "$(pf_state)" = "Enabled" ] \
        && [ ! -e "$PFPID" ] \
        && grep -q 'pfSense firewall enabled$' "$LOG" || return 1

    echo "Disabled" > "$MOCK_PFCTL_STATE_FILE"
    echo "1234" > "$PFPID"
    : > "$LOG"
    cat > "$d/mnt/context.sh" <<'EOF'
PFCTL="1"
EOF
    run_sandbox || return 1
    [ "$(pf_state)" = "Enabled" ] \
        && [ ! -e "$PFPID" ] \
        && grep -q 'pfSense firewall enabled$' "$LOG"
}

# ---------------------------------------------------------------- 4
# PFCTL=YES when PF already ENABLED: 0 pfctl -e calls, stale PID removed once, 2nd run 0 ops
t04() {
    setup_sandbox t04
    echo "99999" > "$PFPID"
    cat > "$d/mnt/context.sh" <<'EOF'
PFCTL="YES"
EOF
    run_sandbox || return 1
    [ ! -e "$PFPID" ] && ! grep -q -- '-e' "$PFCTL_LOG" || return 1
    : > "$PFCTL_LOG"
    run_sandbox || return 1
    ! grep -Eq 'pfctl -(d|e)' "$PFCTL_LOG" && [ ! -e "$PFPID" ]
}

# ---------------------------------------------------------------- 5
# Unknown PFCTL value preserves original unchanged semantics (exit 0, no toggle)
t05() {
    setup_sandbox t05
    cat > "$d/mnt/context.sh" <<'EOF'
PFCTL="MAYBE"
EOF
    run_sandbox || return 1
    [ "$(pf_state)" = "Enabled" ] \
        && ! grep -Eq 'pfctl -(d|e)' "$PFCTL_LOG" \
        && grep -q 'pfSense firewall state unchanged (PFCTL=maybe)' "$LOG"
}

# ---------------------------------------------------------------- 6
# pfctl -s info non-zero exit code -> CONTEXT_ERROR=YES, exit 1, no false logs, PID untouched
t06() {
    setup_sandbox t06
    export MOCK_FAIL_PFCTL_INFO=1
    cat > "$d/mnt/context.sh" <<'EOF'
PFCTL="NO"
EOF
    rc=0; run_sandbox || rc=$?
    [ "$rc" -eq 1 ] && [ ! -e "$PFPID" ] \
        && ! grep -q 'already disabled' "$LOG" \
        && ! grep -q 'firewall disabled' "$LOG" || return 1

    setup_sandbox t06b
    echo "123" > "$PFPID"
    export MOCK_FAIL_PFCTL_INFO=1
    cat > "$d/mnt/context.sh" <<'EOF'
PFCTL="YES"
EOF
    rc=0; run_sandbox || rc=$?
    [ "$rc" -eq 1 ] && [ -f "$PFPID" ] \
        && ! grep -q 'firewall enabled' "$LOG"
}

# ---------------------------------------------------------------- 7
# pfctl -s info rc=0 with empty/garbage/ambiguous stdout -> CONTEXT_ERROR=YES, exit 1, no false logs
t07() {
    for payload in "" "garbage output" "Status: Enabled
Status: Disabled"; do
        setup_sandbox t07
        export MOCK_PFCTL_INFO_SET=1
        export MOCK_PFCTL_INFO_OUT="$payload"
        cat > "$d/mnt/context.sh" <<'EOF'
PFCTL="NO"
EOF
        rc=0; run_sandbox || rc=$?
        [ "$rc" -eq 1 ] && [ ! -e "$PFPID" ] \
            && ! grep -q 'already disabled' "$LOG" \
            && ! grep -q 'firewall disabled' "$LOG" || return 1
    done
}

# ---------------------------------------------------------------- 8
# pfctl -d non-zero rc -> CONTEXT_ERROR=YES, exit 1, NO "disabled" log, NO pfctlcontext.pid
t08() {
    setup_sandbox t08
    export MOCK_FAIL_PFCTL_D=1
    cat > "$d/mnt/context.sh" <<'EOF'
PFCTL="NO"
EOF
    rc=0; run_sandbox || rc=$?
    [ "$rc" -eq 1 ] && [ "$(pf_state)" = "Enabled" ] \
        && [ ! -e "$PFPID" ] \
        && ! grep -q 'pfSense firewall disabled' "$LOG" \
        && grep -q 'ERROR' "$LOG"
}

# ---------------------------------------------------------------- 9
# pfctl -d returns 0 yet post-check still says Enabled -> CONTEXT_ERROR=YES, exit 1, NO false log, NO PID
t09() {
    setup_sandbox t09
    export MOCK_NOOP_PFCTL_D=1
    cat > "$d/mnt/context.sh" <<'EOF'
PFCTL="NO"
EOF
    rc=0; run_sandbox || rc=$?
    [ "$rc" -eq 1 ] && [ "$(pf_state)" = "Enabled" ] \
        && [ ! -e "$PFPID" ] \
        && ! grep -q 'pfSense firewall disabled' "$LOG" \
        && grep -q 'ERROR' "$LOG"
}

# ---------------------------------------------------------------- 10
# pfctl -e fails or returns 0 while still Disabled -> CONTEXT_ERROR=YES, exit 1, NO "enabled" log
t10() {
    setup_sandbox t10a
    echo "Disabled" > "$MOCK_PFCTL_STATE_FILE"
    export MOCK_FAIL_PFCTL_E=1
    cat > "$d/mnt/context.sh" <<'EOF'
PFCTL="YES"
EOF
    rc=0; run_sandbox || rc=$?
    [ "$rc" -eq 1 ] && [ "$(pf_state)" = "Disabled" ] \
        && ! grep -q 'pfSense firewall enabled' "$LOG" \
        && grep -q 'ERROR' "$LOG" || return 1

    setup_sandbox t10b
    echo "Disabled" > "$MOCK_PFCTL_STATE_FILE"
    export MOCK_NOOP_PFCTL_E=1
    cat > "$d/mnt/context.sh" <<'EOF'
PFCTL="YES"
EOF
    rc=0; run_sandbox || rc=$?
    [ "$rc" -eq 1 ] && [ "$(pf_state)" = "Disabled" ] \
        && ! grep -q 'pfSense firewall enabled' "$LOG" \
        && grep -q 'ERROR' "$LOG"
}

# ---------------------------------------------------------------- 11
# A directory in place of pfctlcontext.pid is rejected safely (PFCTL=YES). The symlink variant with
# PFCTL=NO is asserted in t19 (case A) with stricter checks, so it is not repeated here.
t11() {
    setup_sandbox t11b
    echo "Disabled" > "$MOCK_PFCTL_STATE_FILE"
    mkdir -p "$PFPID"
    cat > "$d/mnt/context.sh" <<'EOF'
PFCTL="YES"
EOF
    rc=0; run_sandbox || rc=$?
    [ "$rc" -eq 1 ] && [ -d "$PFPID" ]
}

# ---------------------------------------------------------------- 12
# pfctl_off normal operation (no PID, Disabled PF, Enabled PF incl. FreeBSD status format)
t12() {
    setup_sandbox t12
    run_pfctl_off || return 1
    [ "$(count_lines "$PFCTL_LOG")" -eq 0 ] || return 1

    echo "Disabled" > "$MOCK_PFCTL_STATE_FILE"
    echo "123" > "$PFPID"
    run_pfctl_off || return 1
    ! grep -q -- '-d' "$PFCTL_LOG" && [ "$(pf_state)" = "Disabled" ] || return 1

    : > "$PFCTL_LOG"
    : > "$LOG"
    echo "Enabled" > "$MOCK_PFCTL_STATE_FILE"
    export MOCK_PFCTL_FREEBSD_INFO=1
    run_pfctl_off || return 1
    [ "$(pf_state)" = "Disabled" ] \
        && grep -q -- '-d' "$PFCTL_LOG" \
        && grep -q 'disabled pfctl' "$LOG"
}

# ---------------------------------------------------------------- 13
# pfctl_off error handling: info error, unparseable info, pfctl -d error, noop pfctl -d -> exit 1, no false log
t13() {
    setup_sandbox t13a
    echo "123" > "$PFPID"
    export MOCK_FAIL_PFCTL_INFO=1
    rc=0; run_pfctl_off || rc=$?
    [ "$rc" -eq 1 ] && ! grep -q 'disabled pfctl' "$LOG" && grep -q 'ERROR' "$LOG" || return 1

    setup_sandbox t13b
    echo "123" > "$PFPID"
    export MOCK_PFCTL_INFO_SET=1
    export MOCK_PFCTL_INFO_OUT="unexpected"
    rc=0; run_pfctl_off || rc=$?
    [ "$rc" -eq 1 ] && ! grep -q 'disabled pfctl' "$LOG" && grep -q 'ERROR' "$LOG" || return 1

    setup_sandbox t13c
    echo "123" > "$PFPID"
    export MOCK_FAIL_PFCTL_D=1
    rc=0; run_pfctl_off || rc=$?
    [ "$rc" -eq 1 ] && [ "$(pf_state)" = "Enabled" ] && ! grep -q 'disabled pfctl' "$LOG" && grep -q 'ERROR' "$LOG" || return 1

    setup_sandbox t13d
    echo "123" > "$PFPID"
    export MOCK_NOOP_PFCTL_D=1
    rc=0; run_pfctl_off || rc=$?
    [ "$rc" -eq 1 ] && [ "$(pf_state)" = "Enabled" ] && ! grep -q 'disabled pfctl' "$LOG" && grep -q 'ERROR' "$LOG"
}

# ---------------------------------------------------------------- 14
# pfctl_off refuses symlink pfctlcontext.pid
t14() {
    setup_sandbox t14
    printf '123\n' > "$d/target"
    ln -s "$d/target" "$PFPID"
    rc=0; run_pfctl_off || rc=$?
    [ "$rc" -eq 1 ] && ! grep -q -- '-d' "$PFCTL_LOG" && [ "$(pf_state)" = "Enabled" ]
}

# ---------------------------------------------------------------- 15
# Cron race prevention: pfctl_off skips cleanly when ContextOnly holds run lock during PFCTL=NO -> PFCTL=YES
t15() {
    setup_sandbox t15
    echo "123" > "$PFPID"
    echo "Enabled" > "$MOCK_PFCTL_STATE_FILE"
    cat > "$d/mnt/context.sh" <<'EOF'
SET_HOSTNAME="race-test-15"
PFCTL="YES"
EOF
    export MOCK_HOSTNAME_HOOK="if mkdir '$d/hold_once' 2>/dev/null; then : > '$d/ctx_held'; while [ ! -e '$d/ctx_go' ]; do sleep 0.05; done; fi"
    ( sh "$d/ContextOnly"; echo $? > "$d/ctx.rc" ) &
    pc=$!
    wait_for_file "$d/ctx_held" || { : > "$d/ctx_go"; wait "$pc" 2>/dev/null; return 1; }
    # Cron fires pfctl_off while ContextOnly holds run lock with stale pfctlcontext.pid still on disk
    run_pfctl_off || { : > "$d/ctx_go"; wait "$pc" 2>/dev/null; return 1; }
    [ "$(pf_state)" = "Enabled" ] && ! grep -q -- '-d' "$PFCTL_LOG" || { : > "$d/ctx_go"; wait "$pc" 2>/dev/null; return 1; }
    : > "$d/ctx_go"
    wait "$pc" 2>/dev/null || true
    [ "$(cat "$d/ctx.rc")" -eq 0 ] \
        && [ ! -e "$PFPID" ] \
        && [ "$(pf_state)" = "Enabled" ] || return 1
    run_pfctl_off || return 1
    [ "$(pf_state)" = "Enabled" ] && ! grep -q -- '-d' "$PFCTL_LOG"
}

# ---------------------------------------------------------------- 16
# TOCTOU re-check under lock + PFCTX_PF_PID_FILE protected from context.sh override
t16() {
    setup_sandbox t16a
    echo "123" > "$PFPID"
    echo "Enabled" > "$MOCK_PFCTL_STATE_FILE"
    export MOCK_FLOCK_ON_ACQ_HOOK="rm -f '$PFPID'"
    run_pfctl_off || return 1
    [ "$(pf_state)" = "Enabled" ] && ! grep -q -- '-d' "$PFCTL_LOG" || return 1

    setup_sandbox t16b
    cat > "$d/mnt/context.sh" <<EOF
PFCTL="NO"
PFCTX_PF_PID_FILE="$d/evil.pid"
EOF
    run_sandbox || return 1
    [ -f "$PFPID" ] && [ ! -e "$d/evil.pid" ] && [ "$(pf_state)" = "Disabled" ]
}

# ---------------------------------------------------------------- 17
# SIGTERM during pfctl_off while holding lock exits immediately without unlocked pfctl -d
t17() {
    setup_sandbox t17
    echo "123" > "$PFPID"
    echo "Enabled" > "$MOCK_PFCTL_STATE_FILE"
    export MOCK_PFCTL_INFO_HOOK="if mkdir '$d/sig_once' 2>/dev/null; then : > '$d/sig_ready'; while [ ! -e '$d/sig_go' ]; do sleep 0.05; done; fi"
    sh "$d/modules/pfctl_off" &
    po=$!
    wait_for_file "$d/sig_ready" || { : > "$d/sig_go"; wait "$po" 2>/dev/null; return 1; }
    kill -TERM "$po"
    : > "$d/sig_go"
    po_rc=0
    wait "$po" 2>/dev/null || po_rc=$?
    [ "$po_rc" -ne 0 ] \
        && ! grep -q -- '-d' "$PFCTL_LOG" \
        && [ "$(pf_state)" = "Enabled" ] \
        && t_lock_try "$PFCTX_RUN_LOCK"
}

# ---------------------------------------------------------------- 18
# D-06 RED/GREEN: PFCTL=YES failure/noop in pfctl -e MUST preserve existing pfctlcontext.pid marker
t18() {
    setup_sandbox t18a
    echo "Disabled" > "$MOCK_PFCTL_STATE_FILE"
    echo "1234" > "$PFPID"
    export MOCK_FAIL_PFCTL_E=1
    cat > "$d/mnt/context.sh" <<'EOF'
PFCTL="YES"
EOF
    rc=0; run_sandbox || rc=$?
    [ "$rc" -eq 1 ] && [ "$(pf_state)" = "Disabled" ] && [ -f "$PFPID" ] || return 1

    setup_sandbox t18b
    echo "Disabled" > "$MOCK_PFCTL_STATE_FILE"
    echo "1234" > "$PFPID"
    export MOCK_NOOP_PFCTL_E=1
    cat > "$d/mnt/context.sh" <<'EOF'
PFCTL="YES"
EOF
    rc=0; run_sandbox || rc=$?
    [ "$rc" -eq 1 ] && [ "$(pf_state)" = "Disabled" ] && [ -f "$PFPID" ]
}

# ---------------------------------------------------------------- 19
# D-06 RED/GREEN: PFCTL=NO refuses symlink PID before pfctl -d and rolls back PF if PID write fails
t19() {
    # Case A: symlink at PFPID must fail BEFORE running pfctl -d (PF stays Enabled)
    setup_sandbox t19a
    printf 'KEEP-ME\n' > "$d/victim"
    ln -s "$d/victim" "$PFPID"
    cat > "$d/mnt/context.sh" <<'EOF'
PFCTL="NO"
EOF
    rc=0; run_sandbox || rc=$?
    [ "$rc" -eq 1 ] \
        && [ "$(pf_state)" = "Enabled" ] \
        && ! grep -q -- '-d' "$PFCTL_LOG" \
        && [ "$(cat "$d/victim")" = "KEEP-ME" ] || return 1

    # Case B: non-existent parent PID directory -> if pfctl -d ran, PF MUST be rolled back to Enabled (root-safe)
    setup_sandbox t19b
    export PFCTX_PF_PID_FILE="$d/no_such_dir/pfctlcontext.pid"
    cat > "$d/mnt/context.sh" <<'EOF'
PFCTL="NO"
EOF
    rc=0; run_sandbox || rc=$?
    [ "$rc" -eq 1 ] \
        && [ "$(pf_state)" = "Enabled" ] \
        && [ ! -e "$d/no_such_dir/pfctlcontext.pid" ]
}

# ---------------------------------------------------------------- 20
# D-06 crash-point RED/GREEN: crash after pfctl -e (PF Enabled) before rm pfctlcontext.pid:
# write-ahead ENABLE intent prevents cron pfctl_off from re-disabling PF and cleans stale marker.
t20() {
    setup_sandbox t20
    echo "Enabled" > "$MOCK_PFCTL_STATE_FILE"
    echo "1234" > "$PFPID"
    printf 'ENABLE\n' > "${PFPID}.intent"
    run_pfctl_off || return 1
    [ "$(pf_state)" = "Enabled" ] \
        && ! grep -q -- '-d' "$PFCTL_LOG" \
        && [ ! -e "$PFPID" ] \
        && [ ! -e "${PFPID}.intent" ] || return 1

    # Switching to PFCTL=NO clears any stale ENABLE intent left from an earlier crashed PFCTL=YES
    setup_sandbox t20b
    echo "Enabled" > "$MOCK_PFCTL_STATE_FILE"
    printf 'ENABLE\n' > "${PFPID}.intent"
    cat > "$d/mnt/context.sh" <<'EOF'
PFCTL="NO"
EOF
    run_sandbox || return 1
    [ "$(pf_state)" = "Disabled" ] \
        && [ -f "$PFPID" ] \
        && [ ! -e "${PFPID}.intent" ]
}

# ---------------------------------------------------------------- 21
# D-06 remaining crash points RED/GREEN:
# (a) SIGKILL between pfctl -d and creating pfctlcontext.pid -> DISABLE intent recovered by pfctl_off
# (b) Unfinished ENABLE intent while PF still DISABLED -> recovered by pfctl_off (enables PF + cleans files)
t21() {
    # (a) Crash after pfctl -d before creating PFPID: DISABLE intent exists, PFPID absent, PF Disabled
    setup_sandbox t21a
    echo "Disabled" > "$MOCK_PFCTL_STATE_FILE"
    rm -f "$PFPID"
    printf 'DISABLE\n' > "${PFPID}.intent"
    run_pfctl_off || return 1
    [ "$(pf_state)" = "Disabled" ] \
        && [ -f "$PFPID" ] \
        && [ ! -e "${PFPID}.intent" ] \
        && grep -q '\[RES:RECOVERED\]' "$LOG" || return 1

    # (b) Crash after writing ENABLE intent before pfctl -e completed: ENABLE intent exists, PF still Disabled
    setup_sandbox t21b
    echo "Disabled" > "$MOCK_PFCTL_STATE_FILE"
    echo "1234" > "$PFPID"
    printf 'ENABLE\n' > "${PFPID}.intent"
    run_pfctl_off || return 1
    [ "$(pf_state)" = "Enabled" ] \
        && [ ! -e "$PFPID" ] \
        && [ ! -e "${PFPID}.intent" ] \
        && grep -q -- '-e' "$PFCTL_LOG" \
        && grep -q '\[RES:RECOVERED\]' "$LOG"
}

# A context without PFCTL (or with an empty value) must never switch the firewall:
# neither disable an Enabled PF nor enable a Disabled one, and keep an existing marker.
t22() {
    setup_sandbox t22
    for body in 'SET_HOSTNAME="no-pfctl-host"' 'PFCTL=""'; do
        printf '%s\n' "$body" > "$d/mnt/context.sh"
        for state in Enabled Disabled; do
            echo "$state" > "$MOCK_PFCTL_STATE_FILE"; rm -f "$PFPID"; : > "$PFCTL_LOG"
            run_sandbox || return 1
            [ "$(pf_state)" = "$state" ] && [ ! -e "$PFPID" ] \
                && ! grep -Eq -- '(^| )-(d|e)( |$)' "$PFCTL_LOG" || return 1
        done
    done
    # an earlier PFCTL=NO intent stays until the context says YES
    echo Disabled > "$MOCK_PFCTL_STATE_FILE"; printf '1\n' > "$PFPID"; : > "$PFCTL_LOG"
    run_sandbox || return 1
    [ "$(pf_state)" = "Disabled" ] && [ -f "$PFPID" ] && ! grep -Eq -- '(^| )-(d|e)( |$)' "$PFCTL_LOG"
}

# run_case() and skip_case() come from lib_common.sh. The cases share state, so they run one by one.
# shellcheck disable=SC2034 # Read by run_case() in lib_common.sh.
PFCTX_CASE_JOBS=1

run_case 1  "reload-iface.sh: PFCTL=NO/0 отключает PF и создаёт pfctlcontext.pid" t01
run_case 2  "reload-iface.sh: PFCTL=NO при уже отключённом PF не перезаписывает PID" t02
run_case 3  "reload-iface.sh: PFCTL=YES/1 удаляет PID и включает PF" t03
run_case 4  "reload-iface.sh: PFCTL=YES при уже включённом PF без лишних действий" t04
run_case 5  "reload-iface.sh: сохранение исходной семантики неизвестного значения PFCTL" t05
run_case 6  "reload-iface.sh: ошибка pfctl -s info не даёт ложного успеха" t06
run_case 7  "reload-iface.sh: невалидный вывод pfctl -s info отклоняется" t07
run_case 8  "reload-iface.sh: ошибка pfctl -d не создаёт PID и не пишет ложный успех" t08
run_case 9  "reload-iface.sh: пост-проверка выявляет несработавший pfctl -d" t09
run_case 10 "reload-iface.sh: ошибка и несработавший pfctl -e обрабатываются корректно" t10
run_case 11 "reload-iface.sh: отказ при директории вместо pfctlcontext.pid" t11
run_case 12 "pfctl_off: штатная работа (нет PID, Disabled, Enabled)" t12
run_case 13 "pfctl_off: обработка ошибок pfctl -s info и pfctl -d без ложного лога" t13
run_case 14 "pfctl_off: отказ при симлинке pfctlcontext.pid" t14
run_case 15 "Отсутствие гонки cron pfctl_off с активным ContextOnly (PFCTL=NO->YES)" t15
run_case 16 "Перепроверка PID под блокировкой и защита PFCTX_PF_PID_FILE в context.sh" t16
run_case 17 "Прерывание pfctl_off по SIGTERM под блокировкой не вызывает pfctl -d" t17
run_case 18 "D-06: при сбое pfctl -e маркер pfctlcontext.pid сохраняется (без рассинхронизации)" t18
run_case 19 "D-06: при симлинке или ошибке записи PID состояние PF не остаётся отключённым" t19
run_case 20 "D-06: аварийная точка между pfctl -e и удалением PID (intent ENABLE защищает от cron pfctl_off)" t20
run_case 21 "D-06: восстановление после SIGKILL между pfctl -d и PID (DISABLE intent) и незавершённого ENABLE intent" t21
run_case 22 "Без PFCTL или с пустым значением состояние PF и маркер не меняются" t22

echo "SUMMARY: PASS=$PASS_COUNT FAIL=$FAIL_COUNT SKIP=$SKIP_COUNT"
[ "$FAIL_COUNT" -eq 0 ]
