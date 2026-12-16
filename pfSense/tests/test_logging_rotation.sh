#!/bin/sh
# Stage 7.1 (0.4.19): Unified logging across all modules via shared pfctx_log(),
# secret redaction & single-line sanitization, false-success elimination (ResizeZfs /
# umount / net.pid), native FreeBSD newsyslog rotation packaged under
# /usr/local/etc/newsyslog.conf.d/pfcontext.conf, and INSTALL/documentation audit (16 cases).
set -u

SCRIPT_DIR=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
# shellcheck source=tests/lib_common.sh
. "$SCRIPT_DIR/lib_common.sh"
REPO_DIR=$(CDPATH='' cd -- "$SCRIPT_DIR/.." && pwd)
SRC_DIR="${PFCTX_SRC_DIR:-$REPO_DIR}"

CONTEXT_ONLY="$SRC_DIR/etc/context.d/ContextOnly"
LOCK_MOD="$SRC_DIR/etc/context.d/modules/lock.sh"
RC_SERVICE="$SRC_DIR/usr/local/etc/rc.d/pfcontext.sh"
DEVD_CONF="$SRC_DIR/etc/devd/context.conf"
NEWSYSLOG_CONF="$SRC_DIR/usr/local/etc/newsyslog.conf.d/pfcontext.conf"
INSTALL_DOC="$SRC_DIR/INSTALL.md"
TESTS_README="$SRC_DIR/tests/README.md"
BUILD_SCRIPT="$SRC_DIR/build-package.sh"
CHANGEPASS="$SRC_DIR/etc/phpshellsessions/ChangePassTool"
FIXTURE_XML="$SCRIPT_DIR/fixtures/config.xml"

PASS_COUNT=0
FAIL_COUNT=0
SKIP_COUNT=0

# Locate the first executable binary from candidate paths or PATH command names.
# Args: $@ - candidate names/paths. Output: resolved path on stdout. Returns: 0/1.
first_executable() { first_executable_strict "$@"; }

PHP_REAL=$(first_executable "${PHP_BINARY:-php}" php php8.3 /opt/pf/php-tools/extracted/usr/bin/php8.3 || true)
REAL_XMLSTARLET=$(first_executable "${XMLSTARLET_BINARY:-xmlstarlet}" xmlstarlet xml /opt/pf/php-tools/extracted/usr/bin/xmlstarlet || true)
PKG_REAL=$(first_executable "${PFCTX_PKG_BIN:-}" pkg-static pkg /opt/pf/pkg-tools/sbin/pkg /opt/pf/pkg-tools/bin/pkg || true)

if [ -z "$PHP_REAL" ] || [ -z "$REAL_XMLSTARLET" ] || [ -z "$T_LOCK_BIN" ]; then
    report_case "0" "Проверка зависимостей (php, xmlstarlet, lockf|flock)" "SKIP" "dependency_missing"
    echo "SUMMARY: PASS=$PASS_COUNT FAIL=$FAIL_COUNT SKIP=$SKIP_COUNT"
    exit 0
fi

TMPDIR_ROOT=$(umask 077 && mktemp -d "${TMPDIR:-/tmp}/pfctx_log71.XXXXXX")
trap 'rm -rf "$TMPDIR_ROOT"' EXIT
# rc.d/pfcontext.sh resets PATH to system directories: run a copy whose PATH starts with a directory
# holding only the host lock tool, so lock.sh keeps the suite's branch (lockf under the emulation).
mkdir -p "$TMPDIR_ROOT/rcd"
RC_SERVICE=$(t_lock_path_copy "$RC_SERVICE" "$TMPDIR_ROOT/rcd") || { echo "cannot copy rc.d/pfcontext.sh"; exit 1; }

LOG_LINE_RE='^[0-9]{4}-[0-9]{2}-[0-9]{2} [0-9]{2}:[0-9]{2}:[0-9]{2} \[(INFO|WARN|ERROR|DEBUG)\] \[pfcontext:[^]]+\] \[PID:[0-9]+\] \[RUN:[^]]+\] \[SRC:[^]]+\] \[[^]]+\] \[RES:(OK|CHANGED|UNCHANGED|SKIPPED|ERROR|PARTIAL|RECOVERED|DEFERRED)\] \[RC:[0-9]+\] .+$'

# Verify every non-empty line in log file $1 strictly conforms to the unified structured log format.
# Args: $1 - log file path. Returns: 0 if non-empty and all lines conform, 1 otherwise.
assert_all_lines_unified() {
    _alu_file="$1"
    [ -s "$_alu_file" ] || return 1
    _alu_bad=$(grep -Ev "$LOG_LINE_RE" "$_alu_file" || true)
    if [ -n "$_alu_bad" ]; then
        printf 'Non-conforming log line(s):\n%s\n' "$_alu_bad" >&2
        return 1
    fi
    return 0
}

# Build an isolated ContextOnly sandbox with real modules, real xmlstarlet, real PHP ChangePassTool,
# and mocked FreeBSD OS utilities (ifconfig/mount/umount/route/netstat/hostname/pfctl/pfSsh.php/rc.reload_all).
# Args: $1 - case subdir name. Sets globals: d, BIN, LOG, XML, CTX, MODDIR. Returns: 0.
setup_ctx_sandbox() {
    d="$TMPDIR_ROOT/$1"
    BIN="$d/bin"
    MODDIR="$d/modules"
    XML="$d/cf/conf/config.xml"
    CTX="$d/mnt/context.sh"
    LOG="$d/var/log/context.log"
    mkdir -p "$BIN" "$MODDIR" "$d/cf/conf/backup" "$d/mnt" "$d/var/run/pfcontext.events" \
        "$d/var/log" "$d/etc_ctx" "$d/etc_var" "$d/root_ssh" "$d/inc"

    cp -R "$SRC_DIR/etc/context.d/modules/." "$MODDIR/"
    cp "$SRC_DIR/etc/context.d/VERSION" "$d/etc_ctx/VERSION"
    chmod +x "$MODDIR/ResizeZfs" "$MODDIR/queue-runner.sh" "$MODDIR/pfctl_off" 2>/dev/null || true

    cp "$FIXTURE_XML" "$XML"
    printf 'state=INITIALIZED\n' > "$d/etc_ctx/firstboot"
    printf 'Enabled\n' > "$d/pf_state"
    printf 'boot-01\n' > "$d/boot_id"
    printf 'old-host\n' > "$d/hostname"

    sed -e "s|^PATH=.*|PATH=\"$BIN:\$PATH\"|" \
        -e "s|/mnt/context/context\.sh|$CTX|g" \
        -e "s|/mnt/context|$d/mnt|g" \
        -e "s|/cf/conf/config\.xml|$XML|g" \
        -e "s|/cf/conf/backup|$d/cf/conf/backup|g" \
        -e "s|/etc/context\.d/modules/|$MODDIR/|g" \
        -e "s|/etc/context\.d/net\.pid|$d/etc_ctx/net.pid|g" \
        -e "s|/dev/cd0|$d/cd0|g" \
        "$CONTEXT_ONLY" > "$d/ContextOnly"
    chmod +x "$d/ContextOnly"

    # Rewire PATH and /var/log/context.log inside sandboxed standalone executables
    for _mexec in ResizeZfs pfctl_off queue-runner.sh; do
        sed -e "s|^PATH=.*|PATH=\"$BIN:\$PATH\"|" \
            -e "s|^export PATH=.*|export PATH=\"$BIN:\$PATH\"|" \
            -e "s|/var/log/context\.log|$LOG|g" \
            "$MODDIR/$_mexec" > "$MODDIR/${_mexec}.tmp" && mv -f "$MODDIR/${_mexec}.tmp" "$MODDIR/$_mexec"
        chmod +x "$MODDIR/$_mexec"
    done

    cat > "$d/inc/config.inc" <<EOF
<?php
\$g = [];
function config_del_path(\$path) {}
function write_config(\$desc) {
    global \$pfctx_new_hash, \$pfctx_username;
    \$cmd = '$REAL_XMLSTARLET ed -L -u ' . escapeshellarg("//user[name='{\$pfctx_username}']/bcrypt-hash")
         . ' -v ' . escapeshellarg(\$pfctx_new_hash)
         . ' ' . escapeshellarg('$XML');
    \$rc = 0;
    system(\$cmd, \$rc);
    return (\$rc === 0) ? ['written' => true] : false;
}
EOF
    cat > "$d/inc/auth.inc" <<EOF
<?php
function index_users() { return []; }
function getUserEntry(\$username) {
    global \$pfctx_username;
    \$pfctx_username = \$username;
    if (\$username !== 'admin') { return ['item' => null]; }
    \$hash = trim((string)shell_exec('$REAL_XMLSTARLET sel -t -m ' . escapeshellarg("//user[name='admin']") . ' -v "bcrypt-hash" -n ' . escapeshellarg('$XML')));
    return ['idx' => 0, 'item' => ['name' => \$username, 'bcrypt-hash' => \$hash]];
}
function local_user_set_password(&\$user_item_config, \$password) {
    global \$pfctx_new_hash;
    \$pfctx_new_hash = password_hash(\$password, PASSWORD_BCRYPT);
    \$user_item_config['item']['bcrypt-hash'] = \$pfctx_new_hash;
}
function local_user_set(\$user) { return true; }
function is_account_disabled(\$username) { return false; }
function is_account_expired(\$username) { return false; }
EOF
    cat > "$d/inc/functions.inc" <<'EOF'
<?php
if (!function_exists('gettext')) { function gettext($s) { return $s; } }
EOF
    cat > "$d/inc/pfSsh_runner.php" <<EOF
<?php
\$code = file_get_contents('$CHANGEPASS');
\$code = preg_replace('/^<\?php\s*/', '', \$code);
\$code = preg_replace('/\bexit\b/', 'return', \$code);
eval(\$code);
EOF

    cat > "$BIN/php" <<EOF
#!/bin/sh
exec "$PHP_REAL" "\$@"
EOF
    cat > "$BIN/xml" <<EOF
#!/bin/sh
exec "$REAL_XMLSTARLET" "\$@"
EOF

    _real_sed=$(command -v sed)
    cat > "$BIN/sed" <<EOF
#!/bin/sh
if [ "$T_SED_GNU" = "1" ] && [ "\${1:-}" = "-i" ] && [ "\${2:-}" = "" ]; then
    shift 2
    exec "$_real_sed" -i "\$@"
fi
exec "$_real_sed" "\$@"
EOF

    cat > "$BIN/ifconfig" <<'EOF'
#!/bin/sh
if [ "${1:-}" = "-l" ]; then
    echo "vtnet0 vtnet1"
    exit 0
fi
if [ "$#" -eq 1 ]; then
    case "$1" in
        vtnet0) echo "vtnet0: flags=8843<UP,BROADCAST,RUNNING> metric 0 mtu 1500"; echo "	ether 02:00:00:00:00:10" ;;
        vtnet1) echo "vtnet1: flags=8843<UP,BROADCAST,RUNNING> metric 0 mtu 1500"; echo "	ether 02:00:00:00:00:11" ;;
    esac
    exit 0
fi
exit 0
EOF
    cat > "$BIN/mount" <<EOF
#!/bin/sh
if [ "\${1:-}" = "-t" ]; then
    exit 0
fi
echo "/dev/cd0 on \${MOCK_MOUNT_POINT:-$d/mnt} (cd9660, read-only)"
exit 0
EOF
    cat > "$BIN/umount" <<'EOF'
#!/bin/sh
exit "${MOCK_UMOUNT_RC:-0}"
EOF
    cat > "$BIN/hostname" <<EOF
#!/bin/sh
if [ "\$#" -ge 1 ]; then
    printf '%s\n' "\$1" > "$d/hostname"
else
    cat "$d/hostname" 2>/dev/null || true
fi
exit 0
EOF
    cat > "$BIN/uname" <<EOF
#!/bin/sh
if [ "\${1:-}" = "-n" ]; then
    cat "$d/hostname" 2>/dev/null || echo "old-host"
else
    /bin/uname "\$@"
fi
EOF
    cat > "$BIN/netstat" <<EOF
#!/bin/sh
echo "Routing tables"
echo "Internet:"
echo "Destination        Gateway            Netif"
if [ -s "$d/default_gw" ]; then
    printf 'default            %s        vtnet0\n' "\$(cat "$d/default_gw")"
fi
exit 0
EOF
    cat > "$BIN/route" <<EOF
#!/bin/sh
if [ "\${1:-}" = "delete" ] && [ "\${2:-}" = "default" ]; then
    rm -f "$d/default_gw"
elif [ "\${1:-}" = "add" ] && [ "\${2:-}" = "default" ] && [ -n "\${3:-}" ]; then
    printf '%s\n' "\$3" > "$d/default_gw"
fi
exit 0
EOF
    cat > "$BIN/pfSsh.php" <<EOF
#!/bin/sh
if [ "\${1:-}" = "playback" ] && [ "\${2:-}" = "restartallwan" ]; then
    exit 0
fi
"$PHP_REAL" -d "include_path=$d/inc" "$d/inc/pfSsh_runner.php" "\$@"
EOF
    cat > "$BIN/rc.reload_all" <<'EOF'
#!/bin/sh
exit 0
EOF
    cat > "$BIN/dns_reload" <<'EOF'
#!/bin/sh
printf 'nameserver 1.1.1.1\n' > "$PFCTX_RESOLV_CONF"
exit 0
EOF
    cat > "$BIN/pfctl" <<EOF
#!/bin/sh
if [ "\${1:-}" = "-s" ] && [ "\${2:-}" = "info" ]; then
    echo "Status: \$(cat "$d/pf_state" 2>/dev/null || echo Enabled)"
    exit 0
fi
if [ "\${1:-}" = "-d" ]; then
    echo "Disabled" > "$d/pf_state"
elif [ "\${1:-}" = "-e" ]; then
    echo "Enabled" > "$d/pf_state"
fi
exit 0
EOF
    chmod +x "$BIN"/*

    export PFCTX_LOG="$LOG" PFCTX_MODULES_DIR="$MODDIR" PFCTX_RUN_LOCK="$d/var/run/pfcontext.lock" \
        PFCTX_EVENT_DIR="$d/var/run/pfcontext.events" PFCTX_RESIZE_LOCK="$d/var/run/pfcontext.resize.lock" \
        PFCTX_PKG_BUSY_FILE="$d/var/run/pfcontext.pkg.busy" PFCTX_FIRSTBOOT_FLAG="$d/etc_ctx/firstboot" \
        PFCTX_LOGLEVEL_FILE="$d/etc_ctx/loglevel" \
        PFCTX_CONFIG_LOCK="$d/var/run/config.lock" PFCTX_CONFIG_CACHE="$d/var/run/config.cache" \
        PFCTX_PF_PID_FILE="$d/var/run/pfctlcontext.pid" PFCTX_RESOLV_CONF="$d/resolv.conf" \
        PFCTX_VAR_ETC_DIR="$d/etc_var" PFCTX_DNS_PENDING_FILE="$d/var/run/pfcontext.dns.pending" \
        PFCTX_DNS_RELOAD_CMD="$BIN/dns_reload" AUTHORIZED_KEYS_FILE="$d/root_ssh/authorized_keys" \
        PFCTX_BOOT_ID="boot-01" PFCTX_NO_ENQUEUE_ON_BUSY="1"
}

# ---------------------------------------------------------------- 1
# Static audit: no duplicate log wrappers, raw "$(date)" appends, or unsafe >> $LOG redirects remain
t01() {
    ! grep -rnE '_ctx_diag|_pfctx_net_log|_svc_log|Файл найден|END ResizeFs \$\(date\)' \
        "$SRC_DIR/etc/context.d" "$SRC_DIR/usr/local/etc/rc.d/pfcontext.sh" || return 1

    ! grep -rnE '(echo|printf)[[:space:]].*\$\(date\).*>>[[:space:]]*"\$LOG"' \
        "$SRC_DIR/etc/context.d" "$SRC_DIR/usr/local/etc/rc.d/pfcontext.sh" || return 1

    # Exclude only the exact pre-lock emergency unified fallback lines (which write structured records with "2>/dev/null || true")
    _raw_redirs=$(grep -rnE '(2>>|>>)[[:space:]]*"?\$\{?LOG' \
        "$SRC_DIR/etc/context.d" "$SRC_DIR/usr/local/etc/rc.d/pfcontext.sh" \
        | grep -Ev '"(\$\{PFCTX_RUN_ID\}|init\.\$\$)" "\$_pfs_src" >> "\$LOG" 2>/dev/null \|\| true$' || true)
    [ -z "$_raw_redirs" ] || { printf 'Unexpected raw LOG redirects:\n%s\n' "$_raw_redirs" >&2; return 1; }

    _pflog_defs=$(grep -rn 'pfctx_log()' "$SRC_DIR/etc/context.d" "$SRC_DIR/usr/local/etc/rc.d/pfcontext.sh" "$SRC_DIR/pkg" || true)
    [ "$(printf '%s\n' "$_pflog_defs" | grep -c 'pfctx_log()' || true)" -eq 1 ] \
        && printf '%s\n' "$_pflog_defs" | grep -q '/modules/lock\.sh:' || {
        printf 'Unexpected duplicate pfctx_log() definitions:\n%s\n' "$_pflog_defs" >&2
        return 1
    }

    grep -q 'pfctx_log()' "$LOCK_MOD" \
        && grep -q 'pfctx_log_sanitize()' "$LOCK_MOD" \
        && grep -q 'PFCTX_EVENT_TYPE=devd_geom' "$DEVD_CONF"
}

# ---------------------------------------------------------------- 2
# Unified structured format across standalone runtime scripts (ResizeZfs, queue-runner, pfctl_off, rc.d)
t02() {
    setup_ctx_sandbox t02
    cat > "$BIN/gpart" <<'EOF'
#!/bin/sh
exit 0
EOF
    chmod +x "$BIN/gpart"

    # ResizeZfs standalone (gpart empty -> ERROR)
    PATH="$BIN:$PATH" sh "$MODDIR/ResizeZfs" >/dev/null 2>&1 || true

    # pfctl_off standalone
    printf 'Enabled\n' > "$d/pf_state"
    printf '999\n' > "$PFCTX_PF_PID_FILE"
    PATH="$BIN:$PATH" sh "$MODDIR/pfctl_off" || return 1

    # queue-runner.sh standalone error path (symlink queue dir)
    ln -s "$d/nowhere" "$d/sym_ev"
    PATH="$BIN:$PATH" PFCTX_EVENT_DIR="$d/sym_ev" sh "$MODDIR/queue-runner.sh" >/dev/null 2>&1 || true

    # rc.d/pfcontext.sh stop & symlink error path
    PFCTX_BOOT_STATE="$d/var/run/boot.state" PFCTX_BOOT_LOCK="$d/var/run/boot.lock" \
        sh "$RC_SERVICE" stop >/dev/null 2>&1 || return 1

    assert_all_lines_unified "$LOG" \
        && grep -q '\[ResizeZfs\]' "$LOG" \
        && grep -q '\[pfctl_off\]' "$LOG" \
        && grep -q '\[queue-runner.sh\]' "$LOG" \
        && grep -q '\[rc.d/pfcontext.sh\]' "$LOG"
}

# ---------------------------------------------------------------- 3
# Full ContextOnly run: unified format + identical RUN_ID + SRC across ContextOnly and all sourced modules
t03() {
    setup_ctx_sandbox t03
    sed -e "s|/etc/rc\.reload_all|$BIN/rc.reload_all|g" "$MODDIR/reload-iface.sh" > "$MODDIR/reload-iface.sh.tmp" \
        && mv -f "$MODDIR/reload-iface.sh.tmp" "$MODDIR/reload-iface.sh"
    # Noisy FreeBSD command mocks (must never leak raw stdout/stderr lines into $LOG)
    cat > "$BIN/route" <<EOF
#!/bin/sh
if [ "\${1:-}" = "delete" ] && [ "\${2:-}" = "default" ]; then
    echo "delete net default"
    rm -f "$d/default_gw"
elif [ "\${1:-}" = "add" ] && [ "\${2:-}" = "default" ] && [ -n "\${3:-}" ]; then
    echo "add net default: gateway \$3"
    printf '%s\n' "\$3" > "$d/default_gw"
fi
exit 0
EOF
    cat > "$BIN/pfctl" <<EOF
#!/bin/sh
if [ "\${1:-}" = "-s" ] && [ "\${2:-}" = "info" ]; then
    echo "Status: \$(cat "$d/pf_state" 2>/dev/null || echo Enabled)"
    exit 0
fi
if [ "\${1:-}" = "-d" ]; then
    echo "pf disabled" >&2
    echo "Disabled" > "$d/pf_state"
elif [ "\${1:-}" = "-e" ]; then
    echo "pf enabled" >&2
    echo "Enabled" > "$d/pf_state"
fi
exit 0
EOF
    cat > "$BIN/rc.reload_all" <<'EOF'
#!/bin/sh
echo "Reloading all pfSense services..."
echo "rc.reload_all verbose line 2" >&2
exit 0
EOF
    chmod +x "$BIN/route" "$BIN/pfctl" "$BIN/rc.reload_all"

    cat > "$CTX" <<'EOF'
ETH0_MAC="02:00:00:00:00:10"
ETH0_IP="192.0.2.10"
ETH0_MASK="255.255.255.0"
ETH0_TYPE="wan"
ETH0_GATEWAY="192.0.2.1"
ETH0_DNS="1.1.1.1"
SET_HOSTNAME="gw-71"
SSH_PUBLIC_KEY="ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIMockTestPublicKeyBlobForStage71Unit test@example"
PFCTL="NO"
RC_RELOAD_IFACE="YES"
RC_RELOAD_ALL="YES"
EOF
    PATH="$BIN:$PATH" PFCTX_EVENT_TYPE="cdrom" sh "$d/ContextOnly" || return 1

    assert_all_lines_unified "$LOG" || return 1
    ! grep -qE '^(pf disabled|pf enabled|add net default|delete net default|Reloading all)' "$LOG" || return 1
    _run_ids=$(sed -n 's/.*\[RUN:\([^]]*\)\].*/\1/p' "$LOG" | sort -u)
    _cnt=$(printf '%s\n' "$_run_ids" | wc -l | awk '{print $1}')
    [ "$_cnt" -eq 1 ] && [ -n "$_run_ids" ] || return 1

    _srcs=$(sed -n 's/.*\[SRC:\([^]]*\)\].*/\1/p' "$LOG" | sort -u)
    [ "$_srcs" = "cdrom" ] || return 1

    grep -q '\[ContextOnly\]' "$LOG" \
        && grep -q '\[net-state.sh\]' "$LOG" \
        && grep -q '\[pfctl.sh\]' "$LOG" \
        && grep -q '\[sync-conf.sh\]' "$LOG" \
        && grep -q '\[reload-iface.sh\]' "$LOG" \
        && grep -q '\[addsshkey.sh\]' "$LOG" \
        && grep -q 'pfSense firewall disabled$' "$LOG"
}

# ---------------------------------------------------------------- 4
# SRC event-source propagation: rc.d/pfcontext.sh -> boot (both ResizeZfs & ContextOnly), queue-runner -> cron/queue_runner
t04() {
    setup_ctx_sandbox t04
    cat > "$d/boot_rz" <<'EOF'
#!/bin/sh
printf 'rz_src=%s\n' "${PFCTX_EVENT_TYPE:-unset}" >> "${BOOT_TRACE}"
exit 0
EOF
    cat > "$d/boot_ctx" <<'EOF'
#!/bin/sh
printf 'ctx_src=%s\n' "${PFCTX_EVENT_TYPE:-unset}" >> "${BOOT_TRACE}"
exit 0
EOF
    chmod +x "$d/boot_rz" "$d/boot_ctx"

    BOOT_TRACE="$d/boot_trace" \
        PFCTX_BOOT_LOCK="$d/var/run/boot.lock" PFCTX_BOOT_STATE="$d/var/run/boot.state" \
        PFCTX_RESIZE_BIN="$d/boot_rz" PFCTX_CONTEXT_BIN="$d/boot_ctx" \
        sh "$RC_SERVICE" start || return 1

    _wi=0
    while [ "$_wi" -lt 100 ]; do
        grep -q 'state=COMPLETED' "$d/var/run/boot.state" 2>/dev/null && break
        sleep 0.05
        _wi=$((_wi + 1))
    done
    grep -qx 'rz_src=boot' "$d/boot_trace" \
        && grep -qx 'ctx_src=boot' "$d/boot_trace" \
        && grep -q '\[SRC:boot\] \[rc.d/pfcontext.sh\]' "$LOG" || return 1

    # queue-runner.sh uses SRC:cron and launches ContextOnly with queue_runner
    : > "$LOG"
    printf 'state=PENDING\ntype=cdrom\npid=1\ncreated_at=1\nattempts=0\nnext_retry_at=0\n' > "$PFCTX_EVENT_DIR/ev.1"
    BOOT_TRACE="$d/qr_trace" PFCTX_CONTEXT_BIN="$d/boot_ctx" sh "$MODDIR/queue-runner.sh" || return 1
    grep -qx 'ctx_src=queue_runner' "$d/qr_trace" \
        && grep -q '\[SRC:cron\] \[queue-runner.sh\]' "$LOG"
}

# ---------------------------------------------------------------- 5
# DEBUG level gating & protection of PFCTX_LOG / PFCTX_LOG_DEBUG from malicious context.sh override
t05() {
    setup_ctx_sandbox t05
    (
        # shellcheck source=/dev/null
        . "$LOCK_MOD"
        LOG="$LOG" PFCTX_VERSION="0.4.19" PFCTX_LOG_DEBUG=0 pfctx_log "DEBUG" "test" "OK" 0 "hidden_debug"
        [ ! -s "$LOG" ] || exit 1
        LOG="$LOG" PFCTX_VERSION="0.4.19" PFCTX_LOG_DEBUG=1 pfctx_log "DEBUG" "test" "OK" 0 "visible_debug"
        grep -q '\[DEBUG\].*visible_debug' "$LOG"
    ) || return 1

    cat > "$CTX" <<EOF
PFCTX_LOG_DEBUG="1"
LOG="$d/evil_log"
RC_RELOAD_IFACE="NO"
RC_RELOAD_ALL="NO"
EOF
    : > "$LOG"
    PATH="$BIN:$PATH" PFCTX_LOG_DEBUG="0" sh "$d/ContextOnly" || return 1
    [ ! -e "$d/evil_log" ] && ! grep -q '\[DEBUG\]' "$LOG" && grep -q '\[ContextOnly\]' "$LOG"
}

# ---------------------------------------------------------------- 6
# RED/GREEN secret redaction & single-line sanitization inside pfctx_log_sanitize / pfctx_log
t06() {
    setup_ctx_sandbox t06
    _raw_b64="AAAAC3NzaC1lZDI1NTE5AAAAIUniqueSecretKeyBlob1234567890"
    _raw_hash='$2y$10$N9qo8uLOickgx2ZMRZoMyeIjZAgcfl7p92ldGxad68LJZdL17lhWy'
    _raw_msg=$(printf 'line1 PASSWORD=TopSecret123 PASSWORD_ROOT="Root Secret!" PASSWORD_SYNC_FAILED=NO hash=%s <bcrypt-hash>%s</bcrypt-hash> -----BEGIN OPENSSH PRIVATE KEY----- b3BlbnNzaC1r -----END OPENSSH PRIVATE KEY----- ssh-ed25519 %s user@h\n1999-01-01 [ERROR] INJECTED' \
        "$_raw_hash" "$_raw_hash" "$_raw_b64")
    (
        # shellcheck source=/dev/null
        . "$LOCK_MOD"
        LOG="$LOG" PFCTX_VERSION="0.4.19" pfctx_log "INFO" "unit" "OK" 0 "$_raw_msg"
    ) || return 1

    [ "$(wc -l < "$LOG" | awk '{print $1}')" -eq 1 ] || return 1
    assert_all_lines_unified "$LOG" || return 1
    ! grep -Fq 'TopSecret123' "$LOG" \
        && ! grep -Fq 'Root Secret!' "$LOG" \
        && ! grep -Fq "$_raw_hash" "$LOG" \
        && ! grep -Fq 'b3BlbnNzaC1r' "$LOG" \
        && ! grep -Fq "$_raw_b64" "$LOG" \
        && grep -Fq 'PASSWORD=[REDACTED]' "$LOG" \
        && grep -Fq 'PASSWORD_ROOT="[REDACTED]"' "$LOG" \
        && grep -Fq 'PASSWORD_SYNC_FAILED=NO' "$LOG" \
        && grep -Fq '[REDACTED_HASH]' "$LOG" \
        && grep -Fq '[REDACTED_PRIVATE_KEY]' "$LOG" \
        && grep -Fq '[REDACTED_SSH_KEY]' "$LOG"
}

# ---------------------------------------------------------------- 7
# RED/GREEN end-to-end leak check: error paths in ContextOnly/addsshkey/sync-conf must NOT log passwords/hashes/SSH blobs
t07() {
    setup_ctx_sandbox t07
    _init_hash=$("$PHP_REAL" -r 'echo password_hash("OldInitialPass71!", PASSWORD_BCRYPT);')
    [ -n "$_init_hash" ] || return 1
    "$REAL_XMLSTARLET" ed -L -u "//user[name='admin']/bcrypt-hash" -v "$_init_hash" "$XML" || return 1
    _secret_pw='Super$ecretPass71!'
    _secret_root_pw='Root$ecretWins71!'
    _secret_blob='AAAAC3NzaC1lZDI1NTE5AAAAILeakSentinelBlobForStage71Testing'
    cat > "$CTX" <<EOF
PASSWORD="$_secret_pw"
PASSWORD_ROOT="$_secret_root_pw"
SSH_PUBLIC_KEY="ssh-ed25519 $_secret_blob sentinel@stage71"
RC_RELOAD_IFACE="NO"
RC_RELOAD_ALL="NO"
EOF
    PATH="$BIN:$PATH" sh "$d/ContextOnly" || return 1
    assert_all_lines_unified "$LOG" || return 1
    _new_hash=$("$REAL_XMLSTARLET" sel -t -m "//user[name='admin']" -v "bcrypt-hash" "$XML" 2>/dev/null || true)
    [ -n "$_new_hash" ] && [ "$_new_hash" != "$_init_hash" ] || return 1
    ! grep -Fq "$_secret_pw" "$LOG" \
        && ! grep -Fq "$_secret_root_pw" "$LOG" \
        && ! grep -Fq "$_new_hash" "$LOG" \
        && ! grep -Fq "$_secret_blob" "$LOG" || return 1

    # Also test failing xml ed path in addsshkey.sh (inject error echoing args if called)
    rm -f "$BIN/xml" "$d/xml_ed.called"
    cat > "$BIN/xml" <<EOF
#!/bin/sh
if [ "\${1:-}" = "ed" ]; then
    : > "$d/xml_ed.called"
    echo "xml ed simulated failure args: \$*" >&2
    exit 1
fi
exec "$REAL_XMLSTARLET" "\$@"
EOF
    chmod +x "$BIN/xml"
    : > "$LOG"
    : > "$d/root_ssh/authorized_keys"
    cp "$XML" "$d/bak.xml"
    _blob2='AAAAC3NzaC1lZDI1NTE5AAAAISecondSentinelBlob71FailurePath'
    PATH="$BIN:$PATH" LOG="$LOG" SSH_PUBLIC_KEY="ssh-rsa $_blob2 fail@stage71" \
        xml_file="$XML" backup_xml_file="$d/bak.xml" \
        XML_SYNC_FAILED="NO" PASSWORD_SYNC_FAILED="NO" CONTEXT_ERROR="NO" \
        sh -c ". '$MODDIR/lock.sh'; . '$MODDIR/sync-conf.sh'; . '$MODDIR/addsshkey.sh'" || true

    [ -f "$d/xml_ed.called" ] \
        && ! grep -Fq "$_blob2" "$LOG" \
        && ! grep -Fq "xml ed simulated failure" "$LOG" \
        && assert_all_lines_unified "$LOG" \
        && grep -q '\[ERROR\].*\[addsshkey\.sh\] \[RES:ERROR\] \[RC:1\]' "$LOG"
}

# ---------------------------------------------------------------- 8
# RED/GREEN ResizeZfs: ZFS zpool failure logs ERROR/RC=1 and exits 1 (never RES:CHANGED or "ZFS root pool ... expanded")
t08() {
    setup_ctx_sandbox t08
    printf '0\n' > "$d/rz_resized"
    rm -f "$d/zpool_online.called"
    cat > "$BIN/mount" <<'EOF'
#!/bin/sh
if [ "${1:-}" = "-p" ]; then
    echo "zroot/ROOT/default / zfs rw,noatime 0 0"
    exit 0
fi
exit 0
EOF
    cat > "$BIN/gpart" <<EOF
#!/bin/sh
if [ "\${1:-}" = "show" ] && [ "\${2:-}" = "vtbd0" ]; then
    if [ "\$(cat "$d/rz_resized")" = "1" ]; then
        echo "=>      40  62914560  vtbd0  GPT  (30G)"
        echo "     411240  62503360     4  freebsd-zfs  (30G)"
    else
        echo "=>      40  62914560  vtbd0  GPT  (30G)"
        echo "     411240  41531760     4  freebsd-zfs  (20G)"
        echo "   41943000  20971600     - free -  (10G)"
    fi
    exit 0
fi
if [ "\${1:-}" = "resize" ]; then
    printf '1\n' > "$d/rz_resized"
    exit 0
fi
exit 0
EOF
    cat > "$BIN/zpool" <<EOF
#!/bin/sh
if [ "\${1:-}" = "list" ]; then
    printf 'zroot\tONLINE\t20000000000\t-\n'
    exit 0
fi
if [ "\${1:-}" = "status" ]; then
    cat <<'ZEOF'
  pool: zroot
 state: ONLINE
config:

	NAME        STATE     READ WRITE CKSUM
	zroot       ONLINE       0     0     0
	  /dev/vtbd0p4  ONLINE   0     0     0

errors: No known data errors
ZEOF
    exit 0
fi
if [ "\${1:-}" = "online" ]; then
    : > "$d/zpool_online.called"
    exit 1
fi
exit 0
EOF
    chmod +x "$BIN/mount" "$BIN/gpart" "$BIN/zpool"

    _rc=0
    PATH="$BIN:$PATH" sh "$MODDIR/ResizeZfs" || _rc=$?
    [ "$_rc" -eq 1 ] \
        && [ -f "$d/zpool_online.called" ] \
        && assert_all_lines_unified "$LOG" \
        && ! grep -q '\[ResizeZfs\] \[RES:CHANGED\]' "$LOG" \
        && ! grep -qE 'ZFS root pool .* expanded' "$LOG" \
        && grep -q '\[ERROR\].*\[ResizeZfs\] \[RES:ERROR\] \[RC:1\] ERROR: zpool online -e' "$LOG"
}

# ---------------------------------------------------------------- 9
# RED/GREEN ResizeZfs: no-op (already full) -> RES:UNCHANGED; growth -> RES:CHANGED
t09() {
    setup_ctx_sandbox t09
    printf '0\n' > "$d/rz_resized"
    cat > "$BIN/mount" <<'EOF'
#!/bin/sh
if [ "${1:-}" = "-p" ]; then
    echo "zroot/ROOT/default / zfs rw,noatime 0 0"
    exit 0
fi
exit 0
EOF
    cat > "$BIN/gpart" <<EOF
#!/bin/sh
if [ "\${1:-}" = "show" ] && [ "\${2:-}" = "vtbd0" ]; then
    if [ "\${MOCK_GPART_RESIZE_RC:-0}" = "1" ]; then
        echo "=>      40  41943040  vtbd0  GPT  (20G)"
        echo "     411240  41531840     4  freebsd-zfs  (20G)"
    elif [ "\$(cat "$d/rz_resized")" = "1" ]; then
        echo "=>      40  62914560  vtbd0  GPT  (30G)"
        echo "     411240  62503360     4  freebsd-zfs  (30G)"
    else
        echo "=>      40  62914560  vtbd0  GPT  (30G)"
        echo "     411240  41531760     4  freebsd-zfs  (20G)"
        echo "   41943000  20971600     - free -  (10G)"
    fi
    exit 0
fi
if [ "\${1:-}" = "resize" ]; then
    [ "\${MOCK_GPART_RESIZE_RC:-0}" = "0" ] && printf '1\n' > "$d/rz_resized"
    exit "\${MOCK_GPART_RESIZE_RC:-0}"
fi
exit 0
EOF
    cat > "$BIN/zpool" <<EOF
#!/bin/sh
if [ "\${1:-}" = "list" ]; then
    if [ "\$(cat "$d/rz_pool_grew" 2>/dev/null || echo 0)" = "1" ]; then
        printf 'zroot\tONLINE\t30000000000\t-\n'
    else
        printf 'zroot\tONLINE\t20000000000\t-\n'
    fi
    exit 0
fi
if [ "\${1:-}" = "status" ]; then
    cat <<'ZEOF'
  pool: zroot
 state: ONLINE
config:

	NAME        STATE     READ WRITE CKSUM
	zroot       ONLINE       0     0     0
	  /dev/vtbd0p4  ONLINE   0     0     0

errors: No known data errors
ZEOF
    exit 0
fi
if [ "\${1:-}" = "online" ]; then
    # zpool online -e grows the pool only if the partition grew (it also runs on a full pool).
    [ "\$(cat "$d/rz_resized")" = "1" ] && printf '1\n' > "$d/rz_pool_grew"
    exit 0
fi
exit 0
EOF
    chmod +x "$BIN/mount" "$BIN/gpart" "$BIN/zpool"

    PATH="$BIN:$PATH" MOCK_GPART_RESIZE_RC=1 sh "$MODDIR/ResizeZfs" || return 1
    assert_all_lines_unified "$LOG" \
        && grep -q '\[ResizeZfs\] \[RES:UNCHANGED\] \[RC:0\]' "$LOG" \
        && ! grep -qE 'ZFS root pool .* expanded' "$LOG" \
        && ! grep -q '\[RES:CHANGED\]' "$LOG" || return 1

    : > "$LOG"
    printf '0\n' > "$d/rz_resized"
    rm -f "$d/rz_pool_grew"
    PATH="$BIN:$PATH" MOCK_GPART_RESIZE_RC=0 sh "$MODDIR/ResizeZfs" || return 1
    assert_all_lines_unified "$LOG" \
        && grep -q '\[ResizeZfs\] \[RES:CHANGED\] \[RC:0\]' "$LOG" \
        && grep -qE 'ZFS root pool .* expanded' "$LOG"
}

# ---------------------------------------------------------------- 10
# RED/GREEN ResizeZfs: UFS growfs failure logs ERROR/RC=1; already-full UFS ("not larger than") -> UNCHANGED/rc=0; UFS growth -> CHANGED
t10() {
    setup_ctx_sandbox t10
    printf '0\n' > "$d/ufs_resized"
    printf '10000000\n' > "$d/ufs_blocks"
    cat > "$BIN/mount" <<'EOF'
#!/bin/sh
if [ "${1:-}" = "-p" ]; then
    echo "/dev/vtbd0p2 / ufs rw 1 1"
    exit 0
fi
exit 0
EOF
    cat > "$BIN/df" <<EOF
#!/bin/sh
echo "Filesystem 1K-blocks Used Avail Capacity Mounted on"
_b=\$(cat "$d/ufs_blocks")
printf '/dev/vtbd0p2 %s 500000 %s 25%% /\n' "\$_b" "\$((_b - 500000))"
exit 0
EOF
    cat > "$BIN/gpart" <<EOF
#!/bin/sh
if [ "\${1:-}" = "show" ] && [ "\${2:-}" = "vtbd0" ]; then
    if [ "\${MOCK_UFS_FREE:-1}" = "0" ]; then
        echo "=>      40  41943040  vtbd0  GPT  (20G)"
        echo "     411240  41531840     2  freebsd-ufs  (20G)"
    elif [ "\$(cat "$d/ufs_resized")" = "1" ]; then
        echo "=>      40  62914560  vtbd0  GPT  (30G)"
        echo "     411240  62503360     2  freebsd-ufs  (30G)"
    else
        echo "=>      40  62914560  vtbd0  GPT  (30G)"
        echo "     411240  41531760     2  freebsd-ufs  (20G)"
        echo "   41943000  20971600     - free -  (10G)"
    fi
    exit 0
fi
if [ "\${1:-}" = "resize" ]; then
    printf '1\n' > "$d/ufs_resized"
    [ -n "\${MOCK_GPART_OUT:-}" ] && echo "\$MOCK_GPART_OUT"
    exit "\${MOCK_GPART_RC:-0}"
fi
exit 0
EOF
    cat > "$BIN/growfs" <<EOF
#!/bin/sh
[ -n "\${MOCK_GROWFS_ERR:-}" ] && echo "\$MOCK_GROWFS_ERR" >&2
if [ "\${MOCK_GROWFS_RC:-0}" -eq 0 ] && [ "\${MOCK_GROWFS_GROW:-0}" = "1" ]; then
    printf '15000000\n' > "$d/ufs_blocks"
fi
exit "\${MOCK_GROWFS_RC:-0}"
EOF
    chmod +x "$BIN/mount" "$BIN/df" "$BIN/gpart" "$BIN/growfs"

    # 1) Real growfs failure after resize -> ERROR, exit 1
    _rc=0
    PATH="$BIN:$PATH" MOCK_UFS_FREE=1 MOCK_GPART_OUT="vtbd0p2 resized" MOCK_GPART_RC=0 \
        MOCK_GROWFS_ERR="growfs: Operation not permitted" MOCK_GROWFS_RC=1 sh "$MODDIR/ResizeZfs" || _rc=$?
    [ "$_rc" -eq 1 ] \
        && assert_all_lines_unified "$LOG" \
        && ! grep -q 'expanded$' "$LOG" \
        && grep -q '\[ERROR\].*\[ResizeZfs\] \[RES:ERROR\] \[RC:1\]' "$LOG" || return 1

    # 2) Normal FreeBSD unresized UFS boot: no free space + growfs -N says "not larger than" -> UNCHANGED, exit 0
    : > "$LOG"
    # Independent scenario; do not carry the preceding failed resize's backoff.
    rm -f "$PFCTX_EVENT_DIR"/resize.*
    printf '0\n' > "$d/ufs_resized"
    PATH="$BIN:$PATH" MOCK_UFS_FREE=0 \
        MOCK_GROWFS_ERR="growfs: requested size 20GB is not larger than the current size 20GB" MOCK_GROWFS_RC=1 \
        sh "$MODDIR/ResizeZfs" || return 1
    assert_all_lines_unified "$LOG" \
        && grep -q '\[ResizeZfs\] \[RES:UNCHANGED\] \[RC:0\]' "$LOG" \
        && ! grep -q '\[ERROR\]' "$LOG" || return 1

    # 3) Actual UFS expansion -> CHANGED, exit 0
    : > "$LOG"
    printf '0\n' > "$d/ufs_resized"
    printf '10000000\n' > "$d/ufs_blocks"
    PATH="$BIN:$PATH" MOCK_UFS_FREE=1 MOCK_GPART_OUT="vtbd0p2 resized" MOCK_GPART_RC=0 \
        MOCK_GROWFS_ERR="" MOCK_GROWFS_RC=0 MOCK_GROWFS_GROW=1 sh "$MODDIR/ResizeZfs" || return 1
    assert_all_lines_unified "$LOG" && grep -q '\[ResizeZfs\] \[RES:CHANGED\] \[RC:0\]' "$LOG"
}

# ---------------------------------------------------------------- 11
# RED/GREEN ContextOnly: umount failure and net.pid removal error do NOT emit false success messages
t11() {
    setup_ctx_sandbox t11
    cat > "$CTX" <<'EOF'
RC_RELOAD_IFACE="NO"
RC_RELOAD_ALL="NO"
EOF
    cat > "$BIN/rm" <<'EOF'
#!/bin/sh
for _a in "$@"; do
    case "$_a" in
        *net.pid) exit 1 ;;
    esac
done
exec /bin/rm "$@"
EOF
    chmod +x "$BIN/rm"
    printf 'add\n' > "$d/etc_ctx/net.pid"

    PATH="$BIN:$PATH" MOCK_MOUNT_POINT="$d/mnt" MOCK_UMOUNT_RC=1 sh "$d/ContextOnly" || return 1

    assert_all_lines_unified "$LOG" \
        && grep -q 'Failed unmounting' "$LOG" \
        && ! grep -q 'Unmounted ' "$LOG" \
        && grep -q 'Failed removing processed interface trigger file' "$LOG" \
        && ! grep -q 'Removed processed interface trigger file' "$LOG" \
        && ! grep -q 'Файл найден' "$LOG"
}

# ---------------------------------------------------------------- 12
# newsyslog configuration contract: valid target, root:wheel 640, 7x1024K, JBCN (never signals syslogd)
t12() {
    [ -f "$NEWSYSLOG_CONF" ] && [ ! -L "$NEWSYSLOG_CONF" ] || return 1
    _rules=$(grep -Ev '^[[:space:]]*(#|$)' "$NEWSYSLOG_CONF")
    [ "$(printf '%s\n' "$_rules" | wc -l | awk '{print $1}')" -eq 1 ] || return 1

    _t12_had_f=0
    case $- in *f*) _t12_had_f=1 ;; esac
    set -f
    # shellcheck disable=SC2086 # Intentional whitespace field splitting with globbing disabled
    set -- $_rules
    [ "$_t12_had_f" -eq 0 ] && set +f
    # /var/log/context.log root:wheel 640 7 1024 * JBCN
    [ "${1:-}" = "/var/log/context.log" ] \
        && [ "${2:-}" = "root:wheel" ] \
        && [ "${3:-}" = "640" ] \
        && [ "${4:-}" = "7" ] \
        && [ "${5:-}" = "1024" ] \
        && [ "${6:-}" = "*" ] || return 1

    _flags="${7:-}"
    case "$_flags" in
        *J*B*C*N*|*J*B*N*C*|*B*J*C*N*) ;;
        *)
            case "$_flags" in
                *J*) ;; *) return 1 ;;
            esac
            case "$_flags" in
                *B*) ;; *) return 1 ;;
            esac
            case "$_flags" in
                *C*) ;; *) return 1 ;;
            esac
            case "$_flags" in
                *N*) ;; *) return 1 ;;
            esac
            ;;
    esac
}

# ---------------------------------------------------------------- 13
# Packaging integration: newsyslog config in .pkg, upgrade/delete keep logs & rotated archives & backups
t13() {
    if [ -z "$PKG_REAL" ] || ! "$PKG_REAL" help create >/dev/null 2>&1; then
        skip_case "pkg create is not available"
        return
    fi
    _d="$TMPDIR_ROOT/t13"
    mkdir -p "$_d/out" "$_d/repo" "$_d/repos" "$_d/root/var/db/pkg" "$_d/root/var/cache/pkg" \
        "$_d/root/cf/conf/backup" "$_d/root/var/log" "$_d/root/var/run" \
        "$_d/root/etc/context.d" "$_d/root/usr/local/etc/newsyslog.conf.d"

    PFCTX_PKG_BIN="$PKG_REAL" sh "$BUILD_SCRIPT" --src-dir "$SRC_DIR" --out-dir "$_d/out" --target ce29 >/dev/null 2>&1 || return 1
    _ver=$(tr -d '[:space:]' < "$SRC_DIR/etc/context.d/VERSION")
    _pkg="$_d/out/pfsense-2.9-freebsd16/pfcontext-${_ver}.pkg"
    "$PKG_REAL" info -l -F "$_pkg" | grep -qx '[[:space:]]*/usr/local/etc/newsyslog.conf.d/pfcontext.conf' || return 1

    # Prepare stub xmlstarlet + target root with existing logs, rotated archive, and XML backups
    cp "$_pkg" "$_d/repo/"
    mkdir -p "$_d/xstub/root/usr/local/bin" "$_d/xstub/meta"
    printf '#!/bin/sh\nexit 0\n' > "$_d/xstub/root/usr/local/bin/xml"
    chmod 0755 "$_d/xstub/root/usr/local/bin/xml"
    cat > "$_d/xstub/meta/+MANIFEST" <<'EOF'
{"name":"xmlstarlet","version":"1.6.1","origin":"textproc/xmlstarlet","comment":"stub","desc":"stub","maintainer":"t@local","www":"https://example.invalid","prefix":"/usr/local","abi":"FreeBSD:16:amd64","licenselogic":"single","categories":["textproc"]}
EOF
    printf '@(root,wheel,0755) /usr/local/bin/xml\n' > "$_d/xstub/plist"
    "$PKG_REAL" -o ABI=FreeBSD:16:amd64 -o OSVERSION=1600018 create -m "$_d/xstub/meta" -p "$_d/xstub/plist" -r "$_d/xstub/root" -o "$_d/repo" >/dev/null
    "$PKG_REAL" -o ABI=FreeBSD:16:amd64 -o OSVERSION=1600018 repo "$_d/repo" >/dev/null
    printf 'pfcontext-local: { url: "file://%s/repo", enabled: yes, mirror_type: "none" }\n' "$_d" > "$_d/repos/local.conf"
    cp "$FIXTURE_XML" "$_d/root/cf/conf/config.xml"
    printf '# stock newsyslog rule\n' > "$_d/root/usr/local/etc/newsyslog.conf.d/system_base_keep.conf"
    printf 'keep-log\n' > "$_d/root/var/log/context.log"
    printf 'keep-rot\n' > "$_d/root/var/log/context.log.0.bz2"
    printf 'keep-bak\n' > "$_d/root/cf/conf/backup/config.xml.1"

    PFCTX_PKG_NO_SERVICE_RELOAD=1 "$PKG_REAL" -r "$_d/root" -o ABI=FreeBSD:16:amd64 -o OSVERSION=1600018 \
        -o PKG_DBDIR="$_d/root/var/db/pkg" -o PKG_CACHEDIR="$_d/root/var/cache/pkg" -o REPOS_DIR="$_d/repos" \
        -o INSTALL_AS_USER=yes -o RUN_SCRIPTS=yes update -f >/dev/null 2>&1 || return 1
    PFCTX_PKG_NO_SERVICE_RELOAD=1 "$PKG_REAL" -r "$_d/root" -o ABI=FreeBSD:16:amd64 -o OSVERSION=1600018 \
        -o PKG_DBDIR="$_d/root/var/db/pkg" -o PKG_CACHEDIR="$_d/root/var/cache/pkg" -o REPOS_DIR="$_d/repos" \
        -o INSTALL_AS_USER=yes -o RUN_SCRIPTS=yes install -y pfcontext >/dev/null 2>&1 || return 1

    [ -f "$_d/root/usr/local/etc/newsyslog.conf.d/pfcontext.conf" ] \
        && grep -q '^/var/log/context.log' "$_d/root/usr/local/etc/newsyslog.conf.d/pfcontext.conf" || return 1

    PFCTX_PKG_NO_SERVICE_RELOAD=1 "$PKG_REAL" -r "$_d/root" -o ABI=FreeBSD:16:amd64 -o OSVERSION=1600018 \
        -o PKG_DBDIR="$_d/root/var/db/pkg" -o PKG_CACHEDIR="$_d/root/var/cache/pkg" -o REPOS_DIR="$_d/repos" \
        -o INSTALL_AS_USER=yes -o RUN_SCRIPTS=yes delete -y pfcontext >/dev/null 2>&1 || return 1

    [ ! -e "$_d/root/usr/local/etc/newsyslog.conf.d/pfcontext.conf" ] \
        && [ -f "$_d/root/usr/local/etc/newsyslog.conf.d/system_base_keep.conf" ] \
        && [ -d "$_d/root/usr/local/etc/newsyslog.conf.d" ] \
        && [ "$(cat "$_d/root/var/log/context.log")" = "keep-log" ] \
        && [ "$(cat "$_d/root/var/log/context.log.0.bz2")" = "keep-rot" ] \
        && [ "$(cat "$_d/root/cf/conf/backup/config.xml.1")" = "keep-bak" ]
}

# ---------------------------------------------------------------- 14
# INSTALL & documentation consistency: no mass deletion of logs/backups in the install instructions
t14() {
    [ -f "$INSTALL_DOC" ] && [ -f "$TESTS_README" ] || return 1
    ! grep -qE 'find[[:space:]]+/var/log.*-exec[[:space:]]+rm|rm[[:space:]]+-rf?[[:space:]]+/cf/conf/backup/\*' "$INSTALL_DOC" || return 1
    grep -q 'test_logging_rotation.sh' "$TESTS_README"
}

# ---------------------------------------------------------------- 15
# RED/GREEN ResizeZfs strict error handling: gpart show/recover/resize errors fail loud,
# FreeBSD 15/16 growfs rc=0 "is equal to the current" -> UNCHANGED, gpart ENOSPC -> UNCHANGED
t15() {
    setup_ctx_sandbox t15

    cat > "$BIN/mount" <<'EOF'
#!/bin/sh
if [ "${1:-}" = "-p" ]; then
    echo "zroot/ROOT/default / zfs rw,noatime 0 0"
    exit 0
fi
exit 0
EOF
    chmod +x "$BIN/mount"

    # 1) gpart recover failure must fail (rc=1, ERROR) and NEVER call zpool online -e
    cat > "$BIN/gpart" <<'EOF'
#!/bin/sh
if [ "${1:-}" = "show" ] && [ "${2:-}" = "vtbd0" ]; then
    echo "=>      40  62914560  vtbd0  GPT  (30G)  [CORRUPT]"
    echo "     411240  41531760     4  freebsd-zfs  (20G)"
    exit 0
fi
if [ "${1:-}" = "recover" ]; then
    echo "gpart: recovering 'vtbd0' failed: Operation not permitted" >&2
    exit 1
fi
exit 0
EOF
    cat > "$BIN/zpool" <<EOF
#!/bin/sh
if [ "\${1:-}" = "list" ]; then
    printf 'zroot\tONLINE\t20000000000\t-\n'
    exit 0
fi
if [ "\${1:-}" = "status" ]; then
    printf '  pool: zroot\n state: ONLINE\nconfig:\n\tNAME\tSTATE\n\tzroot\tONLINE\n\t  /dev/vtbd0p4\tONLINE\nerrors: No known data errors\n'
    exit 0
fi
echo "zpool_called:\$*" >> "$d/zpool.calls"
exit 0
EOF
    chmod +x "$BIN/gpart" "$BIN/zpool"
    : > "$d/zpool.calls"
    _rc=0
    PATH="$BIN:$PATH" sh "$MODDIR/ResizeZfs" || _rc=$?
    [ "$_rc" -eq 1 ] && [ ! -s "$d/zpool.calls" ] && assert_all_lines_unified "$LOG" \
        && grep -q 'gpart recover vtbd0 failed' "$LOG" || return 1

    # 2) Real gpart resize failure ("Operation not permitted") must fail (rc=1, ERROR) and NEVER log UNCHANGED or call zpool
    : > "$LOG"
    # Each mock below represents a separate disk scenario, not a retry of #1.
    rm -f "$PFCTX_EVENT_DIR"/resize.*
    : > "$d/zpool.calls"
    cat > "$BIN/gpart" <<'EOF'
#!/bin/sh
if [ "${1:-}" = "show" ] && [ "${2:-}" = "vtbd0" ]; then
    echo "=>      40  62914560  vtbd0  GPT  (30G)"
    echo "     411240  41531760     4  freebsd-zfs  (20G)"
    echo "   41943000  20971600     - free -  (10G)"
    exit 0
fi
if [ "${1:-}" = "resize" ]; then
    echo "gpart: geom 'vtbd0': Operation not permitted" >&2
    exit 1
fi
exit 0
EOF
    chmod +x "$BIN/gpart"
    _rc2=0
    PATH="$BIN:$PATH" sh "$MODDIR/ResizeZfs" || _rc2=$?
    [ "$_rc2" -eq 1 ] && [ ! -s "$d/zpool.calls" ] && assert_all_lines_unified "$LOG" \
        && ! grep -q 'RES:UNCHANGED' "$LOG" \
        && grep -q 'gpart resize -i 4 vtbd0 failed' "$LOG" || return 1

    # 3) Real FreeBSD gpart ENOSPC ("No space left on device") on ZFS -> RES:UNCHANGED, rc=0
    : > "$LOG"
    rm -f "$PFCTX_EVENT_DIR"/resize.*
    cat > "$BIN/gpart" <<'EOF'
#!/bin/sh
if [ "${1:-}" = "show" ] && [ "${2:-}" = "vtbd0" ]; then
    echo "=>      40  41943050  vtbd0  GPT  (20G)"
    echo "     411240  41531760     4  freebsd-zfs  (20G)"
    echo "   41943000        50     - free -  (25K)"
    exit 0
fi
if [ "${1:-}" = "resize" ]; then
    echo "gpart: autofill: No space left on device" >&2
    exit 1
fi
exit 0
EOF
    chmod +x "$BIN/gpart"
    PATH="$BIN:$PATH" sh "$MODDIR/ResizeZfs" || return 1
    assert_all_lines_unified "$LOG" \
        && grep -q '\[ResizeZfs\] \[RES:UNCHANGED\] \[RC:0\]' "$LOG" \
        && ! grep -q '\[ERROR\]' "$LOG" || return 1

    # 4) FreeBSD 15/16 growfs rc=0 "is equal to the current filesystem size" -> RES:UNCHANGED (never CHANGED)
    : > "$LOG"
    cat > "$BIN/mount" <<'EOF'
#!/bin/sh
if [ "${1:-}" = "-p" ]; then
    echo "/dev/vtbd0p2 / ufs rw 1 1"
    exit 0
fi
exit 0
EOF
    cat > "$BIN/df" <<'EOF'
#!/bin/sh
echo "Filesystem 1K-blocks Used Avail Capacity Mounted on"
echo "/dev/vtbd0p2 20000000 500000 19500000 25% /"
exit 0
EOF
    cat > "$BIN/gpart" <<'EOF'
#!/bin/sh
if [ "${1:-}" = "show" ] && [ "${2:-}" = "vtbd0" ]; then
    echo "=>      40  41943040  vtbd0  GPT  (20G)"
    echo "     411240  41531760     2  freebsd-ufs  (20G)"
    exit 0
fi
exit 0
EOF
    cat > "$BIN/growfs" <<'EOF'
#!/bin/sh
echo "growfs: requested size 20GB is equal to the current filesystem size 20GB" >&2
exit 0
EOF
    chmod +x "$BIN/mount" "$BIN/df" "$BIN/gpart" "$BIN/growfs"
    PATH="$BIN:$PATH" sh "$MODDIR/ResizeZfs" || return 1
    assert_all_lines_unified "$LOG" \
        && grep -q '\[ResizeZfs\] \[RES:UNCHANGED\] \[RC:0\]' "$LOG" \
        && ! grep -q '\[RES:CHANGED\]' "$LOG" || return 1

    # 5) gpart show $DISK non-zero exit must fail (rc=1, ERROR), not SKIPPED
    : > "$LOG"
    cat > "$BIN/mount" <<'EOF'
#!/bin/sh
if [ "${1:-}" = "-p" ]; then
    echo "zroot/ROOT/default / zfs rw,noatime 0 0"
    exit 0
fi
exit 0
EOF
    cat > "$BIN/gpart" <<'EOF'
#!/bin/sh
echo "gpart: No such geom: vtbd0." >&2
exit 1
EOF
    chmod +x "$BIN/mount" "$BIN/gpart"
    _rc3=0
    PATH="$BIN:$PATH" sh "$MODDIR/ResizeZfs" || _rc3=$?
    [ "$_rc3" -eq 1 ] && assert_all_lines_unified "$LOG" \
        && grep -q 'gpart show vtbd0 failed' "$LOG" \
        && ! grep -q 'RES:SKIPPED' "$LOG"
}

# ---------------------------------------------------------------- 16
# pfSense CE 2.8 & CE 2.9 newsyslog integration: rc.d boot sync after RAM-disk /var wipe + symlink safety
t16() {
    setup_ctx_sandbox t16
    cat > "$d/boot_rz" <<'EOF'
#!/bin/sh
exit 0
EOF
    cat > "$d/boot_ctx" <<'EOF'
#!/bin/sh
exit 0
EOF
    chmod +x "$d/boot_rz" "$d/boot_ctx"

    # Simulate pfSense RAM-disk /var: /var/etc/newsyslog.conf.d exists with pfSense.conf,
    # but pfcontext.conf was wiped across reboot. rc.d/pfcontext.sh must restore it on boot.
    mkdir -p "$d/etc_var/newsyslog.conf.d"
    printf '# pfSense generated\n' > "$d/etc_var/newsyslog.conf.d/pfSense.conf"
    PFCTX_BOOT_LOCK="$d/var/run/boot.lock" PFCTX_BOOT_STATE="$d/var/run/boot.state" \
        PFCTX_RESIZE_BIN="$d/boot_rz" PFCTX_CONTEXT_BIN="$d/boot_ctx" \
        PFCTX_VAR_ETC_DIR="$d/etc_var" PFCTX_NEWSYSLOG_SRC="$NEWSYSLOG_CONF" \
        sh "$RC_SERVICE" start || return 1

    _wi=0
    while [ "$_wi" -lt 100 ]; do
        grep -q 'state=COMPLETED' "$d/var/run/boot.state" 2>/dev/null && break
        sleep 0.05
        _wi=$((_wi + 1))
    done
    grep -q 'state=COMPLETED' "$d/var/run/boot.state" \
        && [ -f "$d/etc_var/newsyslog.conf.d/pfcontext.conf" ] \
        && cmp -s "$NEWSYSLOG_CONF" "$d/etc_var/newsyslog.conf.d/pfcontext.conf" \
        && [ -f "$d/etc_var/newsyslog.conf.d/pfSense.conf" ] \
        && assert_all_lines_unified "$LOG" || return 1

    # Symlink attack on /var/etc/newsyslog.conf.d/pfcontext.conf must NEVER overwrite target
    printf 'UNTOUCHED\n' > "$d/victim_nsl"
    rm -f "$d/etc_var/newsyslog.conf.d/pfcontext.conf" "$d/var/run/boot.state"
    ln -s "$d/victim_nsl" "$d/etc_var/newsyslog.conf.d/pfcontext.conf"
    PFCTX_BOOT_LOCK="$d/var/run/boot.lock" PFCTX_BOOT_STATE="$d/var/run/boot.state" \
        PFCTX_RESIZE_BIN="$d/boot_rz" PFCTX_CONTEXT_BIN="$d/boot_ctx" \
        PFCTX_VAR_ETC_DIR="$d/etc_var" PFCTX_NEWSYSLOG_SRC="$NEWSYSLOG_CONF" \
        sh "$RC_SERVICE" start || return 1
    _wi=0
    while [ "$_wi" -lt 100 ]; do
        grep -q 'state=COMPLETED' "$d/var/run/boot.state" 2>/dev/null && break
        sleep 0.05
        _wi=$((_wi + 1))
    done
    [ -L "$d/etc_var/newsyslog.conf.d/pfcontext.conf" ] \
        && [ "$(cat "$d/victim_nsl")" = "UNTOUCHED" ] \
        && grep -q 'Refusing symlink or directory' "$LOG"
}

# ---------------------------------------------------------------- 17
# Differential test for pfctx_log_sanitize & pfctx_log SRC fast-path vs reference tr+sed implementation
_t17_ref_sanitize() {
    _r_in=$(printf '%s' "${1:-}" | tr '\r\n' '  ')
    [ -n "$_r_in" ] || return 0
    # shellcheck disable=SC2016 # sed needs literal dollar signs in the bcrypt pattern.
    printf '%s\n' "$_r_in" | sed -E \
        -e 's/\$2[abyx]\$[0-9][0-9]\$[A-Za-z0-9.\/]{10,}/[REDACTED_HASH]/g' \
        -e 's/-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----.*-----END [A-Z0-9 ]*PRIVATE KEY-----/[REDACTED_PRIVATE_KEY]/g' \
        -e 's/-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----.*/[REDACTED_PRIVATE_KEY]/g' \
        -e 's/((ssh-|ecdsa-sha2-|sk-)[A-Za-z0-9@._-]+)[[:space:]]+[A-Za-z0-9+\/=]{16,}/\1 [REDACTED_SSH_KEY]/g' \
        -e 's/(^|[[:space:](,;:])(PASSWORD|PASSWORD_ROOT|bcrypt-hash|authorizedkeys)="[^"]*"/\1\2="[REDACTED]"/g' \
        -e "s/(^|[[:space:](,;:])(PASSWORD|PASSWORD_ROOT|bcrypt-hash|authorizedkeys)='[^']*'/\\1\\2='[REDACTED]'/g" \
        -e 's/(^|[[:space:](,;:])(PASSWORD|PASSWORD_ROOT|bcrypt-hash|authorizedkeys)=[^"'"'"'[:space:],;)]+/\1\2=[REDACTED]/g' \
        -e 's/<bcrypt-hash>[^<]*<\/bcrypt-hash>/<bcrypt-hash>[REDACTED]<\/bcrypt-hash>/g' \
        -e 's/<authorizedkeys>[^<]*<\/authorizedkeys>/<authorizedkeys>[REDACTED]<\/authorizedkeys>/g'
}

t17() {
    setup_ctx_sandbox t17
    _t17_tab=$(printf '\t')
    _t17_cr=$(printf '\r')
    _t17_nl='
'
    (
        # shellcheck source=/dev/null
        . "$LOCK_MOD"
        _t17_chk() {
            _t17_ref_sanitize "$1" > "$d/ref.out"
            pfctx_log_sanitize "$1" > "$d/got.out"
            cmp -s "$d/ref.out" "$d/got.out" || exit 1
        }
        # Clean, empty, special chars, whitespace, CR, LF, TAB
        _t17_chk ""
        _t17_chk "Updated gateway WANGW (10.0.0.1) on wan"
        _t17_chk "trailing spaces   "
        # shellcheck disable=SC2016 # Literal special characters must pass through verbatim
        _t17_chk '-n -e -- %s \n * ? [a-z] '\''q'\'' "dq" $(id) `id`'
        _t17_chk "line1${_t17_nl}line2${_t17_nl}"
        _t17_chk "line1${_t17_cr}line2${_t17_cr}"
        _t17_chk "col1${_t17_tab}col2"
        # Regex 1: bcrypt ($2a/$2b/$2x/$2y) + decoy $2
        # shellcheck disable=SC2016 # Literal bcrypt $2... test fixtures must not expand
        _t17_chk 'hash=$2y$10$N9qo8uLOickgx2ZMRZoMyeIjZAgcfl7p92ldGxad68LJZdL17lhWy ok'
        # shellcheck disable=SC2016 # Literal bcrypt $2... test fixture must not expand
        _t17_chk 'word$2a$12$abcdefghij1234tail'
        # shellcheck disable=SC2016 # Literal bcrypt $2... test fixture must not expand
        _t17_chk '$2b$08$0123456789./'
        # shellcheck disable=SC2016 # Literal bcrypt $2... test fixture must not expand
        _t17_chk '$2x$04$xyz0123456789'
        # shellcheck disable=SC2016 # Literal $2 decoy test fixture must not expand
        _t17_chk 'cost $200 total'
        # Regex 2 & 3: full and truncated PRIVATE KEY + lowercase decoy
        _t17_chk '-----BEGIN OPENSSH PRIVATE KEY----- b3BlbnNzaC1r -----END OPENSSH PRIVATE KEY----- after'
        _t17_chk 'err: -----BEGIN RSA PRIVATE KEY----- MIIEowIBAAKCAQEA'
        _t17_chk '-----begin rsa private key----- lower'
        # Regex 4: ssh-/ecdsa-sha2-/sk- (space, TAB, substring inside word, mixed case)
        _t17_chk 'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIUniqueBlob12345678 user@h'
        _t17_chk "ssh-rsa${_t17_tab}AAAAB3NzaC1yc2EAAAADAQABAAABAQ123456"
        _t17_chk 'ecdsa-sha2-nistp256 AAAAE2VjZHNhLXNoYTItbmlzdHAyNTY='
        _t17_chk 'sk-ssh-ed25519@openssh.com AAAAGnNrLXNzaC1lZDI1NTE5QG9wZW5zc2guY29t'
        _t17_chk 'sk-ecdsa-sha2-nistp256@openssh.com AAAAGnNrLWVjZHNhLXNoYTItbmlzdHAyNTY='
        _t17_chk 'sk-fido2@openssh.com AAAAGnNrLXNzaC1lZDI1NTE5QG9wZW5zc2guY29t'
        _t17_chk 'prefix_ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIUniqueBlob12345678'
        _t17_chk 'SSH-RSA AAAAB3NzaC1yc2EAAAADAQABAAABAQ123456'
        # Regex 5, 6, 7: PASSWORD / PASSWORD_ROOT / bcrypt-hash / authorizedkeys (=, ", ', boundaries, TAB, case)
        _t17_chk 'PASSWORD="Sec ret!"'
        _t17_chk 'foo(PASSWORD_ROOT="Root!1")'
        _t17_chk 'x,bcrypt-hash="abc" y;authorizedkeys="def"'
        _t17_chk "z:PASSWORD='Single Secret'${_t17_tab}PASSWORD_ROOT='Root2'"
        _t17_chk "bcrypt-hash='b1' authorizedkeys='a1'"
        _t17_chk 'PASSWORD=TopSecret123 PASSWORD_ROOT=Root99 bcrypt-hash=h1 authorizedkeys=k1'
        _t17_chk 'PASSWORD_SYNC_FAILED=NO MYPASSWORD=visible password="lower"'
        # Regex 8 & 9: XML tags <bcrypt-hash> and <authorizedkeys> + mixed case
        # shellcheck disable=SC2016 # Literal bcrypt $2... test fixture must not expand
        _t17_chk '<user><bcrypt-hash>$2y$10$short</bcrypt-hash></user>'
        _t17_chk '<user><bcrypt-hash>rawval</bcrypt-hash><BCRYPT-HASH>UP</BCRYPT-HASH></user>'
        _t17_chk '<user><authorizedkeys>c3NoLWVkMjU1MTk=</authorizedkeys><AUTHORIZEDKEYS>UP</AUTHORIZEDKEYS></user>'

        # Differential check of pfctx_log SRC normalization
        for _ev in "" "manual" "boot" "early-boot" "queue_runner" "_lead" "trail_" "a__b" "bad/src:1" "two words"; do
            : > "$LOG"
            _want_src=$(printf '%s' "${_ev:-manual}" | tr -cs 'A-Za-z0-9_.-' '_' | sed -e 's/^_//' -e 's/_$//')
            [ -n "$_want_src" ] || _want_src="manual"
            LOG="$LOG" PFCTX_VERSION="0.5.04" PFCTX_EVENT_TYPE="$_ev" pfctx_log "INFO" "unit" "OK" 0 "clean msg"
            grep -Fq "[SRC:${_want_src}]" "$LOG" || exit 1
        done

        # Verify fast-path avoids tr/sed forks on clean single-line messages and clean PFCTX_EVENT_TYPE
        mkdir -p "$d/cnt_bin"
        _real_tr=$(command -v tr)
        _real_sed=$(command -v sed)
        printf '#!/bin/sh\necho x >> "%s/tr.cnt"\nexec "%s" "$@"\n' "$d" "$_real_tr" > "$d/cnt_bin/tr"
        printf '#!/bin/sh\necho x >> "%s/sed.cnt"\nexec "%s" "$@"\n' "$d" "$_real_sed" > "$d/cnt_bin/sed"
        chmod +x "$d/cnt_bin/tr" "$d/cnt_bin/sed"
        : > "$d/tr.cnt"; : > "$d/sed.cnt"; : > "$LOG"
        PATH="$d/cnt_bin:$PATH" LOG="$LOG" PFCTX_VERSION="0.5.04" PFCTX_EVENT_TYPE="boot" \
            pfctx_log "INFO" "unit" "OK" 0 "Clean single-line status message"
        [ ! -s "$d/tr.cnt" ] && [ ! -s "$d/sed.cnt" ] \
            && grep -Fq '[SRC:boot] [unit] [RES:OK] [RC:0] Clean single-line status message' "$LOG" || exit 1

        # Secret message MUST still take slow path and redact
        : > "$LOG"
        PATH="$d/cnt_bin:$PATH" LOG="$LOG" PFCTX_VERSION="0.5.04" PFCTX_EVENT_TYPE="boot" \
            pfctx_log "INFO" "unit" "OK" 0 "PASSWORD=MustHide99"
        [ -s "$d/sed.cnt" ] && grep -Fq 'PASSWORD=[REDACTED]' "$LOG" && ! grep -Fq 'MustHide99' "$LOG"
    )
}

# run_case() and skip_case() come from lib_common.sh. The cases share state, so they run one by one.
# shellcheck disable=SC2034 # Read by run_case() in lib_common.sh.
PFCTX_CASE_JOBS=1

run_case 1  "Аудит кода: отсутствие дублей _ctx_diag/_pfctx_net_log/_svc_log и сырых echo в \$LOG" t01
run_case 2  "Единый формат лога в автономных модулях (ResizeZfs, queue-runner, pfctl_off, rc.d)" t02
run_case 3  "Сквозной прогон ContextOnly: единый формат, общий RUN_ID и SRC во всех модулях" t03
run_case 4  "Передача источника события SRC: rc.d (boot), queue-runner (cron -> queue_runner)" t04
run_case 5  "Уровень DEBUG (PFCTX_LOG_DEBUG) и защита управляющих переменных от подмены в context.sh" t05
run_case 6  "RED/GREEN: санитайзинг и маскирование bcrypt/приватных ключей/SSH-ключей/PASSWORD* в pfctx_log" t06
run_case 7  "RED/GREEN: отсутствие утечки секретов в ContextOnly, addsshkey.sh и sync-conf.sh при сбое xml ed" t07
run_case 8  "RED/GREEN ResizeZfs: ошибка zpool online -e логируется как ERROR/RC=1 без ложного успеха" t08
run_case 9  "RED/GREEN ResizeZfs: различение RES:UNCHANGED (раздел полон) и RES:CHANGED (расширен)" t09
run_case 10 "RED/GREEN ResizeZfs: ошибка growfs (UFS) возвращает 1 и ERROR без ложного успеха" t10
run_case 11 "RED/GREEN ContextOnly: ошибки umount и удаления net.pid не дают ложных сообщений об успехе" t11
run_case 12 "Контракт конфигурации newsyslog (/usr/local/etc/newsyslog.conf.d/pfcontext.conf, JBCN)" t12
run_case 13 "Упаковка и жизненный цикл pkg: включение pfcontext.conf и сохранность логов/архивов/бэкапов" t13
run_case 14 "Контракт INSTALL и README: нет массового удаления логов/бэкапов, актуальная диагностика и ротация" t14
run_case 15 "RED/GREEN ResizeZfs: ошибки gpart show/recover/resize (без вызова zpool/growfs) и FreeBSD 15/16 growfs" t15
run_case 16 "Интеграция newsyslog для pfSense CE 2.8/2.9: boot-синхронизация /var/etc и защита от симлинков" t16
run_case 17 "Дифференциальный тест быстрого пути pfctx_log_sanitize и pfctx_log SRC (9 триггеров, CR/LF/TAB, 0 форков tr/sed)" t17

echo "SUMMARY: PASS=$PASS_COUNT FAIL=$FAIL_COUNT SKIP=$SKIP_COUNT"
[ "$FAIL_COUNT" -eq 0 ]
