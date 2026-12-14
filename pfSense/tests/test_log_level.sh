#!/bin/sh
# =============================================================================
# Suite: tests/test_log_level.sh
# Purpose: PF_CONTEXT_LOG_LEVEL (stage 4):
#   - log levels OFF/ERROR/WARN/INFO/DEBUG (case-insensitive, trimmed) and filtering
#     with zero external processes for filtered records and no caching of the saved file;
#   - rejection of invalid loglevel targets (symlink, directory, FIFO under timeout, garbage);
#   - save/delete table in ContextOnly (normal and --early), atomic 0644 publish,
#     untouched file when value matches, post-source PF_CONTEXT re-check;
#   - unfiltered WARN on write/delete failure (read-only dir, non-regular target) while
#     keeping the run successful and the in-process level active;
#   - isolation of pfctx_ctx_policy (only class leaves the isolated shell, secrets never
#     leak, invalid level does not change policy, cleared on every call/failure);
#   - protection against environment and context.sh (set -a), rerun unset, across entry points;
#   - "A+" deferred three startup INFO records emitted at most once and exactly once
#     when reached across acceptance, OFF, NO, exec rerun, early exit, and INT/TERM;
#   - real first-boot order (iface-remap -> ContextOnly --early -> deferred events ->
#     boot service -> queue-runner/pfctl_off) with OFF producing a 0-byte context.log;
#   - unreadable context disk without saved file still logs diagnostics (and with OFF stays silent);
#   - pfcontext-golden-image --all and pkg/pkg-pre-deinstall lifecycle of loglevel.
# Inputs: PFCTX_SRC_DIR (tree under test, default: repo root), PHP_BINARY,
#   XMLSTARLET_BINARY, PFCTX_CASE_JOBS, PFCTX_DEBUG.
# Outputs: one result row per case and "SUMMARY: PASS=n FAIL=n SKIP=n"; exit 1 on FAIL.
# Dependencies: tests/lib_common.sh, tests/lib_netmock.sh, php, xmlstarlet, md5sum,
#   lockf or flock, tar, timeout.
# Modified files: only its own mktemp directory (removed on exit).
# Side effects: none outside the sandbox; OS mutators are mocks.
# FreeBSD / pfSense specifics: tar archives stand in for ISO 9660 images; mount/umount,
#   ifconfig/route/pfctl/pfSsh.php/shutdown are mocks.
# =============================================================================
set -u

SCRIPT_DIR=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
# shellcheck source=tests/lib_common.sh
. "$SCRIPT_DIR/lib_common.sh"
# shellcheck source=tests/lib_netmock.sh
. "$SCRIPT_DIR/lib_netmock.sh"
REPO_DIR=$(CDPATH='' cd -- "$SCRIPT_DIR/.." && pwd)
SRC_DIR="${PFCTX_SRC_DIR:-$REPO_DIR}"

LOCK_MOD="$SRC_DIR/etc/context.d/modules/lock.sh"
CONTEXT_ONLY="$SRC_DIR/etc/context.d/ContextOnly"
PFCTL_OFF="$SRC_DIR/etc/context.d/modules/pfctl_off"
RC_SERVICE="$SRC_DIR/usr/local/etc/rc.d/pfcontext.sh"
GOLDEN_BIN="$SRC_DIR/usr/local/sbin/pfcontext-golden-image"
PRE_DEINSTALL="$SRC_DIR/pkg/pkg-pre-deinstall"
FIXTURE_XML="$SCRIPT_DIR/fixtures/config.xml"

PASS_COUNT=0
FAIL_COUNT=0
SKIP_COUNT=0

PHP_REAL=$(first_executable "${PHP_BINARY:-php}" php php8.3 /opt/pf/php-tools/extracted/usr/bin/php8.3 || true)
REAL_XMLSTARLET=$(first_executable "${XMLSTARLET_BINARY:-xmlstarlet}" xmlstarlet xml /opt/pf/php-tools/extracted/usr/bin/xmlstarlet || true)
REAL_MD5SUM=$(first_executable md5sum || true)
REAL_TIMEOUT=$(first_executable timeout || true)
if [ -z "$PHP_REAL" ] || [ -z "$REAL_XMLSTARLET" ] || [ -z "$REAL_MD5SUM" ] || [ -z "$T_LOCK_BIN" ] \
    || [ -z "$REAL_TIMEOUT" ] || ! command -v tar >/dev/null 2>&1; then
    report_case "0" "Dependencies (php, xmlstarlet, md5sum, lockf|flock, tar, timeout)" "SKIP" "dependency_missing"
    echo "SUMMARY: PASS=$PASS_COUNT FAIL=$FAIL_COUNT SKIP=$SKIP_COUNT"
    exit 0
fi
for _req in "$LOCK_MOD" "$CONTEXT_ONLY" "$PFCTL_OFF" "$RC_SERVICE" "$GOLDEN_BIN" "$PRE_DEINSTALL" "$FIXTURE_XML"; do
    if [ ! -f "$_req" ]; then
        report_case "0" "Project file $_req" "FAIL" "missing_required_file"
        echo "SUMMARY: PASS=$PASS_COUNT FAIL=1 SKIP=$SKIP_COUNT"
        exit 1
    fi
done

PFCTX_CASE_JOBS="${PFCTX_CASE_JOBS:-4}"
TMPDIR_ROOT=$(umask 077 && mktemp -d "${TMPDIR:-/tmp}/pfctx_loglevel.XXXXXX")
trap 'chmod -R u+w "$TMPDIR_ROOT" 2>/dev/null || true; rm -rf "$TMPDIR_ROOT"' EXIT
MOCK_BIN="$TMPDIR_ROOT/bin"
mkdir -p "$MOCK_BIN"
# rc.d/pfcontext.sh resets PATH to system directories: run a copy whose PATH starts with a directory
# holding only the host lock tool, so lock.sh keeps the suite's branch (lockf under the emulation).
mkdir -p "$TMPDIR_ROOT/rcd"
RC_SERVICE=$(t_lock_path_copy "$RC_SERVICE" "$TMPDIR_ROOT/rcd") || { echo "cannot copy rc.d/pfcontext.sh"; exit 1; }

netmock_install "$MOCK_BIN"
cat > "$MOCK_BIN/xml" <<EOF
#!/bin/sh
[ "\${1:-}" != "ed" ] || echo "xml \$*" >> "\${XML_ED_LOG:-/dev/null}"
exec "$REAL_XMLSTARLET" "\$@"
EOF
cat > "$MOCK_BIN/php" <<EOF
#!/bin/sh
exec "$PHP_REAL" "\$@"
EOF
cat > "$MOCK_BIN/$T_LOCK_TOOL" <<EOF
#!/bin/sh
exec "$T_LOCK_BIN" "\$@"
EOF
cat > "$MOCK_BIN/pfSsh.php" <<'EOF'
#!/bin/sh
echo "pfSsh.php $*" >> "${PFSSH_LOG:-/dev/null}"
case "${2:-}" in
    pfctxDhcpCleanup) echo "PFCTX_DHCP:cleaned" ;;
    pfctxGuiCert) echo "PFCTX_CERT:kept" ;;
esac
exit 0
EOF
cat > "$MOCK_BIN/pfSctl" <<'EOF'
#!/bin/sh
exit 0
EOF
cat > "$MOCK_BIN/rc.reload_all" <<'EOF'
#!/bin/sh
exit 0
EOF
# mount wrapper supports optional delay/hook so signal tests can hit ContextOnly before acceptance.
cat > "$MOCK_BIN/mount" <<'EOF'
#!/bin/sh
if [ "$#" -eq 0 ]; then
    [ -z "${MOCK_MOUNTED_LINE:-}" ] || echo "$MOCK_MOUNTED_LINE"
    exit 0
fi
if [ -n "${MOCK_MOUNT_SIGNAL_FILE:-}" ]; then
    : > "$MOCK_MOUNT_SIGNAL_FILE"
    sleep 1
fi
if [ -n "${MOCK_MOUNT_WRITE_OFF:-}" ]; then
    printf 'OFF\n' > "$MOCK_MOUNT_WRITE_OFF"
fi
[ "${MOCK_MOUNT_FAIL:-0}" != "1" ] || exit 1
exit 0
EOF
cat > "$MOCK_BIN/date" <<EOF
#!/bin/sh
[ -z "\${DATE_TRACE:-}" ] || echo "date" >> "\$DATE_TRACE"
[ -z "\${ENV_DUMP_ON_DATE:-}" ] || env > "\$ENV_DUMP_ON_DATE"
if [ -n "\${MOCK_DATE_SIG_FILE:-}" ] && [ "\${1:-}" = "+%Y-%m-%d %H:%M:%S" ] && [ ! -e "\$MOCK_DATE_SIG_FILE" ]; then
    : > "\$MOCK_DATE_SIG_FILE"
    sleep 1
fi
exec "$(first_executable date)" "\$@"
EOF
cat > "$MOCK_BIN/env" <<'EOF'
#!/bin/sh
printf '%s\n' "$*" >> "${ENV_LOG:-/dev/null}"
exec /usr/bin/env "$@"
EOF
REAL_MV=$(first_executable mv)
REAL_RM=$(first_executable rm)
cat > "$MOCK_BIN/mv" <<EOF
#!/bin/sh
if [ "\${MOCK_FAIL_MV_LOGLEVEL:-0}" = "1" ]; then
    _mv_last=""
    for _mv_a in "\$@"; do _mv_last="\$_mv_a"; done
    case "\$_mv_last" in *loglevel) exit 1 ;; esac
fi
exec "$REAL_MV" "\$@"
EOF
cat > "$MOCK_BIN/rm" <<EOF
#!/bin/sh
if [ "\${MOCK_FAIL_RM_LOGLEVEL:-0}" = "1" ]; then
    for _rm_a in "\$@"; do
        case "\$_rm_a" in *loglevel) exit 1 ;; esac
    done
fi
exec "$REAL_RM" "\$@"
EOF
chmod +x "$MOCK_BIN"/*

xsel() { "$REAL_XMLSTARLET" sel -t -v "$1" "$2"; }
count_lines() { if [ -f "$1" ]; then wc -l < "$1" | awk '{print $1}'; else echo 0; fi; }
file_mode() { t_file_mode "$1"; }
file_ino() { stat -c '%i' "$1" 2>/dev/null || stat -f '%i' "$1" 2>/dev/null; }

# Isolated per-case sandbox for ContextOnly, iface-remap.sh, pfctl_off, queue-runner.sh, rc.d.
# Args: $1 - case name. Sets d, xml_file, LOG, LL_FILE and exports sandbox overrides.
sandbox() {
    d="$TMPDIR_ROOT/$1"
    mkdir -p "$d/backup" "$d/tmp" "$d/mnt" "$d/modules" "$d/events" "$d/net/ifaces" "$d/var_etc" "$d/ssh" "$d/state"
    for _v in PFCTX_EVENT_TYPE PFCTX_RERUN_COUNT PFCTX_LOCK_INHERITED _pfctx_rl_dir _pfctx_rl_pid \
              PFCTX_CLAIMED_EVENTS PFCTX_ERROR_CLASS PFCTX_ERROR_REASON PF_CONTEXT PF_CONTEXT_LOG_LEVEL \
              PFCTX_CTX_POLICY PFCTX_CTX_LOG_LEVEL _pfctx_log_level PFCTX_LOG_DEBUG \
              _ctx_defer_on _ctx_defer_lock _ctx_defer_start _ctx_defer_src _ctx_in_signal _ctx_traps_set \
              _PFCTX_PARENT_EXIT_TRAP _PFCTX_PARENT_INT_TRAP _PFCTX_PARENT_TERM_TRAP \
              DATE_TRACE ENV_DUMP_ON_DATE MOCK_MOUNT_FAIL MOCK_MOUNT_SIGNAL_FILE MOCK_MOUNT_WRITE_OFF MOCK_DATE_SIG_FILE MOCK_SRC_SIG_FILE MOCK_MOUNTED_LINE MOCK_FAIL_MV_LOGLEVEL MOCK_FAIL_RM_LOGLEVEL; do
        unset "$_v" 2>/dev/null || true
    done
    xml_file="$d/config.xml"
    LOG="$d/ctx.log"
    LL_FILE="$d/state/loglevel"
    netmock_fixture_xml "$xml_file" "$PHP_REAL" "$FIXTURE_XML" old || return 1
    : > "$LOG"
    printf 'nameserver 1.1.1.1\n' > "$d/resolv.conf"
    : > "$d/net/if_order"
    printf 'old-host\n' > "$d/net/hostname"
    printf 'default\t10.0.0.1\tvtnet0\n' > "$d/net/routes"
    echo "Enabled" > "$d/pfctl.state"
    netmock_add_iface "$d/net" vtnet0 "02:00:00:00:00:11" UP "" "10.0.0.10" "255.255.255.0"
    # shellcheck disable=SC2031 # lib_common.sh isolates PFCTX_LOGLEVEL_FILE per run_case subshell.
    export TMPDIR="$d/tmp" PFCTX_LOG="$LOG" PFCTX_LOGLEVEL_FILE="$LL_FILE" \
        PFCTX_CONFIG_LOCK="$d/config.lock" PFCTX_CONFIG_CACHE="$d/config.cache" \
        PFCTX_RUN_LOCK="$d/pfcontext.lock" PFCTX_EVENT_DIR="$d/events" PFCTX_LOCK_TIMEOUT=5 \
        PFCTX_MODULES_DIR="$d/modules" PFCTX_CONTEXT_BIN="$d/ContextOnly" PFCTX_RESIZE_BIN="$d/ResizeZfs" \
        PFCTX_FIRSTBOOT_FLAG="$d/firstboot" PFCTX_RESIZE_LOCK="$d/resize.lock" PFCTX_PKG_BUSY_FILE="$d/pkg.busy" \
        PFCTX_BOOTING_FILE="$d/booting" PFCTX_VAR_ETC_DIR="$d/var_etc" PFCTX_DNS_PENDING_FILE="$d/pfcontext.dns.pending" \
        PFCTX_APPLY_PENDING_FILE="$d/pfcontext.apply.pending" PFCTX_PF_PID_FILE="$d/pfctlcontext.pid" \
        PFCTX_CONTEXT_DEV="$d/context.iso" PFCTX_CONTEXT_LABEL="$d/iso9660_CONTEXT" \
        ENV_LOG="$d/env.log" PFCTX_DEVD_RELOAD_FILE="$d/devd.reload" \
        PFCTX_DHCP_PENDING="$d/dhcp.pending" PFCTX_DHCP_DONE="$d/dhcp.done" \
        PFCTX_CERT_STATE="$d/cert.installed" PFCTX_CERT_HOLD="$d/cert.hold" \
        PFCTX_SSHKEY_STATE="$d/sshkeys.installed" PFCTX_SSH_DIR="$d/ssh" \
        PFCTX_BOOT_EPOCH=1 PFCTX_BOOT_LOCK="$d/boot.lock" PFCTX_BOOT_STATE="$d/boot.state" \
        AUTHORIZED_KEYS_FILE="$d/authorized_keys" MOCK_XML_FILE="$xml_file" MOCK_NET_DIR="$d/net" \
        MOCK_HOSTNAME_FILE="$d/net/hostname" MOCK_ROUTES_FILE="$d/net/routes" MOCK_PFCTL_STATE_FILE="$d/pfctl.state" \
        IFACE_LOG="$d/iface.log" ROUTE_LOG="$d/route.log" HOSTNAME_LOG="$d/hostname.log" PFCTL_LOG="$d/pfctl.log" \
        XML_ED_LOG="$d/xmled.log" PFSSH_LOG="$d/pfssh.log" FORBIDDEN_OPS_LOG="$d/forbidden.log"
    netmock_patch_tree "$d" "$SRC_DIR" "$CONTEXT_ONLY" "$MOCK_BIN" "$MOCK_BIN:$T_SYS_PATH" || return 1
    sed -e "s|^export PATH=.*|export PATH=\"$MOCK_BIN:$T_SYS_PATH\"|" "$PFCTL_OFF" > "$d/modules/pfctl_off"
    cat > "$d/ResizeZfs" <<EOF
#!/bin/sh
. "$d/modules/lock.sh"
pfctx_log "INFO" "ResizeZfs" "UNCHANGED" 0 "Mock ResizeZfs checked disk"
exit 0
EOF
    chmod +x "$d/modules/pfctl_off" "$d/ResizeZfs"
    : > "$d/cd0"
}

# Write context.sh and context.iso into sandbox $d.
# Args: $1 - extra top lines (e.g. PF_CONTEXT/PF_CONTEXT_LOG_LEVEL), $2 - optional extra lines.
ctx() {
    {
        [ -z "${1:-}" ] || printf '%s\n' "$1"
        cat <<'EOF'
SET_HOSTNAME='ll-host'
ETH0_MAC='02:00:00:00:00:11'
ETH0_IP='198.18.0.10'
ETH0_MASK='255.255.255.0'
ETH0_GATEWAY='198.18.0.1'
ETH0_TYPE='wan'
ETH0_DNS='9.9.9.9'
EOF
        [ -z "${2:-}" ] || printf '%s\n' "$2"
    } > "$d/mnt/context.sh"
    tar -C "$d/mnt" -cf "$d/context.iso" context.sh
}

run_ctx() { sh "$d/ContextOnly" "$@"; }

# ---------------------------------------------------------------- 1
# Filtering matrix for all 5 levels, zero external processes when filtered,
# no caching of the saved file, and priority order (in-proc > file > default).
t01() {
    sandbox t01 || return 1
    _t01_u="$d/unit.log"
    (
        PATH="$MOCK_BIN:$T_SYS_PATH"
        export PATH
        # shellcheck source=/dev/null
        . "$d/modules/lock.sh"
        # shellcheck disable=SC2034
        PFCTX_VERSION="0.5.10"

        for _row in \
            "OFF|0|0|0|0" \
            "ERROR|1|0|0|0" \
            "WARN|1|1|0|0" \
            "INFO|1|1|1|0" \
            "DEBUG|1|1|1|1"; do
            _lvl="${_row%%|*}"; _rest="${_row#*|}"
            _we="${_rest%%|*}"; _rest="${_rest#*|}"
            _ww="${_rest%%|*}"; _rest="${_rest#*|}"
            _wi="${_rest%%|*}"; _wd="${_rest#*|}"
            printf '%s\n' "$_lvl" > "$LL_FILE"
            : > "$_t01_u"
            : > "$d/date.trace"
            DATE_TRACE="$d/date.trace"
            export DATE_TRACE
            LOG="$_t01_u" pfctx_log "ERROR" "u" "ERROR" 1 "msg_e"
            LOG="$_t01_u" pfctx_log "WARN"  "u" "SKIPPED" 0 "msg_w"
            LOG="$_t01_u" pfctx_log "INFO"  "u" "OK" 0 "msg_i"
            LOG="$_t01_u" pfctx_log "DEBUG" "u" "OK" 0 "msg_d"
            _ge=$(grep -c 'msg_e' "$_t01_u" || true)
            _gw=$(grep -c 'msg_w' "$_t01_u" || true)
            _gi=$(grep -c 'msg_i' "$_t01_u" || true)
            _gd=$(grep -c 'msg_d' "$_t01_u" || true)
            _dc=$(count_lines "$d/date.trace")
            _want_dc=$((_we + _ww + _wi + _wd))
            if [ "$_ge" -ne "$_we" ] || [ "$_gw" -ne "$_ww" ] || [ "$_gi" -ne "$_wi" ] || [ "$_gd" -ne "$_wd" ] || [ "$_dc" -ne "$_want_dc" ]; then
                echo "level=$_lvl got=$_ge/$_gw/$_gi/$_gd dc=$_dc want=$_we/$_ww/$_wi/$_wd/$_want_dc"
                exit 1
            fi
        done

        # Filtered write launches ZERO external commands (even with empty PATH).
        printf 'OFF\n' > "$LL_FILE"
        : > "$_t01_u"
        PATH="/nonexistent" LOG="$_t01_u" pfctx_log "ERROR" "u" "ERROR" 1 "must_not_run_anything"
        PATH="/nonexistent" LOG="$_t01_u" pfctx_log "INFO"  "u" "OK" 0 "must_not_run_anything_2"
        [ ! -s "$_t01_u" ] || { echo "OFF wrote with empty PATH"; exit 1; }

        # Priority: file overrides PFCTX_LOG_DEBUG=1; removing file falls back to PFCTX_LOG_DEBUG=1 -> DEBUG.
        printf 'ERROR\n' > "$LL_FILE"
        : > "$_t01_u"
        LOG="$_t01_u" PFCTX_LOG_DEBUG=1 pfctx_log "DEBUG" "u" "OK" 0 "dbg_blocked_by_file"
        LOG="$_t01_u" PFCTX_LOG_DEBUG=1 pfctx_log "INFO" "u" "OK" 0 "info_blocked_by_file"
        [ ! -s "$_t01_u" ] || { echo "PFCTX_LOG_DEBUG beat file"; exit 1; }
        rm -f "$LL_FILE"
        LOG="$_t01_u" PFCTX_LOG_DEBUG=1 pfctx_log "DEBUG" "u" "OK" 0 "dbg_default"
        grep -q 'dbg_default' "$_t01_u" || { echo "PFCTX_LOG_DEBUG default missing"; exit 1; }

        # In-process accepted level beats file:
        # (a) unset/disabled -> DEFAULT (keeps PFCTX_LOG_DEBUG=1), NOT file OFF;
        # (b) invalid -> INFO (even with PFCTX_LOG_DEBUG=1!).
        printf 'OFF\n' > "$LL_FILE"
        : > "$_t01_u"
        pfctx_loglevel_apply_inproc enabled unset
        LOG="$_t01_u" PFCTX_LOG_DEBUG=1 pfctx_log "DEBUG" "u" "OK" 0 "inproc_unset_dbg"
        grep -q 'inproc_unset_dbg' "$_t01_u" || { echo "inproc unset did not keep DEBUG"; exit 1; }
        : > "$_t01_u"
        pfctx_loglevel_apply_inproc disabled off
        LOG="$_t01_u" PFCTX_LOG_DEBUG=1 pfctx_log "DEBUG" "u" "OK" 0 "inproc_no_dbg"
        grep -q 'inproc_no_dbg' "$_t01_u" || { echo "inproc NO did not keep DEBUG"; exit 1; }
        : > "$_t01_u"
        pfctx_loglevel_apply_inproc enabled invalid
        LOG="$_t01_u" PFCTX_LOG_DEBUG=1 pfctx_log "DEBUG" "u" "OK" 0 "inproc_invalid_dbg"
        LOG="$_t01_u" PFCTX_LOG_DEBUG=1 pfctx_log "INFO" "u" "OK" 0 "inproc_invalid_info"
        if grep -q 'inproc_invalid_dbg' "$_t01_u" || ! grep -q 'inproc_invalid_info' "$_t01_u"; then
            echo "inproc invalid did not force INFO over PFCTX_LOG_DEBUG=1"
            exit 1
        fi
    )
}

# ---------------------------------------------------------------- 2
# Invalid loglevel file paths (symlink, directory, FIFO under timeout) and garbage contents
# are all ignored as if absent; valid regular OFF file DOES suppress logging (control).
t02() {
    sandbox t02 || return 1
    printf 'OFF\n' > "$d/real_off"

    # Control: valid regular OFF file suppresses INFO.
    cp "$d/real_off" "$LL_FILE"
    (
        # shellcheck source=/dev/null
        . "$d/modules/lock.sh"
        PFCTX_VERSION="0.5.10" LOG="$d/t02_ctl.log" pfctx_log "INFO" "u" "OK" 0 "ctl_suppressed"
    )
    [ ! -s "$d/t02_ctl.log" ] || { echo "valid OFF did not suppress"; return 1; }
    rm -f "$LL_FILE"

    # (a) Symlink pointing to valid OFF file -> ignored (INFO still logs).
    ln -s "$d/real_off" "$LL_FILE"
    (
        # shellcheck source=/dev/null
        . "$d/modules/lock.sh"
        PFCTX_VERSION="0.5.10" LOG="$d/t02_sym.log" pfctx_log "INFO" "u" "OK" 0 "sym_ignored"
    )
    grep -q 'sym_ignored' "$d/t02_sym.log" || { echo "symlink was read"; return 1; }
    rm -f "$LL_FILE"

    # (b) Directory -> ignored.
    mkdir -p "$LL_FILE"
    (
        # shellcheck source=/dev/null
        . "$d/modules/lock.sh"
        PFCTX_VERSION="0.5.10" LOG="$d/t02_dir.log" pfctx_log "INFO" "u" "OK" 0 "dir_ignored"
    )
    grep -q 'dir_ignored' "$d/t02_dir.log" || { echo "dir broke log"; return 1; }
    rmdir "$LL_FILE"

    # (c) FIFO with no writer under timeout -> must not hang, must ignore and log INFO.
    mkfifo "$LL_FILE"
    # shellcheck disable=SC2016 # Variables expand inside the child sh -c.
    "$REAL_TIMEOUT" 3 sh -c '. "$1"; PFCTX_VERSION="0.5.10" LOG="$2" pfctx_log "INFO" "u" "OK" 0 "fifo_ignored"' \
        sh "$d/modules/lock.sh" "$d/t02_fifo.log" || { echo "FIFO hung or failed"; return 1; }
    grep -q 'fifo_ignored' "$d/t02_fifo.log" || { echo "FIFO suppressed log"; return 1; }
    rm -f "$LL_FILE"

    # (d) Garbage regular files (lowercase, spaces, CRLF, empty, 2 lines, empty 2nd line, unknown word) -> ignored.
    _i=0
    for _raw in "off\n" "OFF \n" " OFF\n" "OFF\r\n" "" "OFF\n\n" "OFF\nDEBUG\n" "WARNING\n" "VERBOSE\n"; do
        _i=$((_i + 1))
        # shellcheck disable=SC2059
        printf "$_raw" > "$LL_FILE"
        : > "$d/t02_g.log"
        (
            # shellcheck source=/dev/null
            . "$d/modules/lock.sh"
            PFCTX_VERSION="0.5.10" LOG="$d/t02_g.log" pfctx_log "INFO" "u" "OK" 0 "garbage_$_i"
        )
        grep -q "garbage_$_i" "$d/t02_g.log" || { echo "garbage case $_i suppressed log"; return 1; }
    done
}

# ---------------------------------------------------------------- 3
# Save/delete table in ContextOnly (normal and --early):
#   enabled+valid -> save (0644), unchanged when same (inode & mode untouched);
#   enabled+unset/empty -> remove, use default (keeps PFCTX_LOG_DEBUG=1);
#   enabled+invalid -> remove, INFO (even with PFCTX_LOG_DEBUG=1), one WARN without value;
#   PF_CONTEXT=NO -> remove, use default;
#   PF_CONTEXT invalid / unreadable -> keep file & previous level.
t03() {
    # (1) enabled + valid (mixed case + spaces) -> saved uppercase 0644; second run leaves file untouched.
    sandbox t03a || return 1
    ctx "PF_CONTEXT_LOG_LEVEL='  wArN  '"
    run_ctx || return 1
    if [ ! -f "$LL_FILE" ] || [ -L "$LL_FILE" ] || [ "$(cat "$LL_FILE")" != "WARN" ] \
        || [ "$(file_mode "$LL_FILE")" != "644" ] \
        || grep -q '\[INFO\]' "$LOG" \
        || [ "$(xsel '//system/hostname' "$xml_file")" != "ll-host" ]; then
        echo "t03a save"; return 1
    fi
    # Change mode to 0600 and record inode; re-run with same WARN -> must NOT touch file or re-chmod.
    chmod 0600 "$LL_FILE"
    _ino=$(file_ino "$LL_FILE")
    run_ctx || return 1
    if [ "$(file_ino "$LL_FILE")" != "$_ino" ] || [ "$(file_mode "$LL_FILE")" != "600" ]; then
        echo "t03a rewrote unchanged file"; return 1
    fi

    # (2) enabled + unset/empty -> deletes file, keeps PFCTX_LOG_DEBUG=1.
    for _val in "" "PF_CONTEXT_LOG_LEVEL=''" "PF_CONTEXT_LOG_LEVEL='   '"; do
        printf 'OFF\n' > "$LL_FILE"
        : > "$LOG"
        ctx "$_val"
        ( export PFCTX_LOG_DEBUG=1; run_ctx ) || return 1
        if [ -e "$LL_FILE" ] || ! grep -q '\[INFO\]' "$LOG"; then
            echo "t03a unset ($_val)"; return 1
        fi
    done

    # (3) enabled + invalid -> deletes file, forces INFO even with PFCTX_LOG_DEBUG=1, logs 1 WARN without secret value.
    printf 'OFF\n' > "$LL_FILE"
    : > "$LOG"
    ctx "PF_CONTEXT_LOG_LEVEL='SecretInvalidToken42'"
    ( export PFCTX_LOG_DEBUG=1; run_ctx ) || return 1
    if [ -e "$LL_FILE" ] \
        || [ "$(grep -c '\[WARN\].*PF_CONTEXT_LOG_LEVEL' "$LOG")" -ne 1 ] \
        || grep -Fq 'SecretInvalidToken42' "$LOG" \
        || grep -q '\[DEBUG\]' "$LOG" \
        || ! grep -q 'Completed run (exit_code=0)' "$LOG"; then
        echo "t03a invalid"; return 1
    fi

    # (4) PF_CONTEXT=NO -> deletes file, uses default (PF_CONTEXT=NO INFO line is logged!).
    printf 'OFF\n' > "$LL_FILE"
    : > "$LOG"
    ctx "PF_CONTEXT='NO'
PF_CONTEXT_LOG_LEVEL='OFF'"
    run_ctx || return 1
    if [ -e "$LL_FILE" ] || ! grep -q 'PF_CONTEXT=NO: the context is ignored' "$LOG"; then
        echo "t03a NO"; return 1
    fi

    # (5) PF_CONTEXT invalid -> file NOT changed (stays ERROR), ERROR line logged, INFO suppressed.
    printf 'ERROR\n' > "$LL_FILE"
    : > "$LOG"
    ctx "PF_CONTEXT='bogus'
PF_CONTEXT_LOG_LEVEL='DEBUG'"
    _rc=0
    run_ctx || _rc=$?
    if [ "$_rc" -ne 1 ] || [ "$(cat "$LL_FILE")" != "ERROR" ] \
        || ! grep -q '\[ERROR\].*PF_CONTEXT' "$LOG" || grep -q '\[INFO\]' "$LOG"; then
        echo "t03a invalid PF_CONTEXT"; return 1
    fi

    # (6) Unreadable disk / missing context.sh -> file NOT changed (stays OFF), log stays empty.
    printf 'OFF\n' > "$LL_FILE"
    : > "$LOG"
    rm -f "$d/mnt/context.sh"
    _rc=0
    ( export MOCK_MOUNT_FAIL=1; run_ctx ) || _rc=$?
    if [ "$_rc" -ne 1 ] || [ "$(cat "$LL_FILE")" != "OFF" ] || [ -s "$LOG" ]; then
        echo "t03a unreadable"; return 1
    fi

    # (7) Same table works in --early (save OFF, remove on NO, keep on invalid PF_CONTEXT).
    sandbox t03e || return 1
    ctx "PF_CONTEXT_LOG_LEVEL='OFF'"
    run_ctx --early || return 1
    if [ "$(cat "$LL_FILE")" != "OFF" ] || [ -s "$LOG" ]; then
        echo "t03e early OFF"; return 1
    fi
    ctx "PF_CONTEXT='NO'"
    run_ctx --early || return 1
    if [ -e "$LL_FILE" ] || ! grep -q 'PF_CONTEXT=NO' "$LOG"; then
        echo "t03e early NO"; return 1
    fi
    printf 'OFF\n' > "$LL_FILE"
    : > "$LOG"
    ctx "PF_CONTEXT='bogus'"
    _rc=0
    run_ctx --early || _rc=$?
    if [ "$_rc" -ne 1 ] || [ "$(cat "$LL_FILE")" != "OFF" ] || [ -s "$LOG" ]; then
        echo "t03e early invalid"; return 1
    fi
}

# ---------------------------------------------------------------- 4
# Post-source PF_CONTEXT re-check: ContextOnly accepts/persists log level ONLY AFTER
# re-checking PF_CONTEXT after sourcing. Also OFF -> DEBUG transition keeps pre-read
# lines filtered by OFF and writes post-read lines at DEBUG.
t04() {
    # (a) Isolated run sees enabled+OFF, post-source sees PF_CONTEXT=NO -> deletes file, does NOT save OFF.
    sandbox t04a || return 1
    printf 'WARN\n' > "$LL_FILE"
    # shellcheck disable=SC2016
    ctx 'PF_CONTEXT=${PFCTX_LOG:+NO}
PF_CONTEXT_LOG_LEVEL=OFF'
    run_ctx || return 1
    if [ -e "$LL_FILE" ] || ! grep -q 'PF_CONTEXT=NO: the context is ignored' "$LOG"; then
        echo "t04a"; return 1
    fi

    # (b) Isolated run sees enabled+OFF, post-source sees PF_CONTEXT=invalid -> keeps old file WARN.
    sandbox t04b || return 1
    printf 'WARN\n' > "$LL_FILE"
    # shellcheck disable=SC2016
    ctx 'PF_CONTEXT=${PFCTX_LOG:+maybe}
PF_CONTEXT_LOG_LEVEL=OFF'
    _rc=0
    run_ctx || _rc=$?
    if [ "$_rc" -ne 1 ] || [ "$(cat "$LL_FILE")" != "WARN" ]; then
        echo "t04b"; return 1
    fi

    # (c) OFF -> DEBUG transition: pre-acceptance lines (Acquired/START/Found) dropped under OFF;
    # post-acceptance lines written; file becomes DEBUG; prior lines are never erased on DEBUG -> OFF.
    sandbox t04c || return 1
    printf 'OFF\n' > "$LL_FILE"
    ctx "PF_CONTEXT_LOG_LEVEL='DEBUG'"
    run_ctx || return 1
    if [ "$(cat "$LL_FILE")" != "DEBUG" ] \
        || grep -q '=== START ContextOnly ===' "$LOG" \
        || ! grep -q 'Completed run (exit_code=0)' "$LOG"; then
        echo "t04c OFF->DEBUG"; return 1
    fi
    _before=$(count_lines "$LOG")
    ctx "PF_CONTEXT_LOG_LEVEL='OFF'"
    run_ctx || return 1
    if [ "$(cat "$LL_FILE")" != "OFF" ] \
        || [ "$(count_lines "$LOG")" -le "$_before" ] \
        || tail -n 1 "$LOG" | grep -q 'Completed run'; then
        echo "t04c DEBUG->OFF"; return 1
    fi
}

# ---------------------------------------------------------------- 5
# Write/delete failure (read-only directory, symlink target, directory target):
# emits ONE unfiltered WARN even when effective level is OFF, target is untouched,
# run succeeds (rc=0), and in-process level applies to the rest of this run.
t05() {
    # (a) Write failure when saving OFF -> 1 unfiltered WARN, rc=0, rest suppressed by OFF!
    sandbox t05a || return 1
    ctx "PF_CONTEXT_LOG_LEVEL='OFF'"
    _rc=0
    ( export MOCK_FAIL_MV_LOGLEVEL=1; run_ctx ) || _rc=$?
    if [ "$_rc" -ne 0 ] || [ -e "$LL_FILE" ] \
        || [ "$(count_lines "$LOG")" -ne 1 ] \
        || ! grep -q '\[WARN\].*\[ContextOnly\]' "$LOG" \
        || [ "$(xsel '//system/hostname' "$xml_file")" != "ll-host" ]; then
        echo "t05a ro-dir save"; return 1
    fi

    # (b) Symlink target when saving OFF -> symlink untouched, 1 unfiltered WARN, rc=0, rest suppressed!
    sandbox t05b || return 1
    printf 'KEEP\n' > "$d/sym_target"
    ln -s "$d/sym_target" "$LL_FILE"
    ctx "PF_CONTEXT_LOG_LEVEL='OFF'"
    run_ctx || return 1
    if [ ! -L "$LL_FILE" ] || [ "$(cat "$d/sym_target")" != "KEEP" ] \
        || [ "$(count_lines "$LOG")" -ne 1 ] \
        || ! grep -q '\[WARN\].*\[ContextOnly\]' "$LOG"; then
        echo "t05b symlink save"; return 1
    fi

    # (c) Directory target when removing (unset) -> directory untouched, 1 unfiltered WARN, rc=0!
    sandbox t05c || return 1
    mkdir -p "$LL_FILE"
    ctx ""
    run_ctx || return 1
    if [ ! -d "$LL_FILE" ] || [ "$(grep -c '\[WARN\].*\[ContextOnly\].*log level' "$LOG")" -ne 1 ] \
        || ! grep -q 'Completed run (exit_code=0)' "$LOG"; then
        echo "t05c dir remove"; return 1
    fi

    # (d) Remove failure on existing OFF file with PF_CONTEXT=NO -> file stays, 1 WARN, rc=0!
    sandbox t05d || return 1
    printf 'OFF\n' > "$LL_FILE"
    ctx "PF_CONTEXT='NO'"
    _rc=0
    ( export MOCK_FAIL_RM_LOGLEVEL=1; run_ctx ) || _rc=$?
    if [ "$_rc" -ne 0 ] || [ "$(cat "$LL_FILE")" != "OFF" ] \
        || ! grep -q '\[WARN\].*\[ContextOnly\]' "$LOG" \
        || ! grep -q 'PF_CONTEXT=NO: the context is ignored' "$LOG"; then
        echo "t05d ro-dir remove"; return 1
    fi
}

# ---------------------------------------------------------------- 6
# Protection against environment and context.sh (set -a), env-dependent PF_CONTEXT_LOG_LEVEL,
# secret isolation in pfctx_ctx_policy, unset of PF_CONTEXT_LOG_LEVEL before rerun,
# and startup clearing across entry points (iface-remap, queue-runner, pfctl_off, ResizeZfs, rc.d).
t06() {
    # (a) Secret never leaves isolated shell; invalid level does not change policy; cleared on error/next call.
    sandbox t06a || return 1
    (
        # shellcheck source=/dev/null
        . "$d/modules/lock.sh"
        _f="$d/p.sh"
        printf "PF_CONTEXT=YES\nPF_CONTEXT_LOG_LEVEL='MySuperSecretVal_987'\n" > "$_f"
        pfctx_ctx_policy file "$_f" || exit 1
        [ "$PFCTX_CTX_POLICY" = "enabled" ] && [ "$PFCTX_CTX_LOG_LEVEL" = "invalid" ] || exit 1
        # Shell hostile settings still classify properly.
        printf "set -a\nset -u\nIFS=x\nPATH=/nonexistent\nprintf() { return 1; }\nPF_CONTEXT=YES\nPF_CONTEXT_LOG_LEVEL='  dEbUg '\n" > "$_f"
        pfctx_ctx_policy file "$_f" || exit 1
        [ "$PFCTX_CTX_POLICY" = "enabled" ] && [ "$PFCTX_CTX_LOG_LEVEL" = "debug" ] || exit 1
        # Failure / syntax error / EXIT trap clears previous PFCTX_CTX_LOG_LEVEL.
        printf 'trap "exit 7" EXIT\nPF_CONTEXT=YES\nPF_CONTEXT_LOG_LEVEL=OFF\n' > "$_f"
        pfctx_ctx_policy file "$_f" && exit 1
        [ "$PFCTX_CTX_POLICY" = "invalid" ] && [ -z "${PFCTX_CTX_LOG_LEVEL:-}" ] || exit 1
        # Invalid PF_CONTEXT does not publish log level.
        printf 'PF_CONTEXT=bogus\nPF_CONTEXT_LOG_LEVEL=OFF\n' > "$_f"
        pfctx_ctx_policy file "$_f" && exit 1
        [ "$PFCTX_CTX_POLICY" = "invalid" ] && [ -z "${PFCTX_CTX_LOG_LEVEL:-}" ] || exit 1
    ) || { echo "t06a pfctx_ctx_policy"; return 1; }

    # (b) Exported internal vars in caller env are ignored; context.sh assignments under set -a
    # do not override logger/defer/path and do not leak exported into child processes (incl. raw PF_CONTEXT_LOG_LEVEL).
    sandbox t06b || return 1
    # shellcheck disable=SC2016
    ctx "PF_CONTEXT_LOG_LEVEL=\${PFCTX_LOG:+OFF}
_pfctx_log_level='OFF'
PFCTX_CTX_LOG_LEVEL='off'
PFCTX_LOGLEVEL_FILE='$d/evil_ll'
PFCTX_LOG_DEBUG='1'
_ctx_defer_on='0'
_ctx_defer_lock='forged_lock'
_ctx_defer_start='forged_start'
_ctx_defer_src='forged_src'
_ctx_in_signal='1'
_ctx_traps_set='0'"
    ( export ENV_DUMP_ON_DATE="$d/date.env" \
        _pfctx_log_level="OFF" PFCTX_CTX_LOG_LEVEL="off" PF_CONTEXT_LOG_LEVEL="OFF" \
        _ctx_defer_on="0" _ctx_defer_lock="env_forged" _ctx_in_signal="1" _ctx_traps_set="1"
        run_ctx ) || return 1
    if [ -e "$d/evil_ll" ] || [ -e "$LL_FILE" ] \
        || ! grep -q 'Completed run (exit_code=0)' "$LOG" \
        || grep -q 'forged' "$LOG" \
        || grep -q '\[DEBUG\]' "$LOG" \
        || grep -Eq '^(PF_CONTEXT_LOG_LEVEL|_pfctx_log_level|PFCTX_CTX_LOG_LEVEL|PFCTX_CTX_POLICY|_ctx_defer_on|_ctx_defer_lock|_ctx_defer_start|_ctx_defer_src|_ctx_in_signal|_ctx_traps_set)=' "$d/date.env"; then
        echo "t06b protection/export leak"; return 1
    fi

    # (b2) Synthetic invalid/secret PF_CONTEXT_LOG_LEVEL in context.sh (under set -a) must NOT leak to child env or log.
    sandbox t06b2 || return 1
    ctx "PF_CONTEXT_LOG_LEVEL='SecretLogLevel_LeakCheck_99'"
    ( export ENV_DUMP_ON_DATE="$d/date.env"; run_ctx ) || return 1
    if grep -q '^PF_CONTEXT_LOG_LEVEL=' "$d/date.env" \
        || grep -Fq 'SecretLogLevel_LeakCheck_99' "$d/date.env" \
        || grep -Fq 'SecretLogLevel_LeakCheck_99' "$LOG"; then
        echo "t06b2 PF_CONTEXT_LOG_LEVEL leaked to child env"; return 1
    fi

    # (b3) SIGTERM during source context.sh: _ctx_on_signal must scrub PF_CONTEXT_LOG_LEVEL and PASSWORD
    # BEFORE flushing deferred lines or calling pfctx_log (child date sees neither).
    sandbox t06b3 || return 1
    _sf="$d/in_source"
    # shellcheck disable=SC2016 # Expanded inside context.sh when sourced.
    ctx "PF_CONTEXT_LOG_LEVEL='SecretSrcTerm_88'
PASSWORD='SecretSrcPw_88'
PASSWORD_ROOT='SecretSrcRootPw_88'
if [ -n \"\${MOCK_SRC_SIG_FILE:-}\" ]; then : > \"\$MOCK_SRC_SIG_FILE\"; sleep 1; fi"
    ENV_DUMP_ON_DATE="$d/date.env" MOCK_SRC_SIG_FILE="$_sf" sh "$d/ContextOnly" >/dev/null 2>&1 &
    _pid=$!
    _w=0
    while [ ! -e "$_sf" ] && [ "$_w" -lt 80 ]; do
        sleep 0.05
        _w=$((_w + 1))
    done
    [ -e "$_sf" ] || { kill -KILL "$_pid" 2>/dev/null || true; echo "t06b3 never reached source"; return 1; }
    kill -TERM "$_pid" 2>/dev/null || true
    _rc=0
    wait "$_pid" || _rc=$?
    if [ "$_rc" -ne 130 ] || [ ! -s "$d/date.env" ] \
        || grep -Eq '^(PF_CONTEXT_LOG_LEVEL|PASSWORD|PASSWORD_ROOT|_ctx_in_signal)=' "$d/date.env" \
        || grep -Fq 'SecretSrcTerm_88' "$d/date.env" \
        || grep -Fq 'SecretSrcPw_88' "$d/date.env" \
        || grep -Fq 'SecretSrcRootPw_88' "$d/date.env"; then
        echo "t06b3 TERM during source leaked env (rc=$_rc)"; return 1
    fi

    # (b4) exit inside context.sh (env-dependent): _ctx_on_exit must scrub PF_CONTEXT_LOG_LEVEL and PASSWORD
    # BEFORE flushing deferred lines (child date sees neither).
    sandbox t06b4 || return 1
    # shellcheck disable=SC2016 # Expanded inside context.sh when sourced.
    ctx "PF_CONTEXT_LOG_LEVEL='SecretSrcExit_77'
PASSWORD='SecretSrcExitPw_77'
[ -z \"\${PFCTX_LOG:-}\" ] || exit 0"
    ( export ENV_DUMP_ON_DATE="$d/date.env"; run_ctx ) || return 1
    if [ ! -s "$d/date.env" ] \
        || grep -Eq '^(PF_CONTEXT_LOG_LEVEL|PASSWORD|PASSWORD_ROOT)=' "$d/date.env" \
        || grep -Fq 'SecretSrcExit_77' "$d/date.env" \
        || grep -Fq 'SecretSrcExitPw_77' "$d/date.env"; then
        echo "t06b4 exit during source leaked env"; return 1
    fi

    # (c) Other entry points also ignore exported _pfctx_log_level=OFF in caller env;
    # and iface-remap.sh with PF_CONTEXT=NO ignores an existing OFF file.
    sandbox t06c || return 1
    ctx "PF_CONTEXT='NO'"
    printf 'OFF\n' > "$LL_FILE"
    _pfctx_log_level="OFF" PFCTX_CONFIG_XML="$xml_file" PFCTX_BACKUP_DIR="$d/backup" sh "$d/modules/iface-remap.sh" || return 1
    grep -q '\[iface-remap\] \[RES:SKIPPED\].*PF_CONTEXT=NO' "$LOG" || { echo "t06c iface-remap NO vs OFF file"; return 1; }
    rm -f "$LL_FILE"
    : > "$LOG"
    _pfctx_log_level="OFF" PFCTX_BOOT_LOCK="$d/boot.lock" PFCTX_BOOT_STATE="$d/boot.state" sh "$RC_SERVICE" stop || return 1
    grep -q '\[rc.d/pfcontext.sh\]' "$LOG" || { echo "t06c rc.d env leak"; return 1; }

    # (d) _ctx_exec_rerun unsets PF_CONTEXT_LOG_LEVEL before exec.
    _rf="$d/rerun_ll.sh"
    awk '/^_ctx_exec_rerun\(\)/,/^}/' "$CONTEXT_ONLY" | sed 's/^[[:space:]]*exec[[:space:]].*$/    return 0/' > "$_rf"
    # shellcheck disable=SC2016
    printf '%s\n' 'PFCTX_RERUN_COUNT=0; PF_CONTEXT_LOG_LEVEL=OFF; export PF_CONTEXT_LOG_LEVEL' \
        '_ctx_exec_rerun manual' \
        '[ -z "${PF_CONTEXT_LOG_LEVEL+x}" ] && [ -z "$(env | grep "^PF_CONTEXT_LOG_LEVEL=")" ]' >> "$_rf"
    sh "$_rf" || { echo "t06d rerun unset"; return 1; }
}

# ---------------------------------------------------------------- 7
# "A+" deferred 3 startup lines: emitted exactly once when reached, never when unreached,
# across normal acceptance, OFF, PF_CONTEXT=NO, early exit, exec rerun (missing context.sh + event),
# INT/TERM signals, and untouched when a valid saved level already exists.
t07() {
    # (a) No saved file + normal INFO run -> each of the 3 lines appears exactly once.
    sandbox t07a || return 1
    ctx ""
    run_ctx || return 1
    if [ "$(grep -c 'Acquired run lock ' "$LOG")" -ne 1 ] \
        || [ "$(grep -c '=== START ContextOnly ===' "$LOG")" -ne 1 ] \
        || [ "$(grep -c '— sourcing' "$LOG")" -ne 1 ]; then
        echo "t07a normal"; return 1
    fi

    # (a2) No saved file + OFF -> all 3 deferred lines suppressed (0 bytes).
    sandbox t07a2 || return 1
    ctx "PF_CONTEXT_LOG_LEVEL='OFF'"
    run_ctx || return 1
    if [ -s "$LOG" ]; then
        echo "t07a2 OFF did not defer/suppress"; return 1
    fi

    # (b) No saved file + PF_CONTEXT=NO -> lock + START once each; sourcing 0.
    sandbox t07b || return 1
    ctx "PF_CONTEXT='NO'"
    run_ctx || return 1
    if [ "$(grep -c 'Acquired run lock ' "$LOG")" -ne 1 ] \
        || [ "$(grep -c '=== START ContextOnly ===' "$LOG")" -ne 1 ] \
        || [ "$(grep -c '— sourcing' "$LOG")" -ne 0 ]; then
        echo "t07b NO"; return 1
    fi

    # (c) Early exit before START (apply backoff exit 75) -> lock once, START 0, sourcing 0.
    sandbox t07c || return 1
    printf 'run_id=99.1\nconfig_hash=x\n' > "$d/pfcontext.apply.pending"
    printf 'state=RETRY_PENDING\ntype=cdrom\npid=1\nattempts=1\nnext_retry_at=9999999999\nrun_id=99.1\n' > "$d/events/retry.1"
    _rc=0
    ( export PFCTX_EVENT_TYPE=cdrom; run_ctx ) || _rc=$?
    if [ "$_rc" -ne 75 ] \
        || [ "$(grep -c 'Acquired run lock ' "$LOG")" -ne 1 ] \
        || [ "$(grep -c '=== START ContextOnly ===' "$LOG")" -ne 0 ] \
        || [ "$(grep -c '— sourcing' "$LOG")" -ne 0 ]; then
        echo "t07c backoff exit 75"; return 1
    fi

    # (d) Early exit after lock, before START (snapshot fail on invalid config.xml) -> lock once, START 0, sourcing 0.
    sandbox t07d || return 1
    printf 'not-xml\n' > "$xml_file"
    _rc=0
    run_ctx || _rc=$?
    if [ "$_rc" -ne 1 ] \
        || [ "$(grep -c 'Acquired run lock ' "$LOG")" -ne 1 ] \
        || [ "$(grep -c '=== START ContextOnly ===' "$LOG")" -ne 0 ] \
        || [ "$(grep -c '— sourcing' "$LOG")" -ne 0 ]; then
        echo "t07d snapshot fail"; return 1
    fi

    # (e) Missing context.sh + new event -> exec rerun: verify lines ALREADY present right at the exec boundary
    # AND verify _ctx_exec_rerun itself flushes held deferred lines before exec (fails if flush in _ctx_exec_rerun removed).
    sandbox t07e || return 1
    rm -f "$d/mnt/context.sh"
    cat > "$d/mount_hook" <<EOF
#!/bin/sh
if [ "\$#" -eq 0 ]; then exit 0; fi
if [ ! -f "$d/m_step1" ]; then
    : > "$d/m_step1"
    printf 'state=PENDING\ntype=cdrom\npid=1\ncreated_at=1\nattempts=0\nnext_retry_at=0\n' > "$d/events/ev.late"
    exit 0
fi
printf "SET_HOSTNAME='ll-host'\nETH0_MAC='02:00:00:00:00:11'\nETH0_IP='198.18.0.10'\nETH0_MASK='255.255.255.0'\nETH0_GATEWAY='198.18.0.1'\nETH0_TYPE='wan'\n" > "$d/mnt/context.sh"
exit 0
EOF
    chmod +x "$d/mount_hook"
    mkdir -p "$d/mbin"
    cp "$MOCK_BIN"/* "$d/mbin/"
    cp "$d/mount_hook" "$d/mbin/mount"
    # Snapshot $LOG on the very first line of rerun (PFCTX_RERUN_COUNT=1) to verify the exact exec boundary.
    {
        printf '#!/bin/sh\n'
        # shellcheck disable=SC2016 # Expanded inside the generated ContextOnly copy.
        printf '[ "${PFCTX_RERUN_COUNT:-0}" -eq 1 ] && cp "%s" "%s/log_at_exec" 2>/dev/null || true\n' "$LOG" "$d"
        sed -e '1d' -e "s|^PATH=.*|PATH=\"$d/mbin:$T_SYS_PATH\"|" "$d/ContextOnly"
    } > "$d/ContextOnly.m" && mv "$d/ContextOnly.m" "$d/ContextOnly"
    chmod +x "$d/ContextOnly"
    run_ctx || return 1
    if [ ! -f "$d/log_at_exec" ] \
        || [ "$(grep -c 'Acquired run lock ' "$d/log_at_exec")" -ne 1 ] \
        || [ "$(grep -c '=== START ContextOnly ===' "$d/log_at_exec")" -ne 1 ] \
        || [ "$(grep -c '— sourcing' "$d/log_at_exec")" -ne 0 ] \
        || [ "$(grep -c 'Acquired run lock ' "$LOG")" -ne 1 ] \
        || [ "$(grep -c '=== START ContextOnly ===' "$LOG")" -ne 2 ] \
        || [ "$(grep -c '— sourcing' "$LOG")" -ne 1 ]; then
        echo "t07e exec rerun boundary"; return 1
    fi
    # Direct boundary test of _ctx_exec_rerun: held deferred lines MUST flush inside _ctx_exec_rerun before exec.
    _t07_er="$d/exec_flush_check.sh"
    {
        printf '. "%s/modules/lock.sh"\n' "$d"
        awk '/^_ctx_flush_deferred\(\)/,/^}/' "$CONTEXT_ONLY"
        # shellcheck disable=SC2016 # Expanded inside the generated script, not here.
        awk '/^_ctx_exec_rerun\(\)/,/^}/' "$CONTEXT_ONLY" \
            | sed 's|^[[:space:]]*exec[[:space:]].*$|    cp "$LOG" "'"$d"'/exec_direct.log"; return 0|'
        # shellcheck disable=SC2016 # Expanded inside the generated script, not here.
        printf 'LOG="%s/exec_live.log"; : > "$LOG"; PFCTX_VERSION=0.5.10; PFCTX_RERUN_COUNT=0\n' "$d"
        printf '_ctx_defer_on=1; _ctx_defer_lock="Acquired run lock boundary"; _ctx_defer_start="=== START ContextOnly ==="; _ctx_defer_src=""\n'
        printf '_ctx_exec_rerun cdrom\n'
    } > "$_t07_er"
    sh "$_t07_er" || { echo "t07e direct exec script failed"; return 1; }
    if [ "$(grep -c 'Acquired run lock boundary' "$d/exec_direct.log")" -ne 1 ] \
        || [ "$(grep -c '=== START ContextOnly ===' "$d/exec_direct.log")" -ne 1 ]; then
        echo "t07e _ctx_exec_rerun did not flush before exec"; return 1
    fi

    # (f) SIGINT and SIGTERM before acceptance -> lock + START emitted exactly once each, sourcing 0, rc=130.
    for _sig in INT TERM; do
        sandbox "t07f_$_sig" || return 1
        ctx ""
        _sf="$d/in_mount"
        if [ "$_sig" = "INT" ]; then
            t_php_has_pcntl "$PHP_REAL" || { skip_case "php has no pcntl: cannot reset SIGINT for the background run"; return; }
            ( MOCK_MOUNT_SIGNAL_FILE="$_sf"; export MOCK_MOUNT_SIGNAL_FILE; t_exec_dfl "$PHP_REAL" INT "$d/ContextOnly" ) >/dev/null 2>&1 &
        else
            MOCK_MOUNT_SIGNAL_FILE="$_sf" sh "$d/ContextOnly" >/dev/null 2>&1 &
        fi
        _pid=$!
        _w=0
        while [ ! -e "$_sf" ] && [ "$_w" -lt 60 ]; do
            sleep 0.05
            _w=$((_w + 1))
        done
        [ -e "$_sf" ] || { kill -KILL "$_pid" 2>/dev/null || true; echo "t07f_$_sig never reached mount"; return 1; }
        kill -"$_sig" "$_pid" 2>/dev/null || true
        _rc=0
        wait "$_pid" || _rc=$?
        if [ "$_rc" -ne 130 ] \
            || [ "$(grep -c 'Acquired run lock ' "$LOG")" -ne 1 ] \
            || [ "$(grep -c '=== START ContextOnly ===' "$LOG")" -ne 1 ] \
            || [ "$(grep -c '— sourcing' "$LOG")" -ne 0 ] \
            || [ "$(grep -c "Interrupted by signal $_sig" "$LOG")" -ne 1 ]; then
            echo "t07f_$_sig rc=$_rc"; return 1
        fi
    done

    # (g) Valid saved level INFO at start -> NO deferral (Acquired run lock is written BEFORE snapshot error).
    sandbox t07g || return 1
    printf 'INFO\n' > "$LL_FILE"
    printf 'not-xml\n' > "$xml_file"
    _rc=0
    run_ctx || _rc=$?
    _l_lock=$(grep -n 'Acquired run lock ' "$LOG" | head -n 1 | cut -d: -f1)
    _l_err=$(grep -n 'not a valid pfSense XML' "$LOG" | head -n 1 | cut -d: -f1)
    if [ "$_rc" -ne 1 ] || [ -z "$_l_lock" ] || [ -z "$_l_err" ] || [ "$_l_lock" -ge "$_l_err" ]; then
        echo "t07g valid saved level order"; return 1
    fi

    # (h) Signal (TERM and INT) arriving during the first date(1) inside _ctx_flush_deferred:
    # MUST NOT lose or duplicate any of the 3 reached lines, and MUST still handle the signal (rc=130).
    for _sig in TERM INT; do
        sandbox "t07h_$_sig" || return 1
        ctx ""
        _sf="$d/in_flush_date"
        if [ "$_sig" = "INT" ]; then
            t_php_has_pcntl "$PHP_REAL" || { skip_case "php has no pcntl: cannot reset SIGINT for the background run"; return; }
            ( MOCK_DATE_SIG_FILE="$_sf"; export MOCK_DATE_SIG_FILE; t_exec_dfl "$PHP_REAL" INT "$d/ContextOnly" ) >/dev/null 2>&1 &
        else
            MOCK_DATE_SIG_FILE="$_sf" sh "$d/ContextOnly" >/dev/null 2>&1 &
        fi
        _pid=$!
        _w=0
        while [ ! -e "$_sf" ] && [ "$_w" -lt 80 ]; do
            sleep 0.05
            _w=$((_w + 1))
        done
        [ -e "$_sf" ] || { kill -KILL "$_pid" 2>/dev/null || true; echo "t07h_$_sig never reached flush date"; return 1; }
        kill -"$_sig" "$_pid" 2>/dev/null || true
        _rc=0
        wait "$_pid" || _rc=$?
        if [ "$_rc" -ne 130 ] \
            || [ "$(grep -c 'Acquired run lock ' "$LOG")" -ne 1 ] \
            || [ "$(grep -c '=== START ContextOnly ===' "$LOG")" -ne 1 ] \
            || [ "$(grep -c '— sourcing' "$LOG")" -ne 1 ] \
            || [ "$(grep -c "Interrupted by signal $_sig" "$LOG")" -ne 1 ]; then
            echo "t07h_$_sig rc=$_rc lock=$(grep -c 'Acquired run lock ' "$LOG") start=$(grep -c '=== START ContextOnly ===' "$LOG") src=$(grep -c '— sourcing' "$LOG")"; return 1
        fi
    done

    # (i) Exit before acceptance when another process saved OFF after startup:
    # deferred lines MUST still be emitted using the default threshold (contract v3).
    sandbox t07i || return 1
    rm -f "$d/mnt/context.sh"
    _rc=0
    ( export MOCK_MOUNT_WRITE_OFF="$LL_FILE" MOCK_MOUNT_FAIL=1; run_ctx ) || _rc=$?
    if [ "$_rc" -ne 1 ] \
        || [ "$(cat "$LL_FILE")" != "OFF" ] \
        || [ "$(grep -c 'Acquired run lock ' "$LOG")" -ne 1 ] \
        || [ "$(grep -c '=== START ContextOnly ===' "$LOG")" -ne 1 ] \
        || [ "$(grep -c '— sourcing' "$LOG")" -ne 0 ]; then
        echo "t07i default-threshold flush before acceptance failed"; return 1
    fi

    # (j) Inherited _PFCTX_PARENT_TERM_TRAP / _ctx_traps_set in caller env must NOT change behavior
    # when TERM hits early backoff flush (before traps are installed): rc must be identical with and without it.
    _rc_clean=""
    _rc_env=""
    for _mode in clean inherited; do
        sandbox "t07j_$_mode" || return 1
        printf 'run_id=99.1\nconfig_hash=x\n' > "$d/pfcontext.apply.pending"
        printf 'state=RETRY_PENDING\ntype=cdrom\npid=1\nattempts=1\nnext_retry_at=9999999999\nrun_id=99.1\n' > "$d/events/retry.1"
        _sf="$d/in_backoff_date"
        if [ "$_mode" = "inherited" ]; then
            _PFCTX_PARENT_TERM_TRAP="_ctx_on_signal TERM" _ctx_traps_set="1" \
                PFCTX_EVENT_TYPE=cdrom MOCK_DATE_SIG_FILE="$_sf" sh "$d/ContextOnly" >/dev/null 2>&1 &
        else
            PFCTX_EVENT_TYPE=cdrom MOCK_DATE_SIG_FILE="$_sf" sh "$d/ContextOnly" >/dev/null 2>&1 &
        fi
        _pid=$!
        _w=0
        while [ ! -e "$_sf" ] && [ "$_w" -lt 80 ]; do
            sleep 0.05
            _w=$((_w + 1))
        done
        [ -e "$_sf" ] || { kill -KILL "$_pid" 2>/dev/null || true; echo "t07j_$_mode never reached backoff date"; return 1; }
        kill -TERM "$_pid" 2>/dev/null || true
        _rc=0
        wait "$_pid" || _rc=$?
        if grep -q 'Interrupted by signal TERM' "$LOG"; then
            echo "t07j_$_mode ran _ctx_on_signal before traps were installed (rc=$_rc)"; return 1
        fi
        if [ "$_mode" = "clean" ]; then _rc_clean="$_rc"; else _rc_env="$_rc"; fi
    done
    if [ "$_rc_clean" != "$_rc_env" ] || [ "$_rc_clean" -eq 130 ]; then
        echo "t07j rc mismatch clean=$_rc_clean inherited=$_rc_env"; return 1
    fi
}

# ---------------------------------------------------------------- 8
# Real first-boot order with PF_CONTEXT_LOG_LEVEL=OFF produces a 0-byte context.log:
#   1) iface-remap.sh (remaps re1 -> vtnet0, applies OFF in-proc, does not create file);
#   2) ContextOnly --early (writes config.xml, saves OFF to loglevel file);
#   3) deferred devd event while /var/run/booting exists (rc=75);
#   4) boot service rc.d/pfcontext.sh _worker (ResizeZfs + ContextOnly boot);
#   5) queue-runner.sh + pfctl_off.
t08() {
    sandbox t08 || return 1
    cat > "$xml_file" <<'EOF'
<?xml version="1.0"?>
<pfsense>
  <system><hostname>old-host</hostname><domain>localdomain</domain></system>
  <interfaces>
    <wan><descr>WAN</descr><enable/><if>re1</if><spoofmac>02:00:00:00:00:11</spoofmac></wan>
  </interfaces>
</pfsense>
EOF
    ctx "PF_CONTEXT_LOG_LEVEL='OFF'"

    # 1) iface-remap.sh: remaps re1 -> vtnet0, must NOT write loglevel file, must write 0 bytes to LOG.
    PFCTX_CONFIG_XML="$xml_file" PFCTX_BACKUP_DIR="$d/backup" sh "$d/modules/iface-remap.sh" || return 1
    if [ "$(xsel '//interfaces/wan/if' "$xml_file")" != "vtnet0" ] || [ -e "$LL_FILE" ] || [ -s "$LOG" ]; then
        echo "t08 step1 iface-remap"; return 1
    fi

    # 2) ContextOnly --early: writes context into config.xml, saves OFF to LL_FILE, 0 bytes to LOG.
    run_ctx --early || return 1
    if [ "$(cat "$LL_FILE")" != "OFF" ] \
        || [ "$(xsel '//interfaces/wan/ipaddr' "$xml_file")" != "198.18.0.10" ] \
        || [ -s "$LOG" ]; then
        echo "t08 step2 early"; return 1
    fi

    # 3) Deferred devd event while booting: rc=75, event queued in $d/events/ev.*, 0 bytes to LOG.
    : > "$d/booting"
    _rc=0
    ( export PFCTX_EVENT_TYPE=ifattach; run_ctx ) || _rc=$?
    if [ "$_rc" -ne 75 ] || [ -s "$LOG" ] \
        || [ "$(ev_count -name 'ev.*')" -ne 1 ] \
        || ! grep -q '^type=ifattach$' "$d"/events/ev.*; then
        echo "t08 step3 deferred/queue"; return 1
    fi
    rm -f "$d/booting"

    # 4) Boot service worker (ResizeZfs + ContextOnly boot): completes, consumes queued devd event,
    # creates firstboot, 0 bytes to LOG.
    PFCTX_BOOT_WORKER_ID=b1 sh "$RC_SERVICE" _worker || return 1
    if ! grep -q '^state=COMPLETED$' "$d/boot.state" || [ ! -f "$d/firstboot" ] || [ -s "$LOG" ] \
        || [ "$(ev_count -name 'ev.*')" -ne 0 ] \
        || [ "$(ev_count -name 'inflight.*')" -ne 0 ] \
        || [ "$(ev_count -name 'retry.*')" -ne 0 ] \
        || [ "$(ev_count -name 'failed.*')" -ne 0 ]; then
        echo "t08 step4 boot/consume"; return 1
    fi

    # 5) queue-runner.sh + pfctl_off: both read OFF from LL_FILE, 0 bytes to LOG.
    sh "$d/modules/queue-runner.sh" || return 1
    echo 1 > "$d/pfctlcontext.pid"
    sh "$d/modules/pfctl_off" || return 1
    if [ "$(cat "$d/pfctl.state")" != "Disabled" ] || [ -s "$LOG" ]; then
        echo "t08 step5 cron"; return 1
    fi
}

# ---------------------------------------------------------------- 9
# Unreadable context disk without a saved loglevel file STILL logs diagnostics in
# iface-remap.sh, ContextOnly --early, and normal ContextOnly; with saved OFF it stays silent.
t09() {
    sandbox t09 || return 1
    echo "not an ISO" > "$d/context.iso"
    : > "$d/iso9660_CONTEXT"
    PFCTX_CONFIG_XML="$xml_file" PFCTX_BACKUP_DIR="$d/backup" sh "$d/modules/iface-remap.sh" || return 1
    grep -q '\[WARN\].*\[iface-remap\]' "$LOG" || { echo "t09 iface-remap"; return 1; }

    : > "$LOG"
    rm -f "$d/mnt/context.sh"
    ( export MOCK_MOUNT_FAIL=1; run_ctx --early ) || return 1
    if ! grep -q '\[WARN\].*\[ContextOnly\].*cannot mount' "$LOG" || ! grep -q 'Acquired run lock ' "$LOG"; then
        echo "t09 early"; return 1
    fi

    : > "$LOG"
    _rc=0
    ( export MOCK_MOUNT_FAIL=1; run_ctx ) || _rc=$?
    if [ "$_rc" -ne 1 ] || ! grep -q '\[ERROR\].*\[ContextOnly\].*Failed to mount' "$LOG" || ! grep -q 'Acquired run lock ' "$LOG"; then
        echo "t09 normal"; return 1
    fi

    # With saved OFF file, unreadable disk produces 0 bytes and leaves OFF untouched.
    printf 'OFF\n' > "$LL_FILE"
    : > "$LOG"
    PFCTX_CONFIG_XML="$xml_file" PFCTX_BACKUP_DIR="$d/backup" sh "$d/modules/iface-remap.sh" || return 1
    _rc=0
    ( export MOCK_MOUNT_FAIL=1; run_ctx ) || _rc=$?
    if [ "$_rc" -ne 1 ] || [ -s "$LOG" ] || [ "$(cat "$LL_FILE")" != "OFF" ]; then
        echo "t09 with OFF"; return 1
    fi
}

# ---------------------------------------------------------------- 10
# pfcontext-golden-image --all removes loglevel under locks; if loglevel cannot be removed
# or is a symlink/directory, preparation fails and VM is NOT powered off. --check / --verify-clone unchanged.
t10_setup_gi() {
    S="$TMPDIR_ROOT/$1"
    mkdir -p "$S/conf/backup" "$S/state" "$S/run" "$S/ev" "$S/ssh" "$S/root/.ssh" "$S/log" "$S/bin" "$S/tmp"
    cat > "$S/conf/config.xml" <<EOF
<?xml version="1.0"?>
<pfsense>
  <system>
    <hostname>tmpl</hostname>
    <domain>localdomain</domain>
    <webgui><ssl-certref>cert1</ssl-certref></webgui>
    <user>
      <name>admin</name>
      <bcrypt-hash>$("$PHP_REAL" -r 'echo password_hash("p", PASSWORD_BCRYPT);')</bcrypt-hash>
    </user>
  </system>
  <cert>
    <refid>cert1</refid>
    <descr>GUI default (123)</descr>
    <crt>Q0VSVA==</crt>
    <prv>UFJW</prv>
  </cert>
  <interfaces>
    <wan><descr>WAN</descr><if>vtnet0</if></wan>
  </interfaces>
</pfsense>
EOF
    printf 'Q0VSVA==' | sha256sum | awk '{print $1}' > "$S/state/webgui.cert.installed"
    printf 'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAITestKey\n' > "$S/ssh/ssh_host_ed25519_key.pub"
    printf 'ed25519 %s\n' "$(sha256sum < "$S/ssh/ssh_host_ed25519_key.pub" | awk '{print $1}')" > "$S/state/sshkeys.installed"
    : > "$S/run/hold"
    : > "$S/log/context.log"
    cat > "$S/bin/xml" <<EOF
#!/bin/sh
exec "$REAL_XMLSTARLET" "\$@"
EOF
    cat > "$S/bin/php" <<EOF
#!/bin/sh
exec "$PHP_REAL" "\$@"
EOF
    cat > "$S/bin/pkg" <<'EOF'
#!/bin/sh
exit 0
EOF
    cat > "$S/bin/pfSsh.php" <<'EOF'
#!/bin/sh
exit 0
EOF
    : > "$S/cp"
    cat > "$S/bin/shutdown" <<EOF
#!/bin/sh
echo "shutdown \$*" >> "$S/shutdown.calls"
exit 0
EOF
    chmod +x "$S/bin"/*
}

t10_run_gi() {
    t_lock_tool_install "$S/bin" || return 1
    t_hash_tools_install "$S/bin" || return 1
    PATH="$S/bin:$T_SYS_PATH" TMPDIR="$S/tmp" \
        PFCTX_MODULES_DIR="$SRC_DIR/etc/context.d/modules" \
        PFCTX_STATE_DIR="$S/state" PFCTX_XML_FILE="$S/conf/config.xml" \
        PFCTX_RUN_LOCK="$S/run/pf.lock" PFCTX_RESIZE_LOCK="$S/run/rz.lock" \
        PFCTX_CONFIG_LOCK="$S/run/cfg.lock" PFCTX_CONFIG_CACHE="$S/run/cfg.cache" \
        PFCTX_EVENT_DIR="$S/ev" PFCTX_FIRSTBOOT_FLAG="$S/state/firstboot" \
        PFCTX_LOGLEVEL_FILE="$S/state/loglevel" \
        PFCTX_PKG_BUSY_FILE="$S/run/pkg.busy" PFCTX_CERT_HOLD="$S/run/hold" \
        PFCTX_CERT_STATE="$S/state/webgui.cert.installed" PFCTX_SSHKEY_STATE="$S/state/sshkeys.installed" \
        PFCTX_SSH_DIR="$S/ssh" PFCTX_APPLY_PENDING_FILE="$S/run/apply.pending" \
        PFCTX_DNS_PENDING_FILE="$S/run/dns.pending" PFCTX_CHANGEPASS="$S/cp" PFCTX_ROOT_HOME="$S/root" \
        PFCTX_LOG="$S/log/context.log" PFCTX_LOG_DIR="$S/log" \
        PFCTX_GI_ALLOW_NONROOT=1 \
        sh "$GOLDEN_BIN" "$@" > "$S/out" 2>&1
}

t10() {
    # (a) --check ignores loglevel; --all removes regular loglevel and powers off.
    t10_setup_gi t10a
    printf 'OFF\n' > "$S/state/loglevel"
    t10_run_gi --check || { echo "t10a check failed"; return 1; }
    [ -f "$S/state/loglevel" ] || { echo "t10a check removed loglevel"; return 1; }
    t10_run_gi --all --keep-admin-password --yes || { echo "t10a all failed"; return 1; }
    if [ -e "$S/state/loglevel" ] || [ ! -s "$S/shutdown.calls" ]; then
        echo "t10a all state"; return 1
    fi

    # (b) Symlink at loglevel -> --all fails, symlink untouched, NO shutdown, NO manifest!
    t10_setup_gi t10b
    printf 'OFF\n' > "$S/keep_me"
    ln -s "$S/keep_me" "$S/state/loglevel"
    _rc=0
    t10_run_gi --all --keep-admin-password --yes || _rc=$?
    if [ "$_rc" -ne 1 ] || [ ! -L "$S/state/loglevel" ] || [ ! -f "$S/keep_me" ] \
        || [ -e "$S/shutdown.calls" ] || [ -e "$S/state/golden-image.manifest" ]; then
        echo "t10b symlink rc=$_rc"; return 1
    fi

    # (c) Directory at loglevel -> --all fails, dir untouched, NO shutdown, NO manifest!
    t10_setup_gi t10c
    mkdir -p "$S/state/loglevel"
    _rc=0
    t10_run_gi --all --keep-admin-password --yes || _rc=$?
    if [ "$_rc" -ne 1 ] || [ ! -d "$S/state/loglevel" ] \
        || [ -e "$S/shutdown.calls" ] || [ -e "$S/state/golden-image.manifest" ]; then
        echo "t10c dir rc=$_rc"; return 1
    fi

    # (d) Remove failure on regular loglevel -> --all fails, file stays, NO shutdown!
    t10_setup_gi t10d
    printf 'OFF\n' > "$S/state/loglevel"
    cat > "$S/bin/rm" <<EOF
#!/bin/sh
for _rm_a in "\$@"; do
    case "\$_rm_a" in *loglevel) exit 1 ;; esac
done
exec "$REAL_RM" "\$@"
EOF
    chmod +x "$S/bin/rm"
    _rc=0
    t10_run_gi --all --keep-admin-password --yes || _rc=$?
    if [ "$_rc" -ne 1 ] || [ ! -f "$S/state/loglevel" ] || [ -e "$S/shutdown.calls" ]; then
        echo "t10d ro-dir rc=$_rc"; return 1
    fi
}

# ---------------------------------------------------------------- 11
# pkg/pkg-pre-deinstall: full removal deletes PKG_ROOTDIR/etc/context.d/loglevel;
# upgrade (PKG_UPGRADE=true) preserves it; failure/non-regular target warns on stderr and exits 0.
t11() {
    # (a) Full removal deletes regular loglevel cleanly.
    _r="$TMPDIR_ROOT/t11a"
    mkdir -p "$_r/var/run" "$_r/etc/context.d"
    printf 'OFF\n' > "$_r/etc/context.d/loglevel"
    PKG_ROOTDIR="$_r" PKG_UPGRADE="" sh "$PRE_DEINSTALL" 2>"$_r/err" || return 1
    if [ -e "$_r/etc/context.d/loglevel" ] || [ -s "$_r/err" ]; then
        echo "t11a full remove"; return 1
    fi

    # (b) Upgrade preserves loglevel.
    _r="$TMPDIR_ROOT/t11b"
    mkdir -p "$_r/var/run" "$_r/etc/context.d"
    printf 'WARN\n' > "$_r/etc/context.d/loglevel"
    PKG_ROOTDIR="$_r" PKG_UPGRADE="true" sh "$PRE_DEINSTALL" 2>"$_r/err" || return 1
    if [ "$(cat "$_r/etc/context.d/loglevel")" != "WARN" ]; then
        echo "t11b upgrade"; return 1
    fi

    # (c) Symlink on full removal -> warns on stderr, leaves symlink untouched, exits 0.
    _r="$TMPDIR_ROOT/t11c"
    mkdir -p "$_r/var/run" "$_r/etc/context.d"
    printf 'OFF\n' > "$_r/keep"
    ln -s "$_r/keep" "$_r/etc/context.d/loglevel"
    PKG_ROOTDIR="$_r" PKG_UPGRADE="" sh "$PRE_DEINSTALL" 2>"$_r/err" || return 1
    if [ ! -L "$_r/etc/context.d/loglevel" ] || ! grep -q 'WARNING' "$_r/err"; then
        echo "t11c symlink"; return 1
    fi

    # (d) Remove failure on full removal -> warns on stderr, file stays, exits 0.
    _r="$TMPDIR_ROOT/t11d"
    mkdir -p "$_r/var/run" "$_r/etc/context.d" "$_r/bin"
    printf 'OFF\n' > "$_r/etc/context.d/loglevel"
    cat > "$_r/bin/rm" <<EOF
#!/bin/sh
for _rm_a in "\$@"; do
    case "\$_rm_a" in *loglevel) exit 1 ;; esac
done
exec "$REAL_RM" "\$@"
EOF
    chmod +x "$_r/bin/rm"
    _rc=0
    PATH="$_r/bin:$PATH" PKG_ROOTDIR="$_r" PKG_UPGRADE="" sh "$PRE_DEINSTALL" 2>"$_r/err" || _rc=$?
    if [ "$_rc" -ne 0 ] || [ ! -f "$_r/etc/context.d/loglevel" ] || ! grep -q 'WARNING' "$_r/err"; then
        echo "t11d ro-dir rc=$_rc"; return 1
    fi
}

# ---------------------------------------------------------------- 12
# readonly variables in context.sh:
#   - readonly PF_CONTEXT_LOG_LEVEL: normal run (rc=0), TERM during source (rc=130),
#     exit 7 during source (rc=7), and _ctx_exec_rerun all succeed and clean up pfctx_base.*;
#   - readonly PASSWORD during exit 7 or TERM in source: EXIT/signal cleanup still finishes
#     and removes pfctx_base.*;
#   - readonly PASSWORD on normal post-source path keeps pre-stage-4 abort behavior (unset PASSWORD)
#     while EXIT handler still cleans up pfctx_base.*.
t12() {
    # (a) Normal run with readonly PF_CONTEXT_LOG_LEVEL='INFO' -> rc=0, saved INFO, no leftover pfctx_base.*.
    sandbox t12a || return 1
    ctx "readonly PF_CONTEXT_LOG_LEVEL='INFO'"
    _rc=0
    run_ctx || _rc=$?
    if [ "$_rc" -ne 0 ] || [ "$(cat "$LL_FILE" 2>/dev/null || true)" != "INFO" ] \
        || [ "$(xsel '//system/hostname' "$xml_file")" != "ll-host" ] \
        || [ -n "$(find "$d/tmp" -maxdepth 1 -name 'pfctx_base.*')" ]; then
        echo "t12a normal readonly PF_CONTEXT_LOG_LEVEL rc=$_rc"; return 1
    fi

    # (b) TERM during source with readonly PF_CONTEXT_LOG_LEVEL -> rc=130, no leftover pfctx_base.*, lock free.
    sandbox t12b || return 1
    _sf="$d/in_src_ro"
    # shellcheck disable=SC2016 # Expanded inside context.sh when sourced.
    ctx "readonly PF_CONTEXT_LOG_LEVEL='INFO'
if [ -n \"\${MOCK_SRC_SIG_FILE:-}\" ]; then : > \"\$MOCK_SRC_SIG_FILE\"; sleep 1; fi"
    MOCK_SRC_SIG_FILE="$_sf" sh "$d/ContextOnly" >/dev/null 2>&1 &
    _pid=$!
    _w=0
    while [ ! -e "$_sf" ] && [ "$_w" -lt 80 ]; do sleep 0.05; _w=$((_w + 1)); done
    [ -e "$_sf" ] || { kill -KILL "$_pid" 2>/dev/null || true; echo "t12b never reached source"; return 1; }
    kill -TERM "$_pid" 2>/dev/null || true
    _rc=0
    wait "$_pid" || _rc=$?
    if [ "$_rc" -ne 130 ] || [ -n "$(find "$d/tmp" -maxdepth 1 -name 'pfctx_base.*')" ] \
        || ! t_lock_try "$PFCTX_RUN_LOCK"; then
        echo "t12b TERM readonly PF_CONTEXT_LOG_LEVEL rc=$_rc"; return 1
    fi

    # (c) exit 7 inside context.sh with readonly PF_CONTEXT_LOG_LEVEL -> rc=7, no leftover pfctx_base.*, lock free.
    sandbox t12c || return 1
    # shellcheck disable=SC2016 # Expanded inside context.sh when sourced.
    ctx "readonly PF_CONTEXT_LOG_LEVEL='INFO'
[ -z \"\${PFCTX_LOG:-}\" ] || exit 7"
    _rc=0
    run_ctx || _rc=$?
    if [ "$_rc" -ne 7 ] || [ -n "$(find "$d/tmp" -maxdepth 1 -name 'pfctx_base.*')" ] \
        || ! t_lock_try "$PFCTX_RUN_LOCK"; then
        echo "t12c exit 7 readonly PF_CONTEXT_LOG_LEVEL rc=$_rc"; return 1
    fi

    # (d) exit 7 and TERM inside context.sh with readonly PASSWORD -> handlers still clean pfctx_base.* and keep rc 7/130.
    sandbox t12d_exit || return 1
    # shellcheck disable=SC2016 # Expanded inside context.sh when sourced.
    ctx "readonly PASSWORD='RoExitPw7'
[ -z \"\${PFCTX_LOG:-}\" ] || exit 7"
    _rc=0
    run_ctx || _rc=$?
    if [ "$_rc" -ne 7 ] || [ -n "$(find "$d/tmp" -maxdepth 1 -name 'pfctx_base.*')" ] \
        || ! t_lock_try "$PFCTX_RUN_LOCK"; then
        echo "t12d_exit readonly PASSWORD rc=$_rc"; return 1
    fi

    sandbox t12d_term || return 1
    _sf="$d/in_src_ropw"
    # shellcheck disable=SC2016 # Expanded inside context.sh when sourced.
    ctx "readonly PASSWORD='RoTermPw'
if [ -n \"\${MOCK_SRC_SIG_FILE:-}\" ]; then : > \"\$MOCK_SRC_SIG_FILE\"; sleep 1; fi"
    MOCK_SRC_SIG_FILE="$_sf" sh "$d/ContextOnly" >/dev/null 2>&1 &
    _pid=$!
    _w=0
    while [ ! -e "$_sf" ] && [ "$_w" -lt 80 ]; do sleep 0.05; _w=$((_w + 1)); done
    [ -e "$_sf" ] || { kill -KILL "$_pid" 2>/dev/null || true; echo "t12d_term never reached source"; return 1; }
    kill -TERM "$_pid" 2>/dev/null || true
    _rc=0
    wait "$_pid" || _rc=$?
    if [ "$_rc" -ne 130 ] || [ -n "$(find "$d/tmp" -maxdepth 1 -name 'pfctx_base.*')" ] \
        || ! t_lock_try "$PFCTX_RUN_LOCK"; then
        echo "t12d_term readonly PASSWORD rc=$_rc"; return 1
    fi

    # (e) _ctx_exec_rerun with readonly PF_CONTEXT_LOG_LEVEL does not abort before exec.
    sandbox t12e || return 1
    _rf="$d/rerun_ro.sh"
    awk '/^_ctx_exec_rerun\(\)/,/^}/' "$CONTEXT_ONLY" | sed 's/^[[:space:]]*exec[[:space:]].*$/    return 0/' > "$_rf"
    printf '%s\n' 'PFCTX_RERUN_COUNT=0; readonly PF_CONTEXT_LOG_LEVEL=INFO' '_ctx_exec_rerun manual' >> "$_rf"
    sh "$_rf" >/dev/null 2>&1 || { echo "t12e _ctx_exec_rerun aborted on readonly PF_CONTEXT_LOG_LEVEL"; return 1; }

    # (f) Control: readonly PASSWORD on normal post-source path still aborts (unchanged from 89bdb57),
    # and _ctx_on_exit still cleans up pfctx_base.*.
    sandbox t12f || return 1
    ctx "readonly PASSWORD='RoNormalPw'"
    _rc=0
    ( export ENV_DUMP_ON_DATE="$d/date.env"; run_ctx ) >/dev/null 2>&1 || _rc=$?
    if [ "$_rc" -eq 0 ] || [ -n "$(find "$d/tmp" -maxdepth 1 -name 'pfctx_base.*')" ] \
        || ! t_lock_try "$PFCTX_RUN_LOCK"; then
        echo "t12f readonly PASSWORD control rc=$_rc"; return 1
    fi
}

run_case 1 "Уровни и фильтр (0 процессов на отфильтрованной записи, без кэша, приоритеты)" t01
run_case 2 "Негодный файл loglevel (symlink, каталог, FIFO под timeout, мусор) и контроль валидного OFF" t02
run_case 3 "Таблица сохранения/удаления в ContextOnly (обычный и --early, 0644, совпавший не трогается)" t03
run_case 4 "Принятие только после повторной проверки PF_CONTEXT; смена OFF -> DEBUG -> OFF" t04
run_case 5 "Отказ записи/удаления даёт одну нефильтруемую строку WARN, цель не трогается, прогон не падает" t05
run_case 6 "Изоляция секрета в pfctx_ctx_policy, защита от окружения и context.sh (set -a), unset перед rerun" t06
run_case 7 "Три отложенные строки «А+» на всех путях (принятие, OFF, NO, выход, exec, INT/TERM, валидный файл)" t07
run_case 8 "Порядок первой загрузки (iface-remap -> --early -> отложенное событие -> boot -> cron) с OFF = 0 байт" t08
run_case 9 "Нечитаемый диск без файла (лог пишется) и с сохранённым OFF (тишина)" t09
run_case 10 "pfcontext-golden-image --all удаляет loglevel; отказ/symlink/каталог — ошибка без выключения VM" t10
run_case 11 "pkg-pre-deinstall: удаление при полном удалении, сохранение при upgrade, предупреждение при неудаче" t11
run_case 12 "readonly в context.sh: PF_CONTEXT_LOG_LEVEL не ломает прогон/TERM/exit/rerun; EXIT/TERM чистят pfctx_base.*" t12

run_cases_wait

echo "SUMMARY: PASS=$PASS_COUNT FAIL=$FAIL_COUNT SKIP=$SKIP_COUNT"
[ "$FAIL_COUNT" -eq 0 ]
