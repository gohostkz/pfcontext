#!/bin/sh
# =============================================================================
# Suite: tests/test_policy_disable.sh
# Purpose: PF_CONTEXT (stage 3). NO ignores the context in every entry point that
#   reads it (ContextOnly, ContextOnly --early, modules/iface-remap.sh, modules/pfctl_off,
#   the apply wakeup of queue-runner.sh); disk growth, SSH host keys, the web GUI
#   certificate and the DHCP cleanup still run. An invalid value applies nothing and fails
#   once; YES (or no value) applies the context, also right after NO.
# Inputs: PFCTX_SRC_DIR (tree under test, default: this repository), PHP_BINARY,
#   XMLSTARLET_BINARY, PFCTX_CASE_JOBS, PFCTX_DEBUG.
# Outputs: one result row per case and "SUMMARY: PASS=n FAIL=n SKIP=n"; exit 1 on a FAIL.
# Dependencies: tests/lib_common.sh, tests/lib_netmock.sh, php, xmlstarlet, md5sum, tar.
# Modified files: only its own mktemp directory (removed on exit).
# Side effects: none outside the sandbox; every OS command that changes state is a mock.
# FreeBSD / pfSense specifics: a tar archive with context.sh stands in for the context ISO
#   (bsdtar reads both the same way); mount(8) is a mock and the "mounted" context.sh is a file.
# =============================================================================
set -u

SCRIPT_DIR=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
# shellcheck source=tests/lib_common.sh
. "$SCRIPT_DIR/lib_common.sh"
# shellcheck source=tests/lib_netmock.sh
. "$SCRIPT_DIR/lib_netmock.sh"
REPO_DIR=$(CDPATH='' cd -- "$SCRIPT_DIR/.." && pwd)
SRC_DIR="${PFCTX_SRC_DIR:-$REPO_DIR}"

CONTEXT_ONLY="$SRC_DIR/etc/context.d/ContextOnly"
PFCTL_OFF="$SRC_DIR/etc/context.d/modules/pfctl_off"
RC_SERVICE="$SRC_DIR/usr/local/etc/rc.d/pfcontext.sh"
FIXTURE_XML="$SCRIPT_DIR/fixtures/config.xml"

PASS_COUNT=0
FAIL_COUNT=0
SKIP_COUNT=0

PHP_REAL=$(first_executable "${PHP_BINARY:-php}" php php8.3 /opt/pf/php-tools/extracted/usr/bin/php8.3 || true)
REAL_XMLSTARLET=$(first_executable "${XMLSTARLET_BINARY:-xmlstarlet}" xmlstarlet xml /opt/pf/php-tools/extracted/usr/bin/xmlstarlet || true)
REAL_MD5SUM=$(first_executable md5sum || true)
if [ -z "$PHP_REAL" ] || [ -z "$REAL_XMLSTARLET" ] || [ -z "$REAL_MD5SUM" ] || [ -z "$T_LOCK_BIN" ] \
    || ! command -v tar >/dev/null 2>&1; then
    report_case "0" "Dependencies (php, xmlstarlet, md5sum, lockf|flock, tar)" "SKIP" "dependency_missing"
    echo "SUMMARY: PASS=$PASS_COUNT FAIL=$FAIL_COUNT SKIP=$SKIP_COUNT"
    exit 0
fi
for _req in "$CONTEXT_ONLY" "$PFCTL_OFF" "$RC_SERVICE" "$FIXTURE_XML"; do
    if [ ! -f "$_req" ]; then
        report_case "0" "Project file $_req" "FAIL" "missing_required_file"
        echo "SUMMARY: PASS=$PASS_COUNT FAIL=1 SKIP=$SKIP_COUNT"
        exit 1
    fi
done

PFCTX_CASE_JOBS="${PFCTX_CASE_JOBS:-4}"
TMPDIR_ROOT=$(umask 077 && mktemp -d "${TMPDIR:-/tmp}/pfctx_policy.XXXXXX")
trap 'rm -rf "$TMPDIR_ROOT"' EXIT
MOCK_BIN="$TMPDIR_ROOT/bin"
mkdir -p "$MOCK_BIN"
# rc.d/pfcontext.sh resets PATH to system directories: run a copy whose PATH starts with a directory
# holding only the host lock tool, so lock.sh keeps the suite's branch (lockf under the emulation).
mkdir -p "$TMPDIR_ROOT/rcd"
RC_SERVICE=$(t_lock_path_copy "$RC_SERVICE" "$TMPDIR_ROOT/rcd") || { echo "cannot copy rc.d/pfcontext.sh"; exit 1; }

# ---- Mocks: OS state from lib_netmock.sh; xml logs every edit; pfSense entry points log calls ----
netmock_install "$MOCK_BIN"
cat > "$MOCK_BIN/xml" <<EOF
#!/bin/sh
[ "\${1:-}" != "ed" ] || echo "xml \$*" >> "\${XML_ED_LOG:-/dev/null}"
exec "$REAL_XMLSTARLET" "\$@"
EOF
cat > "$MOCK_BIN/php" <<EOF
#!/bin/sh
echo "php \$*" >> "\${PHP_LOG:-/dev/null}"
exec "$PHP_REAL" "\$@"
EOF
cat > "$MOCK_BIN/$T_LOCK_TOOL" <<EOF
#!/bin/sh
exec "$T_LOCK_BIN" "\$@"
EOF
# pfSense PHP entry points: every call is logged; the one-time jobs report a final result.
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
echo "pfSctl $*" >> "${PFSSH_LOG:-/dev/null}"
exit 0
EOF
# date(1) runs in every log line: it reports an exported PASSWORD/PASSWORD_ROOT it inherits,
# and optionally removes or replaces a pfctx_pol.* copy once (for the missing/symlink tmp test).
cat > "$MOCK_BIN/date" <<EOF
#!/bin/sh
[ -z "\${PASSWORD:-}\${PASSWORD_ROOT:-}" ] || echo "date saw a password" >> "\${PW_LEAK_LOG:-/dev/null}"
if [ -f "\${MOCK_DATE_TAMPER_POL:-/nonexistent}" ]; then
    for _mp in "\${TMPDIR:-/tmp}"/pfctx_pol.*; do
        [ -e "\$_mp" ] || [ -L "\$_mp" ] || continue
        _mm=\$(cat "\$MOCK_DATE_TAMPER_POL" 2>/dev/null || true)
        rm -f "\$MOCK_DATE_TAMPER_POL" "\$_mp" 2>/dev/null || true
        if [ "\$_mm" = "symlink" ]; then
            ln -s "\${MOCK_DATE_SYMLINK_TARGET:-/nonexistent}" "\$_mp" 2>/dev/null || true
        fi
        break
    done
fi
exec "$(first_executable date)" "\$@"
EOF
# timeout(1): logs its arguments (the time limit used).
cat > "$MOCK_BIN/timeout" <<EOF
#!/bin/sh
printf '%s %s %s\n' "\$1" "\$2" "\$3" >> "\${TIMEOUT_LOG:-/dev/null}"
exec "$(first_executable timeout)" "\$@"
EOF
# tar(1) and cat(1) hang while the flag file exists (a context disk or file that does not answer).
cat > "$MOCK_BIN/tar" <<EOF
#!/bin/sh
[ ! -e "\${MOCK_READ_HANG:-/nonexistent}" ] || exec sleep 8
exec "$(first_executable tar)" "\$@"
EOF
cat > "$MOCK_BIN/cat" <<EOF
#!/bin/sh
if [ -e "\${MOCK_READ_HANG:-/nonexistent}" ]; then
    case "\$*" in *context.sh*) exec sleep 8 ;; esac
fi
if [ -n "\${MOCK_CAT_SIG_FILE:-}" ]; then
    case "\$*" in
        *context.sh*)
            : > "\$MOCK_CAT_SIG_FILE"
            exec sleep 1
            ;;
    esac
fi
if [ -e "\${MOCK_CAT_SHORT:-/nonexistent}" ]; then
    case "\$*" in
        *context.sh*)
            _mcs_f=""
            for _mcs_a in "\$@"; do _mcs_f="\$_mcs_a"; done
            _mcs_n=\$("$(first_executable cat)" "\$MOCK_CAT_SHORT" 2>/dev/null)
            case "\$_mcs_n" in
                ''|*[!0-9]*|0) ;;
                *) dd if="\$_mcs_f" bs=1 count="\$_mcs_n" 2>/dev/null ;;
            esac
            exit 0
            ;;
    esac
fi
if [ -e "\${MOCK_CAT_TRUNC_AFTER:-/nonexistent}" ]; then
    case "\$*" in
        *context.sh*)
            _mct_f=""
            for _mct_a in "\$@"; do _mct_f="\$_mct_a"; done
            "$(first_executable cat)" "\$@"
            _mct_rc=\$?
            : > "\$_mct_f"
            exit "\$_mct_rc"
            ;;
    esac
fi
exec "$(first_executable cat)" "\$@"
EOF
# env(1): logs its arguments (they must never carry the text of context.sh) and can fail to start.
cat > "$MOCK_BIN/env" <<'EOF'
#!/bin/sh
printf '%s\n' "$*" >> "${ENV_LOG:-/dev/null}"
[ ! -e "${MOCK_ENV_FAIL:-/nonexistent}" ] || exit 127
exec /usr/bin/env "$@"
EOF
chmod +x "$MOCK_BIN"/*

file_md5() { "$REAL_MD5SUM" "$1" | awk '{print $1}'; }
xsel() { "$REAL_XMLSTARLET" sel -t -v "$1" "$2"; }
count_lines() { if [ -f "$1" ]; then wc -l < "$1" | awk '{print $1}'; else echo 0; fi; }
nfiles() { find "$d/events" -maxdepth 1 -name "$1" 2>/dev/null | wc -l | awk '{print $1}'; }

# One sandbox per case: config.xml from the fixture (no interfaces), one NIC, mocks rooted in $d.
# Args: $1 - sandbox name. Sets d, xml_file, LOG and exports everything the scripts read.
sandbox() {
    d="$TMPDIR_ROOT/$1"
    mkdir -p "$d/backup" "$d/tmp" "$d/mnt" "$d/modules" "$d/events" "$d/net/ifaces" "$d/var_etc" "$d/ssh"
    for _v in PFCTX_EVENT_TYPE PFCTX_RERUN_COUNT PFCTX_LOCK_INHERITED _pfctx_rl_dir _pfctx_rl_pid \
              PFCTX_CLAIMED_EVENTS PFCTX_ERROR_CLASS PFCTX_ERROR_REASON PF_CONTEXT PFCTX_CTX_POLICY; do
        unset "$_v" 2>/dev/null || true
    done
    xml_file="$d/config.xml"
    LOG="$d/ctx.log"
    netmock_fixture_xml "$xml_file" "$PHP_REAL" "$FIXTURE_XML" old || return 1
    : > "$LOG"
    printf 'nameserver 1.1.1.1\nnameserver 8.8.8.8\n' > "$d/resolv.conf"
    : > "$d/net/if_order"
    printf 'old-host\n' > "$d/net/hostname"
    printf 'default\t10.0.0.1\tvtnet0\n' > "$d/net/routes"
    echo "Enabled" > "$d/pfctl.state"
    netmock_add_iface "$d/net" vtnet0 "02:00:00:00:00:11" UP "" "10.0.0.10" "255.255.255.0"
    export TMPDIR="$d/tmp" PFCTX_LOG="$LOG" PFCTX_LOGLEVEL_FILE="$d/loglevel" PFCTX_CONFIG_LOCK="$d/config.lock" PFCTX_CONFIG_CACHE="$d/config.cache" \
        PFCTX_RUN_LOCK="$d/pfcontext.lock" PFCTX_EVENT_DIR="$d/events" PFCTX_LOCK_TIMEOUT=5 \
        PFCTX_MODULES_DIR="$d/modules" PFCTX_CONTEXT_BIN="$d/ContextOnly" PFCTX_RESIZE_BIN="$d/ResizeZfs" \
        PFCTX_FIRSTBOOT_FLAG="$d/firstboot" PFCTX_RESIZE_LOCK="$d/resize.lock" PFCTX_PKG_BUSY_FILE="$d/pkg.busy" \
        PFCTX_BOOTING_FILE="$d/booting" PFCTX_VAR_ETC_DIR="$d/var_etc" PFCTX_DNS_PENDING_FILE="$d/pfcontext.dns.pending" \
        PFCTX_APPLY_PENDING_FILE="$d/pfcontext.apply.pending" PFCTX_PF_PID_FILE="$d/pfctlcontext.pid" PFCTX_CONTEXT_DEV="$d/context.iso" \
        PFCTX_CONTEXT_LABEL="$d/iso9660_CONTEXT" ENV_LOG="$d/env.log" MOCK_ENV_FAIL="$d/env.fail" \
        PW_LEAK_LOG="$d/pw.leak" TIMEOUT_LOG="$d/timeout.log" MOCK_READ_HANG="$d/read.hang" MOCK_CAT_SHORT="$d/cat.short" \
        MOCK_CAT_TRUNC_AFTER="$d/cat.trunc_after" \
        MOCK_DATE_TAMPER_POL="$d/date.tamper" MOCK_DATE_SYMLINK_TARGET="$d/symlink.target" \
        PFCTX_DEVD_RELOAD_FILE="$d/devd.reload" PFCTX_DHCP_PENDING="$d/dhcp.pending" PFCTX_DHCP_DONE="$d/dhcp.done" \
        PFCTX_CERT_STATE="$d/cert.installed" PFCTX_CERT_HOLD="$d/cert.hold" PFCTX_SSHKEY_STATE="$d/sshkeys.installed" \
        PFCTX_SSH_DIR="$d/ssh" PFCTX_BOOT_EPOCH=1 PFCTX_BOOT_LOCK="$d/boot.lock" PFCTX_BOOT_STATE="$d/boot.state" \
        AUTHORIZED_KEYS_FILE="$d/authorized_keys" MOCK_XML_FILE="$xml_file" MOCK_NET_DIR="$d/net" \
        MOCK_HOSTNAME_FILE="$d/net/hostname" MOCK_ROUTES_FILE="$d/net/routes" MOCK_PFCTL_STATE_FILE="$d/pfctl.state" \
        IFACE_LOG="$d/iface.log" ROUTE_LOG="$d/route.log" HOSTNAME_LOG="$d/hostname.log" PFCTL_LOG="$d/pfctl.log" \
        XML_ED_LOG="$d/xmled.log" PHP_LOG="$d/php.log" PFSSH_LOG="$d/pfssh.log" FORBIDDEN_OPS_LOG="$d/forbidden.log"
    netmock_patch_tree "$d" "$SRC_DIR" "$CONTEXT_ONLY" "$MOCK_BIN" "$MOCK_BIN:$T_SYS_PATH" || return 1
    sed -e "s|^export PATH=.*|export PATH=\"$MOCK_BIN:$T_SYS_PATH\"|" "$PFCTL_OFF" > "$d/modules/pfctl_off"
    # shellcheck disable=SC2016 # The stub expands $PFCTX_EVENT_TYPE when it runs.
    printf '#!/bin/sh\necho "resize $PFCTX_EVENT_TYPE" >> "%s/resize.log"\nexit 0\n' "$d" > "$d/ResizeZfs"
    chmod +x "$d/modules/pfctl_off" "$d/ResizeZfs"
    # ContextOnly --early needs the context device; the ISO stands in for it in the modules.
    : > "$d/cd0"
}

# Write the context: the given PF_CONTEXT line (empty: none) and settings that differ from
# the sandbox in every area (role and address, gateway, DNS, host name, SSH, pf).
# Args: $1 - PF_CONTEXT line, $2 - extra line. Writes $d/mnt/context.sh and $d/context.iso.
ctx() {
    {
        [ -z "$1" ] || printf '%s\n' "$1"
        cat <<'EOF'
SET_HOSTNAME='policy-host'
ETH0_MAC='02:00:00:00:00:11'
ETH0_IP='198.18.0.10'
ETH0_MASK='255.255.255.0'
ETH0_GATEWAY='198.18.0.1'
ETH0_TYPE='wan'
ETH0_DNS='9.9.9.9'
EOF
        [ -z "${2:-}" ] || printf '%s\n' "$2"
        # Leaves a trace when ContextOnly sources context.sh, not when the policy is read: that run
        # has an empty environment, so PFCTX_LOG is not set there.
        printf "[ -z \"\${PFCTX_LOG:-}\" ] || : > '%s/ctx.ran'\n" "$d"
    } > "$d/mnt/context.sh"
    tar -C "$d/mnt" -cf "$d/context.iso" context.sh
}

run_ctx() { sh "$d/ContextOnly" "$@"; }
run_queue() { sh "$d/modules/queue-runner.sh"; }

# Nothing from the context reached config.xml or the live system, and context.sh was not run.
# Args: $1 - config.xml md5.
untouched() {
    [ "$(file_md5 "$xml_file")" = "$1" ] \
        && [ "$(count_lines "$XML_ED_LOG")" -eq 0 ] \
        && [ "$(count_lines "$IFACE_LOG")" -eq 0 ] \
        && [ "$(count_lines "$ROUTE_LOG")" -eq 0 ] \
        && [ "$(count_lines "$HOSTNAME_LOG")" -eq 0 ] \
        && [ "$(count_lines "$PFSSH_LOG")" -eq 0 ] \
        && ! grep -Eq 'pfctl -(d|e)' "$PFCTL_LOG" 2>/dev/null \
        && [ "$(cat "$d/net/hostname")" = "old-host" ] \
        && [ "$(cat "$d/pfctl.state")" = "Enabled" ] \
        && [ -z "$(find "$d/backup" -name 'config.xml.*')" ] \
        && [ ! -e "$d/ctx.ran" ]
}

# The context reached config.xml and the live system (control for every "untouched" case).
applied() {
    [ "$(xsel '//system/hostname' "$xml_file")" = "policy-host" ] \
        && [ "$(xsel '//interfaces/wan/ipaddr' "$xml_file")" = "198.18.0.10" ] \
        && [ "$(cat "$d/net/hostname")" = "policy-host" ] \
        && grep -q 'Completed run (exit_code=0)' "$LOG"
}

# ---------------------------------------------------------------- 1
# ContextOnly with PF_CONTEXT=NO (any case, blanks and quotes around it): rc=0, one clear
# line, nothing applied; pending markers kept, no firstboot, no retry/failed, the claimed
# events consumed, so the queue service has nothing to start afterwards.
t01() {
    _n=0
    for _t01_line in "PF_CONTEXT='NO'" 'PF_CONTEXT="no"' "PF_CONTEXT=' NO '" 'export PF_CONTEXT=nO'; do
        _n=$((_n + 1))
        sandbox "t01_$_n" || return 1
        ctx "$_t01_line" "PFCTL='NO'
SSH_ENABLE='YES'
PASSWORD='Disabled!Pass1'
SSH_PUBLIC_KEY='ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIPolicyDisableKey000000000000000000000001 t@x'"
        echo add > "$d/net.pid"
        printf 'run_id=1.1\nconfig_hash=x\n' > "$d/pfcontext.apply.pending"
        echo pending > "$d/pfcontext.dns.pending"
        echo 1 > "$d/pfctlcontext.pid"
        printf 'state=PENDING\ntype=cdrom\npid=1\ncreated_at=1\nattempts=0\nnext_retry_at=0\n' > "$d/events/ev.1"
        _md5=$(file_md5 "$xml_file")
        ( export PFCTX_EVENT_TYPE=cdrom; run_ctx ) || return 1
        untouched "$_md5" || return 1
        [ "$(count_lines "$PHP_LOG")" -eq 0 ] && [ ! -e "$d/firstboot" ] \
            && [ "$(cat "$d/net.pid")" = "add" ] && [ -f "$d/pfcontext.apply.pending" ] \
            && [ -f "$d/pfcontext.dns.pending" ] && [ -f "$d/pfctlcontext.pid" ] \
            && [ ! -e "$d/authorized_keys" ] \
            && [ "$(nfiles 'retry.*')" -eq 0 ] && [ "$(nfiles 'failed.*')" -eq 0 ] \
            && [ "$(nfiles 'ev.*')" -eq 0 ] && [ "$(nfiles 'inflight.*')" -eq 0 ] \
            && [ "$(grep -c '\[ContextOnly\] \[RES:SKIPPED\] \[RC:0\] PF_CONTEXT=NO' "$LOG")" -eq 1 ] \
            && ! grep -q '\[ERROR\]' "$LOG" || return 1
    done
}

# ---------------------------------------------------------------- 2
# ContextOnly --early with NO writes nothing to config.xml (rc=0, one clear line).
t02() {
    sandbox t02 || return 1
    ctx "PF_CONTEXT='NO'"
    _md5=$(file_md5 "$xml_file")
    run_ctx --early || return 1
    untouched "$_md5" \
        && [ "$(grep -c '\[RES:SKIPPED\] \[RC:0\] PF_CONTEXT=NO' "$LOG")" -eq 1 ] \
        && ! grep -q '\[ERROR\]' "$LOG" || return 1
    # Control: without PF_CONTEXT the same early run writes the network into config.xml.
    sandbox t02c || return 1
    ctx ""
    run_ctx --early || return 1
    [ "$(xsel '//interfaces/wan/ipaddr' "$xml_file")" = "198.18.0.10" ]
}

# ---------------------------------------------------------------- 3
# Any other value: ERROR, nothing applied, rc=1, one PERMANENT failure and no retry, so neither
# the queue service nor the pf watchdog starts again or logs on later ticks. Early mode as well.
t03() {
    _n=0
    for _t03_v in "'Disabled'" "'off'" "'Enable'" "'Disable'" "'NO YES'"; do
        _n=$((_n + 1))
        sandbox "t03_$_n" || return 1
        ctx "PF_CONTEXT=$_t03_v"
        printf 'run_id=1.1\nconfig_hash=x\n' > "$d/pfcontext.apply.pending"
        echo 1 > "$d/pfctlcontext.pid"
        _md5=$(file_md5 "$xml_file")
        _rc=0
        ( export PFCTX_EVENT_TYPE=cdrom; run_ctx ) || _rc=$?
        [ "$_rc" -eq 1 ] && untouched "$_md5" && [ ! -e "$d/firstboot" ] \
            && [ "$(nfiles 'retry.*')" -eq 0 ] && [ "$(nfiles 'failed.*')" -eq 1 ] \
            && grep -q 'error_reason=invalid_pf_context' "$d"/events/failed.* \
            && [ "$(grep -c '\[ERROR\].*\[ContextOnly\].*PF_CONTEXT.*allowed: YES, NO' "$LOG")" -ge 1 ] || return 1
        _lines=$(count_lines "$LOG")
        run_queue || true
        sh "$d/modules/pfctl_off" || true
        run_queue || true
        [ "$(count_lines "$LOG")" -eq "$_lines" ] && untouched "$_md5" || return 1
        # Early mode skips while an apply intent is pending (checked elsewhere): drop it here.
        rm -f "$d/pfcontext.apply.pending"
        _rc=0
        run_ctx --early || _rc=$?
        [ "$_rc" -eq 1 ] && untouched "$_md5" || return 1
    done
}

# ---------------------------------------------------------------- 4
# YES (any case, blanks), empty or no PF_CONTEXT: the context is applied.
t04() {
    _n=0
    for _t04_line in "PF_CONTEXT='YES'" "PF_CONTEXT=' yes '" "PF_CONTEXT=yEs" "PF_CONTEXT=''" ""; do
        _n=$((_n + 1))
        sandbox "t04_$_n" || return 1
        ctx "$_t04_line"
        run_ctx || return 1
        applied && [ -f "$d/firstboot" ] && [ -e "$d/ctx.ran" ] || return 1
    done
}

# ---------------------------------------------------------------- 5
# Back to YES without a reboot: a new CD-ROM after NO, or a manual run, applies the context.
t05() {
    sandbox t05 || return 1
    ctx "PF_CONTEXT='NO'"
    ( export PFCTX_EVENT_TYPE=cdrom; run_ctx ) || return 1
    ! applied || return 1
    ctx "PF_CONTEXT='YES'"
    ( export PFCTX_EVENT_TYPE=cdrom; run_ctx ) || return 1
    applied && [ -f "$d/firstboot" ] || return 1
    sandbox t05m || return 1
    ctx "PF_CONTEXT='NO'"
    run_ctx || return 1
    ctx ""
    run_ctx && applied
}

# ---------------------------------------------------------------- 6
# The CD-ROM is there but cannot be read: nothing changes and the existing retry takes over.
t06() {
    sandbox t06 || return 1
    ctx "PF_CONTEXT='YES'"
    # Nothing was mounted: a context.sh already present there would be read (CONTEXT.md, section 7).
    rm -f "$d/mnt/context.sh"
    _md5=$(file_md5 "$xml_file")
    _rc=0
    ( export MOCK_MOUNT_FAIL=1 PFCTX_EVENT_TYPE=cdrom; run_ctx ) || _rc=$?
    [ "$_rc" -eq 1 ] && untouched "$_md5" && [ "$(nfiles 'retry.*')" -eq 1 ] \
        && grep -q 'last_error_reason=cdrom_mount_failed' "$d"/events/retry.*
}

# ---------------------------------------------------------------- 7
# context.sh cannot override the decision (the policy variable is protected), and a rerun
# drops PF_CONTEXT of the previous context.
t07() {
    sandbox t07 || return 1
    ctx "PF_CONTEXT='YES'" "PFCTX_CTX_POLICY=disabled"
    run_ctx && applied || return 1
    _f="$d/rerun.sh"
    awk '/^_ctx_exec_rerun\(\)/,/^}/' "$CONTEXT_ONLY" | sed 's/^[[:space:]]*exec[[:space:]].*$/    return 0/' > "$_f"
    # shellcheck disable=SC2016 # Literal lines of the generated script.
    printf '%s\n' 'PFCTX_RERUN_COUNT=0; PF_CONTEXT=NO; export PF_CONTEXT' '_ctx_exec_rerun manual' \
        '[ -z "${PF_CONTEXT+x}" ] && [ -z "$(env | grep "^PF_CONTEXT=")" ]' >> "$_f"
    sh "$_f"
}

# ---------------------------------------------------------------- 8
# iface-remap.sh: NO, an invalid value or a context disk (its CONTEXT label is there) whose
# context.sh cannot be read leave config.xml as it is; YES, a missing disk and an empty drive
# (device without the label, nothing readable) keep today's repair of device names. Without the
# label a readable context.sh still counts (label tasting can be switched off).
t08_xml() {
    cat > "$xml_file" <<'EOF'
<?xml version="1.0"?>
<pfsense>
  <system><hostname>h</hostname><domain>d</domain></system>
  <interfaces>
    <wan><descr>WAN</descr><enable/><if>re1</if><spoofmac>02:00:00:00:00:11</spoofmac></wan>
  </interfaces>
</pfsense>
EOF
}
t08_run() { PFCTX_CONFIG_XML="$xml_file" PFCTX_BACKUP_DIR="$d/backup" sh "$d/modules/iface-remap.sh"; }
t08() {
    for _t08_k in disable invalid unreadable nolabel_disable enable absent empty_drive; do
        sandbox "t08_$_t08_k" || return 1
        t08_xml
        case "$_t08_k" in
            disable) ctx "PF_CONTEXT=NO" ;;
            invalid) ctx "PF_CONTEXT=maybe" ;;
            unreadable) echo "not an ISO" > "$d/context.iso"; : > "$d/iso9660_CONTEXT" ;;
            nolabel_disable) ctx "PF_CONTEXT=NO"; rm -f "$d/iso9660_CONTEXT" ;;
            enable) ctx "PF_CONTEXT=YES" ;;
            absent) rm -f "$d/context.iso" ;;
            empty_drive) : > "$d/context.iso" ;;
        esac
        _md5=$(file_md5 "$xml_file")
        t08_run || return 1
        case "$_t08_k" in
            enable|absent|empty_drive)
                [ "$(xsel '//interfaces/wan/if' "$xml_file")" = "vtnet0" ] || return 1 ;;
            *)
                [ "$(file_md5 "$xml_file")" = "$_md5" ] && [ "$(count_lines "$XML_ED_LOG")" -eq 0 ] \
                    && [ -z "$(find "$d/backup" -name 'config.xml.*')" ] \
                    && grep -q '\[iface-remap\] \[RES:SKIPPED\].*PF_CONTEXT' "$LOG" || return 1
                # NO is a deliberate setting (INFO); an invalid value or an unreadable disk is a WARN.
                case "$_t08_k" in
                    disable|nolabel_disable) _lvl=INFO ;;
                    *) _lvl=WARN ;;
                esac
                [ "$(grep -c "\[$_lvl\].*\[iface-remap\] \[RES:SKIPPED\]" "$LOG")" -eq 1 ] \
                    && [ "$(grep -c '\[iface-remap\] \[RES:SKIPPED\]' "$LOG")" -eq 1 ] || return 1 ;;
        esac
    done
}

# ---------------------------------------------------------------- 9
# pfctl_off (every minute): with NO, an invalid value or an unreadable context disk it keeps
# the current pf state and writes nothing to the log, also for an unfinished DISABLE intent. An
# empty drive is no context disk: PFCTL=NO is kept as before.
t09() {
    for _t09_k in disable invalid unreadable nolabel_disable intent enable absent empty_drive; do
        sandbox "t09_$_t09_k" || return 1
        echo 1 > "$d/pfctlcontext.pid"
        case "$_t09_k" in
            disable) ctx "PF_CONTEXT=NO" ;;
            invalid) ctx "PF_CONTEXT=Disabled" ;;
            unreadable) echo "not an ISO" > "$d/context.iso"; : > "$d/iso9660_CONTEXT" ;;
            nolabel_disable) ctx "PF_CONTEXT=NO"; rm -f "$d/iso9660_CONTEXT" ;;
            intent) ctx "PF_CONTEXT=NO"; echo DISABLE > "$d/pfctlcontext.pid.intent" ;;
            enable) ctx "PF_CONTEXT=YES" ;;
            absent) rm -f "$d/context.iso" ;;
            empty_drive) : > "$d/context.iso" ;;
        esac
        sh "$d/modules/pfctl_off" || true
        case "$_t09_k" in
            enable|absent|empty_drive)
                [ "$(cat "$d/pfctl.state")" = "Disabled" ] || return 1 ;;
            *)
                [ "$(cat "$d/pfctl.state")" = "Enabled" ] && ! grep -Eq 'pfctl -(d|e)' "$PFCTL_LOG" 2>/dev/null \
                    && [ "$(count_lines "$LOG")" -eq 0 ] && [ -f "$d/pfctlcontext.pid" ] || return 1 ;;
        esac
    done
}

# ---------------------------------------------------------------- 10
# queue-runner.sh with NO: an apply intent left behind does not start ContextOnly on every
# tick (no log lines), and the one-time jobs that do not read the context still run.
t10() {
    sandbox t10 || return 1
    ctx "PF_CONTEXT='NO'"
    printf 'run_id=1.1\nconfig_hash=x\n' > "$d/pfcontext.apply.pending"
    _md5=$(file_md5 "$xml_file")
    run_queue || true
    _lines=$(count_lines "$LOG")
    run_queue || true
    run_queue || true
    [ "$(count_lines "$LOG")" -eq "$_lines" ] && untouched "$_md5" && [ -f "$d/pfcontext.apply.pending" ] \
        && ! grep -q 'launching ContextOnly' "$LOG" || return 1
    # DHCP cleanup, web GUI certificate and SSH host keys (none to replace here).
    : > "$d/dhcp.pending"; echo 00 > "$d/cert.installed"; : > "$d/sshkeys.installed"
    run_queue || true
    [ -f "$d/dhcp.done" ] && [ ! -e "$d/dhcp.pending" ] && [ ! -e "$d/cert.installed" ] \
        && [ ! -e "$d/sshkeys.installed" ] \
        && grep -q 'pfctxDhcpCleanup' "$PFSSH_LOG" && grep -q 'pfctxGuiCert' "$PFSSH_LOG" \
        && [ "$(file_md5 "$xml_file")" = "$_md5" ] || return 1
    # Control: without a context disk the same intent wakes ContextOnly up.
    sandbox t10c || return 1
    printf 'run_id=1.1\nconfig_hash=x\n' > "$d/pfcontext.apply.pending"
    run_queue || true
    grep -q 'Actionable queue items (apply_pending) detected; launching ContextOnly' "$LOG"
}

# ---------------------------------------------------------------- 11
# Boot service with NO: disk growth still runs first, the boot completes without errors.
t11() {
    sandbox t11 || return 1
    ctx "PF_CONTEXT='NO'"
    _md5=$(file_md5 "$xml_file")
    PFCTX_BOOT_WORKER_ID=b1 sh "$RC_SERVICE" _worker || return 1
    grep -q '^resize boot$' "$d/resize.log" && untouched "$_md5" \
        && grep -q '^state=COMPLETED$' "$d/boot.state" && grep -q '^context_rc=0$' "$d/boot.state"
}

# ---------------------------------------------------------------- 12
# PF_CONTEXT is what the shell gets by running context.sh in an empty environment: any way of
# writing the assignment counts, a comment or a line inside another value does not. A run that does
# not reach its end (syntax error, exit, return, set -n, closed result channel) is never enabled, and
# set -a/-u, IFS, PATH or own printf/echo functions cannot turn the result into enabled. X and
# PF_CONTEXT exported here must not reach context.sh.
t12() {
    . "$SRC_DIR/etc/context.d/modules/lock.sh" || return 1
    export X=NO PF_CONTEXT=NO
    _f="$TMPDIR_ROOT/t12.context.sh"
    _bad=0
    while IFS='|' read -r _want _txt; do
        [ -n "$_want" ] || continue
        # shellcheck disable=SC2059 # The table rows are printf formats (\n, \r, \\).
        printf "$_txt" > "$_f"
        pfctx_ctx_policy file "$_f" || true
        if [ "$PFCTX_CTX_POLICY" != "$_want" ]; then
            echo "want=$_want got=$PFCTX_CTX_POLICY text=$_txt"
            _bad=1
        fi
    done <<'T12EOF'
disabled|PF_CONTEXT='NO'\n
disabled|PF_CONTEXT='NO'\r\n
disabled|A='1'; PF_CONTEXT='NO'\n
disabled|export A=1 PF_CONTEXT=NO\n
disabled|PF_CONTEXT='NO'\nSTART_SCRIPT='x\nPF_CONTEXT=YES\n'\n
enabled|START_SCRIPT='x\nPF_CONTEXT=NO\n'\n
disabled|A='it'\\''s'\nPF_CONTEXT='NO'\n
disabled|PF_CONTEXT=NO # off\n
disabled|PF_CONTEXT='N'O\n
invalid|PF_CONTEXT='YES'S\n
disabled|X=NO\nPF_CONTEXT="$X"\n
enabled|PF_CONTEXT="$X"\n
invalid|PF_CONTEXT='maybe'\n
disabled|: ${PF_CONTEXT:=NO}\n
enabled|PF_CONTEXT='YES'\nSTART_SCRIPT='echo $PF_CONTEXT'\n
enabled|ETH0_IP='192.0.2.1'\n
enabled|PF_CONTEXT_LOG_LEVEL='DEBUG'\n
enabled|PF_CONTEXT=\n
enabled|export PF_CONTEXT=' yes '\n
disabled|PF_CON\\\nTEXT=NO\n
disabled|PF_CONTEXT=\rNO\n
enabled|# PF_CONTEXT is optional\nETH0_IP='192.0.2.1'\n
disabled|eval 'PF_''CONTEXT=NO'\n
invalid|PF_CONTEXT=YES\nif then\n
invalid|PF_CONTEXT=YES\nexit 0\n
invalid|PF_CONTEXT=YES\nreturn 0\n
invalid|PF_CONTEXT=NO\nexit 0\n
invalid|PF_CONTEXT=YES\nset -n\n
invalid|PF_CONTEXT=YES\nSTART='unclosed\n
invalid|PF_CONTEXT=YES\ncat <<EOF\nx\n
enabled|PF_CONTEXT=YES\nexec 3>&-\n
invalid|PF_CONTEXT=YES\nA=x\\\n
disabled|set -a\nset -u\nIFS=x\nPATH=/nonexistent\nprintf() { :; }\necho() { :; }\nPF_CONTEXT=NO\n
enabled|set -eu\nprintf() { return 1; }\nPF_CONTEXT=YES\n
invalid|PF_CONTEXT=Enable\n
invalid|PF_CONTEXT=Disable\n
invalid|PF_CONTEXT=' enable '\n
invalid|export PF_CONTEXT=DISABLE\n
invalid|PF_CONTEXT=1\n
invalid|PF_CONTEXT=0\n
invalid|PF_CONTEXT=TRUE\n
invalid|PF_CONTEXT='"YES"'\n
T12EOF
    # A failing status after the full answer (EXIT trap) is not enabled.
    printf 'trap "exit 7" EXIT\nPF_CONTEXT=YES\n' > "$_f"
    pfctx_ctx_policy file "$_f" || true
    [ "$PFCTX_CTX_POLICY" = "invalid" ] || { echo "EXIT trap 7: $PFCTX_CTX_POLICY"; _bad=1; }
    # A hanging context.sh is stopped after PFCTX_CTX_TIMEOUT and is never enabled; a command left
    # in the background does not keep the caller waiting longer than that (FreeBSD timeout(1)
    # waits for it and then stops it, GNU timeout returns at once).
    for _t12_tail in "sleep 8" "sleep 8 &"; do
        printf 'PF_CONTEXT=YES\n%s\n' "$_t12_tail" > "$_f"
        _t0=$(date +%s)
        PFCTX_CTX_TIMEOUT=1 pfctx_ctx_policy file "$_f" || true
        _dt=$(($(date +%s) - _t0))
        case "$_t12_tail" in
            *"&") [ "$_dt" -lt 5 ] || _bad=1 ;;
            *) [ "$_dt" -lt 5 ] && [ "$PFCTX_CTX_POLICY" = "invalid" ] || _bad=1 ;;
        esac
        [ "$_bad" -eq 0 ] || echo "$_t12_tail: $PFCTX_CTX_POLICY after ${_dt}s"
    done
    return "$_bad"
}

# Run every entry point on the context already in $d and check the outcome.
# Args: $1 - enabled, disabled, invalid or unreadable (the result of reading PF_CONTEXT).
t1x_points() {
    _md5=$(file_md5 "$xml_file")
    _rc=0
    ( export PFCTX_EVENT_TYPE=cdrom; run_ctx ) > "$d/out.ctx" 2>&1 || _rc=$?
    _ok=1
    case "$1" in
        enabled) [ "$_rc" -eq 0 ] && applied && [ -e "$d/ctx.ran" ] || _ok=0 ;;
        disabled) [ "$_rc" -eq 0 ] && untouched "$_md5" \
            && grep -q 'PF_CONTEXT=NO: the context is ignored' "$LOG" || _ok=0 ;;
        invalid) [ "$_rc" -eq 1 ] && untouched "$_md5" && [ "$(nfiles 'retry.*')" -eq 0 ] \
            && grep -q 'error_reason=invalid_pf_context' "$d"/events/failed.* || _ok=0 ;;
        unreadable) [ "$_rc" -eq 1 ] && untouched "$_md5" \
            && grep -q 'last_error_reason=context_unreadable' "$d"/events/retry.* || _ok=0 ;;
    esac
    if [ "$_ok" -eq 0 ]; then echo "ContextOnly: not $1"; return 1; fi
    t08_xml
    _md5=$(file_md5 "$xml_file")
    t08_run > "$d/out.remap" 2>&1 || return 1
    if [ "$1" = "enabled" ]; then
        [ "$(xsel '//interfaces/wan/if' "$xml_file")" = "vtnet0" ] || { echo "iface-remap: no repair"; return 1; }
    else
        [ "$(file_md5 "$xml_file")" = "$_md5" ] || { echo "iface-remap: config.xml changed"; return 1; }
    fi
    echo 1 > "$d/pfctlcontext.pid"
    echo Enabled > "$d/pfctl.state"
    sh "$d/modules/pfctl_off" > "$d/out.pfoff" 2>&1 || true
    if [ "$1" = "enabled" ]; then
        [ "$(cat "$d/pfctl.state")" = "Disabled" ] || { echo "pfctl_off: pf not disabled"; return 1; }
    else
        [ "$(cat "$d/pfctl.state")" = "Enabled" ] || { echo "pfctl_off: pf changed"; return 1; }
    fi
}

# ---------------------------------------------------------------- 13
# Through all entry points: NO after ";", in an export list, before a multi-line value, via
# eval, with the name split by a line continuation or with a CR before the value; a comment that
# names PF_CONTEXT does not block the context.
t13() {
    _cr=$(printf '\r')
    _n=0
    for _t13_row in "disabled|A='1'; PF_CONTEXT='NO'" "disabled|export A=1 PF_CONTEXT=NO" "disabled|PF_CONTEXT='NO'
START_SCRIPT='x
PF_CONTEXT=YES
'" "disabled|eval 'PF_''CONTEXT=NO'" "disabled|PF_CON\\
TEXT=NO" "disabled|PF_CONTEXT=${_cr}NO" "enabled|# PF_CONTEXT is optional"; do
        _n=$((_n + 1))
        sandbox "t13_$_n" || return 1
        ctx "${_t13_row#*|}"
        t1x_points "${_t13_row%%|*}" || { echo "row $_n"; return 1; }
    done
}

# ---------------------------------------------------------------- 14
# Fail closed through all entry points: a syntax error, exit or return refuse the context
# (invalid); a shell that cannot be started is unreadable (retried by ContextOnly); set -a/-u,
# IFS, PATH and own printf/echo do not turn NO into enabled.
t14() {
    _n=0
    for _t14_row in "invalid|if then" "invalid|exit 0" "invalid|return 0" "unreadable|PF_CONTEXT=YES" \
        "disabled|set -a; set -u; IFS=x; PATH=/nonexistent; printf() { :; }; echo() { :; }; PF_CONTEXT=NO"; do
        _n=$((_n + 1))
        sandbox "t14_$_n" || return 1
        ctx "${_t14_row#*|}"
        [ "${_t14_row%%|*}" != "unreadable" ] || : > "$d/env.fail"
        t1x_points "${_t14_row%%|*}" || { echo "row $_n"; return 1; }
    done
}

# ---------------------------------------------------------------- 15
# Secrets and isolation in every entry point: the text of context.sh is not on the command line,
# its output does not reach the log or the caller, its commands read nothing from our stream
# (stdin is empty) and see an empty environment, also when the caller exports the names the
# reading uses internally.
t15() {
    sandbox t15 || return 1
    ctx "PF_CONTEXT=NO
SECRET_PW='s3cr3t-pw'
echo s3cr3t-out; echo s3cr3t-err >&2
IFS= read -r _l || _l=EOF; printf '%s' \"\$_l\" > '$d/stdin.seen'
env > '$d/env.dump'"
    export PFCTX_CTX_TEXT=leak-1 _pcp_out=leak-2 _pfctx_t=leak-3 _pcv_v=leak-4 _pcp_found=leak-5
    for _t15_p in ctx remap pfoff; do
        rm -f "$d/env.dump" "$d/stdin.seen"
        case "$_t15_p" in
            ctx) run_ctx > "$d/out" 2>&1 || return 1 ;;
            remap) t08_xml; t08_run > "$d/out" 2>&1 || return 1 ;;
            pfoff) echo 1 > "$d/pfctlcontext.pid"; sh "$d/modules/pfctl_off" > "$d/out" 2>&1 || true ;;
        esac
        [ -f "$d/env.dump" ] || { echo "$_t15_p: context.sh not run"; return 1; }
        if grep -Ev '^(PATH|PWD|OLDPWD|SHLVL|_)=' "$d/env.dump"; then echo "$_t15_p: environment not empty"; return 1; fi
        [ "$(cat "$d/stdin.seen")" = "EOF" ] || { echo "$_t15_p: stdin not empty"; return 1; }
        if grep -l 's3cr3t' "$d/out" "$LOG" "$d/env.log"; then echo "$_t15_p: secret leaked"; return 1; fi
        grep -q -- '-i ' "$d/env.log" || { echo "$_t15_p: env -i not used"; return 1; }
    done
    [ "$(cat "$d/pfctl.state")" = "Enabled" ] && untouched "$(file_md5 "$xml_file")"
}

# ---------------------------------------------------------------- 16
# The isolated run gets none of the service descriptors (run lock fd 9 and the others, 4-9) in any
# entry point, so a command context.sh leaves in the background does not keep the run lock.
t16() {
    # Part A: direct fd 4-9 check across all three entry points with PF_CONTEXT=NO (strict rc=0).
    sandbox t16a || return 1
    ctx "PF_CONTEXT=NO
if [ -z \"\${PFCTX_LOG:-}\" ]; then
    for _n in 4 5 6 7 8 9; do ( exec 2>/dev/null; : >&\$_n ) && echo \$_n >> '$d/fds.open'; done
    echo ran >> '$d/ran.log'
fi"
    _ok=1
    for _t16_p in ctx remap pfoff; do
        : > "$d/ran.log"
        case "$_t16_p" in
            ctx) run_ctx > /dev/null 2>&1 || _ok=0 ;;
            remap) t08_xml; t08_run > /dev/null 2>&1 || _ok=0 ;;
            pfoff) echo 1 > "$d/pfctlcontext.pid"; sh "$d/modules/pfctl_off" > /dev/null 2>&1 || true ;;
        esac
        [ -s "$d/ran.log" ] || { echo "$_t16_p: context.sh not run"; _ok=0; }
        if [ -e "$d/fds.open" ]; then echo "$_t16_p: open fds $(tr '\n' ' ' < "$d/fds.open")"; _ok=0; fi
        t_lock_try "$PFCTX_RUN_LOCK" || { echo "$_t16_p: run lock held"; _ok=0; }
        t_lock_try "$PFCTX_CONFIG_LOCK" || { echo "$_t16_p: config lock held"; _ok=0; }
        rm -f "$d/fds.open"
    done
    [ "$_ok" -eq 1 ] || return 1

    # Part B: a background child left by context.sh does not hold the run/config lock.
    # FreeBSD timeout(1) is a subreaper (waits up to PFCTX_CTX_TIMEOUT, stops the child and exits 124,
    # so ContextOnly sees invalid/rc=1); GNU timeout returns 0 immediately while sleep stays alive.
    sandbox t16b || return 1
    ctx "PF_CONTEXT=NO
if [ -z \"\${PFCTX_LOG:-}\" ]; then
    for _n in 4 5 6 7 8 9; do ( exec 2>/dev/null; : >&\$_n ) && echo \$_n >> '$d/fds.open'; done
    sleep 30 >/dev/null 2>&1 &
    echo \$! >> '$d/bg.pid'
fi"
    for _t16_p in ctx remap pfoff; do
        case "$_t16_p" in
            ctx) ( export PFCTX_CTX_TIMEOUT=1; run_ctx ) > /dev/null 2>&1 || true ;;
            remap) t08_xml; ( export PFCTX_CTX_TIMEOUT=1; t08_run ) > /dev/null 2>&1 || true ;;
            pfoff) echo 1 > "$d/pfctlcontext.pid"; PFCTX_CTX_TIMEOUT=1 sh "$d/modules/pfctl_off" > /dev/null 2>&1 || true ;;
        esac
        [ -s "$d/bg.pid" ] || { echo "$_t16_p(bg): context.sh not run"; _ok=0; }
        if [ -e "$d/fds.open" ]; then echo "$_t16_p(bg): open fds $(tr '\n' ' ' < "$d/fds.open")"; _ok=0; fi
        t_lock_try "$PFCTX_RUN_LOCK" || { echo "$_t16_p(bg): run lock held"; _ok=0; }
        t_lock_try "$PFCTX_CONFIG_LOCK" || { echo "$_t16_p(bg): config lock held"; _ok=0; }
        rm -f "$d/fds.open"
    done
    while read -r _p; do kill "$_p" 2>/dev/null || true; done < "$d/bg.pid"
    [ "$_ok" -eq 1 ]
}

# ---------------------------------------------------------------- 17
# ContextOnly checks the value after sourcing: a context.sh whose PF_CONTEXT depends on the
# environment (enabled in the empty one, NO or invalid in ContextOnly) is not applied; a
# PF_CONTEXT exported by whoever starts ContextOnly does not count.
t17() {
    sandbox t17a || return 1
    # shellcheck disable=SC2016 # Expanded by context.sh.
    ctx 'PF_CONTEXT=${PFCTX_LOG:+NO}' "PASSWORD='p4ss-leak'
PASSWORD_ROOT='r00t-leak'"
    _md5=$(file_md5 "$xml_file")
    run_ctx || return 1
    # The WARN about the difference is written after the passwords left the environment.
    [ ! -e "$d/pw.leak" ] || { echo "a child process got PASSWORD"; return 1; }
    grep -q 'PF_CONTEXT=NO: the context is ignored' "$LOG" && [ "$(file_md5 "$xml_file")" = "$_md5" ] \
        && [ "$(count_lines "$XML_ED_LOG")" -eq 0 ] && [ "$(cat "$d/net/hostname")" = "old-host" ] \
        && [ ! -e "$d/firstboot" ] || return 1
    sandbox t17b || return 1
    # shellcheck disable=SC2016 # Expanded by context.sh.
    ctx 'PF_CONTEXT=${PFCTX_LOG:+maybe}'
    _md5=$(file_md5 "$xml_file")
    _rc=0
    ( export PFCTX_EVENT_TYPE=cdrom; run_ctx ) || _rc=$?
    [ "$_rc" -eq 1 ] && [ "$(file_md5 "$xml_file")" = "$_md5" ] && [ "$(count_lines "$XML_ED_LOG")" -eq 0 ] \
        && grep -q 'error_reason=invalid_pf_context' "$d"/events/failed.* || return 1
    # PF_CONTEXT exported by the caller is not the context's value: a context without it applies.
    sandbox t17c || return 1
    ctx ""
    ( export PF_CONTEXT=NO; run_ctx ) > /dev/null 2>&1 && applied
}

# ---------------------------------------------------------------- 18
# How often context.sh runs: a normal ContextOnly run reads the policy once and sources the file
# once; a queue-runner tick reads it at most once, the ContextOnly it starts once more.
t18() {
    sandbox t18 || return 1
    ctx "PF_CONTEXT=YES
if [ -z \"\${PFCTX_LOG:-}\" ]; then echo x >> '$d/runs.iso'; else echo x >> '$d/runs.src'; fi"
    run_ctx > /dev/null 2>&1 || return 1
    [ "$(count_lines "$d/runs.iso")" -eq 1 ] && [ "$(count_lines "$d/runs.src")" -eq 1 ] \
        || { echo "ContextOnly: iso=$(count_lines "$d/runs.iso") src=$(count_lines "$d/runs.src")"; return 1; }
    rm -f "$d/runs.iso" "$d/runs.src"
    printf 'run_id=1.1\nconfig_hash=x\n' > "$d/pfcontext.apply.pending"
    run_queue > /dev/null 2>&1 || true
    grep -q 'launching ContextOnly' "$LOG" || { echo "queue-runner: no wakeup"; return 1; }
    [ "$(count_lines "$d/runs.iso")" -eq 2 ] \
        || { echo "queue-runner tick: iso=$(count_lines "$d/runs.iso") (1 tick + 1 ContextOnly expected)"; return 1; }
}

# ---------------------------------------------------------------- 19
# The time limit covers reading context.sh too: a hanging tar (context disk) or cat (mounted file)
# is stopped; with the CONTEXT label the disk is unreadable, without it no context disk (rule B).
# PFCTX_CTX_TIMEOUT counts only as a positive whole number (0 would mean no limit to timeout(1)).
t19() {
    sandbox t19 || return 1
    . "$SRC_DIR/etc/context.d/modules/lock.sh" || return 1
    ctx "PF_CONTEXT=YES"
    _ok=1
    : > "$d/read.hang"
    for _t19_k in iso_label iso_nolabel file; do
        case "$_t19_k" in
            iso_label) : > "$d/iso9660_CONTEXT"; _m=iso; _p="$d/context.iso"; _want=unreadable ;;
            iso_nolabel) rm -f "$d/iso9660_CONTEXT"; _m=iso; _p="$d/context.iso"; _want=absent ;;
            file) _m="file"; _p="$d/mnt/context.sh"; _want=unreadable ;;
        esac
        _t0=$(date +%s)
        PATH="$MOCK_BIN:$PATH" PFCTX_CTX_TIMEOUT=1 pfctx_ctx_policy "$_m" "$_p" || true
        _dt=$(($(date +%s) - _t0))
        [ "$_dt" -lt 5 ] && [ "$PFCTX_CTX_POLICY" = "$_want" ] \
            || { echo "$_t19_k: $PFCTX_CTX_POLICY after ${_dt}s"; _ok=0; }
    done
    # Through pfctl_off: a hanging read of a labelled disk leaves pf as it is, within the limit.
    : > "$d/iso9660_CONTEXT"
    echo 1 > "$d/pfctlcontext.pid"
    _t0=$(date +%s)
    PFCTX_CTX_TIMEOUT=1 sh "$d/modules/pfctl_off" > /dev/null 2>&1 || true
    _dt=$(($(date +%s) - _t0))
    [ "$_dt" -lt 5 ] && [ "$(cat "$d/pfctl.state")" = "Enabled" ] || { echo "pfctl_off: pf $(cat "$d/pfctl.state") after ${_dt}s"; _ok=0; }
    rm -f "$d/read.hang"
    for _t19_v in 0 00 -3 abc 1.5 ""; do
        : > "$d/timeout.log"
        PATH="$MOCK_BIN:$PATH" PFCTX_CTX_TIMEOUT="$_t19_v" pfctx_ctx_policy iso "$d/context.iso" || true
        if [ "$PFCTX_CTX_POLICY" != "enabled" ] || [ ! -s "$d/timeout.log" ] || grep -qv -- '^-k 2 10$' "$d/timeout.log"; then
            echo "PFCTX_CTX_TIMEOUT=$_t19_v: $PFCTX_CTX_POLICY, $(tr '\n' ';' < "$d/timeout.log")"
            _ok=0
        fi
    done
    [ "$_ok" -eq 1 ]
}

# ---------------------------------------------------------------- 20
# Short read of a non-empty context.sh (e.g. truncated cd9660 returning 0 or fewer bytes with
# rc=0) is treated as unreadable (TRANSIENT retry, nothing applied); a genuinely 0-byte file
# and a file with trailing newlines stay enabled.
t20() {
    sandbox t20 || return 1
    ctx "PF_CONTEXT='YES'"
    printf 'state=PERMANENT_FAILED\nerror_reason=prior_fail\n' > "$d/events/failed.1"
    _md5=$(file_md5 "$xml_file")
    # (a) 0-byte short read of non-empty context.sh -> unreadable, rc=1, TRANSIENT retry, prior failed.* kept.
    printf '0\n' > "$d/cat.short"
    _rc=0
    ( export PFCTX_EVENT_TYPE=cdrom; run_ctx ) > /dev/null 2>&1 || _rc=$?
    [ "$_rc" -eq 1 ] && untouched "$_md5" && [ ! -e "$d/firstboot" ] && [ ! -e "$d/ctx.ran" ] \
        && [ -f "$d/events/failed.1" ] \
        && [ "$(nfiles 'retry.*')" -eq 1 ] \
        && grep -q 'last_error_reason=context_unreadable' "$d"/events/retry.* \
        && grep -q 'Cannot read or run' "$LOG" \
        || { echo "t20a 0-byte short read: rc=$_rc"; return 1; }
    # (b) Partial short read (10 bytes of larger file) -> pfctx_ctx_policy file returns unreadable.
    . "$SRC_DIR/etc/context.d/modules/lock.sh" || return 1
    printf '10\n' > "$d/cat.short"
    PATH="$MOCK_BIN:$PATH" pfctx_ctx_policy file "$d/mnt/context.sh" || true
    [ "$PFCTX_CTX_POLICY" = "unreadable" ] || { echo "t20b partial short read: $PFCTX_CTX_POLICY"; return 1; }
    rm -f "$d/cat.short"
    # (c) Genuinely 0-byte context.sh -> enabled (existing behaviour).
    : > "$d/mnt/context.sh"
    PATH="$MOCK_BIN:$PATH" pfctx_ctx_policy file "$d/mnt/context.sh" || return 1
    [ "$PFCTX_CTX_POLICY" = "enabled" ] || { echo "t20c empty file: $PFCTX_CTX_POLICY"; return 1; }
    # (d) Trailing newlines do not trigger a false short-read mismatch.
    printf 'PF_CONTEXT=YES\n\n\n' > "$d/mnt/context.sh"
    PATH="$MOCK_BIN:$PATH" pfctx_ctx_policy file "$d/mnt/context.sh" || return 1
    [ "$PFCTX_CTX_POLICY" = "enabled" ] || { echo "t20d trailing newlines: $PFCTX_CTX_POLICY"; return 1; }
    [ -z "$(find "$d/tmp" -maxdepth 1 -name 'pfctx_pol.*')" ] || { echo "t20d leftover pfctx_pol"; return 1; }
    # (e) TOCTOU: truncating context.sh after pfctx_ctx_policy read does not affect ContextOnly sourcing.
    sandbox t20e || return 1
    ctx "PF_CONTEXT='YES'"
    : > "$d/cat.trunc_after"
    run_ctx > /dev/null 2>&1 || { echo "t20e run_ctx failed"; return 1; }
    applied && [ -z "$(find "$d/tmp" -maxdepth 1 -name 'pfctx_pol.*')" ] \
        || { echo "t20e TOCTOU second read or leftover pfctx_pol"; return 1; }
    # (f) No pfctx_pol.* left in TMPDIR after timeout or SIGTERM during cat.
    sandbox t20f || return 1
    ctx "PF_CONTEXT='YES'"
    : > "$d/read.hang"
    ( export PFCTX_CTX_TIMEOUT=1; run_ctx ) > /dev/null 2>&1 || true
    rm -f "$d/read.hang"
    [ -z "$(find "$d/tmp" -maxdepth 1 -name 'pfctx_pol.*')" ] || { echo "t20f timeout leftover pfctx_pol"; return 1; }
    MOCK_CAT_SIG_FILE="$d/cat.ready" sh "$d/ContextOnly" >/dev/null 2>&1 &
    _t20_pid=$!
    wait_for_file "$d/cat.ready" 100 || { kill -KILL "$_t20_pid" 2>/dev/null || true; echo "t20f never reached cat"; return 1; }
    kill -TERM "$_t20_pid" 2>/dev/null || true
    t_reap "$_t20_pid" 100 || { echo "t20f SIGTERM timed out"; return 1; }
    [ "$T_REAP_RC" -eq 130 ] || { echo "t20f expected rc=130 got $T_REAP_RC"; return 1; }
    [ -z "$(find "$d/tmp" -maxdepth 1 -name 'pfctx_pol.*')" ] || { echo "t20f SIGTERM leftover pfctx_pol"; return 1; }
    # (g) Tampering with PFCTX_CTX_TMP_FILE inside context.sh + exit 1 or kill -TERM $$:
    # decoy file must survive untouched and pfctx_pol.* must still be removed.
    for _t20_act in "exit 1" "kill -TERM \$\$"; do
        sandbox "t20g_${_t20_act%% *}" || return 1
        printf 'KEEP-DECOY\n' > "$d/decoy"
        # shellcheck disable=SC2016 # Expanded when ContextOnly sources context.sh.
        ctx "PF_CONTEXT='YES'
if [ -n \"\${PFCTX_LOG:-}\" ]; then
    PFCTX_CTX_TMP_FILE='$d/decoy'
    $_t20_act
fi"
        run_ctx > /dev/null 2>&1 || true
        [ -f "$d/decoy" ] && [ "$(cat "$d/decoy")" = "KEEP-DECOY" ] \
            || { echo "t20g (${_t20_act}): decoy deleted or modified"; return 1; }
        [ -z "$(find "$d/tmp" -maxdepth 1 -name 'pfctx_pol.*')" ] \
            || { echo "t20g (${_t20_act}): leftover pfctx_pol"; return 1; }
    done
    # (h) Inherited PFCTX_CTX_TMP_FILE in caller env must NEVER be deleted on an early exit
    # after EXIT trap setup (e.g. invalid config.xml failing snapshot before pfctx_ctx_policy).
    sandbox t20h || return 1
    printf 'not-xml\n' > "$xml_file"
    printf 'KEEP-ENV-DECOY\n' > "$d/tmp/pfctx_pol.decoy"
    ( export PFCTX_CTX_TMP_FILE="$d/tmp/pfctx_pol.decoy"; run_ctx ) > /dev/null 2>&1 || true
    [ -f "$d/tmp/pfctx_pol.decoy" ] && [ "$(cat "$d/tmp/pfctx_pol.decoy")" = "KEEP-ENV-DECOY" ] \
        || { echo "t20h inherited PFCTX_CTX_TMP_FILE decoy deleted"; return 1; }
}

# ---------------------------------------------------------------- 21
# Verified temporary copy removed or replaced with a symlink between pfctx_ctx_policy
# and source in ContextOnly: must stay unreadable across RESTORE CONTROL VARS (rc=1,
# TRANSIENT context_unreadable retry, prior failed.* kept, no firstboot, config.xml and
# loglevel unchanged, context.sh not executed).
t21() {
    for _t21_mode in rm symlink; do
        sandbox "t21_${_t21_mode}" || return 1
        ctx "PF_CONTEXT='YES'"
        printf 'INFO\n' > "$d/loglevel"
        printf 'state=PERMANENT_FAILED\nerror_reason=prior_fail\n' > "$d/events/failed.1"
        printf "PF_CONTEXT='YES'\n: > '%s/ctx.ran'\n" "$d" > "$d/symlink.target"
        printf '%s\n' "$_t21_mode" > "$d/date.tamper"
        _md5=$(file_md5 "$xml_file")
        _rc=0
        ( export PFCTX_EVENT_TYPE=cdrom; run_ctx ) > /dev/null 2>&1 || _rc=$?
        [ "$_rc" -eq 1 ] && untouched "$_md5" && [ ! -e "$d/firstboot" ] \
            && [ -f "$d/events/failed.1" ] \
            && [ "$(nfiles 'retry.*')" -eq 1 ] \
            && grep -q 'last_error_reason=context_unreadable' "$d"/events/retry.* \
            && grep -q 'Cannot read or run' "$LOG" \
            && [ -f "$d/loglevel" ] && [ "$(cat "$d/loglevel")" = "INFO" ] \
            && [ -z "$(find "$d/tmp" -maxdepth 1 -name 'pfctx_pol.*')" ] \
            && [ -f "$d/symlink.target" ] \
            || { echo "t21 (${_t21_mode}): rc=$_rc loglevel=$(cat "$d/loglevel" 2>/dev/null || echo MISSING) retry=$(nfiles 'retry.*') failed=$(nfiles 'failed.*') firstboot=$([ -e "$d/firstboot" ] && echo yes || echo no)"; return 1; }
    done
}

run_case 1 "ContextOnly: NO ignores the context, keeps markers, no retry" t01
run_case 2 "ContextOnly --early: NO writes nothing" t02
run_case 3 "Invalid PF_CONTEXT: ERROR once, rc=1, no retry, silent ticks" t03
run_case 4 "YES / empty / absent PF_CONTEXT applies the context" t04
run_case 5 "YES after NO applies without reboot" t05
run_case 6 "Unreadable CD-ROM: nothing changed, existing retry" t06
run_case 7 "context.sh cannot override the policy; rerun drops PF_CONTEXT" t07
run_case 8 "iface-remap.sh follows PF_CONTEXT; empty drive = no context disk" t08
run_case 9 "pfctl_off keeps pf as it is unless enabled; empty drive = no context disk" t09
run_case 10 "queue-runner: no wakeups with NO, one-time jobs still run" t10
run_case 11 "Boot service: ResizeZfs runs, NO completes cleanly" t11
run_case 12 "PF_CONTEXT is the value of an isolated run of context.sh; fail closed" t12
run_case 13 "Entry points: every way the shell sees NO; a comment does not block" t13
run_case 14 "Entry points: syntax error, exit, return, no shell, overridden builtins" t14
run_case 15 "Entry points: no secrets on argv/log/output, empty stdin and environment" t15
run_case 16 "Entry points: no service descriptors for context.sh; run lock not held" t16
run_case 17 "ContextOnly: value after source must agree with the policy" t17
run_case 18 "context.sh runs: once per read, queue-runner at most once per tick" t18
run_case 19 "Time limit covers reading context.sh; PFCTX_CTX_TIMEOUT only positive" t19
run_case 20 "Short read of context.sh is unreadable; genuinely empty file stays enabled" t20
run_case 21 "Missing or symlinked verified copy before source stays unreadable after RESTORE" t21
run_cases_wait

echo "SUMMARY: PASS=$PASS_COUNT FAIL=$FAIL_COUNT SKIP=$SKIP_COUNT"
[ "$FAIL_COUNT" -eq 0 ]
