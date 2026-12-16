#!/bin/sh
# =============================================================================
# Script: tests/measure_baseline.sh
# Purpose: Measure reproducible baseline runtime metrics (before O1-O3
#   optimizations) for etc/context.d/ContextOnly across three scenarios:
#     A - first run on fresh tests/fixtures/config.xml with 2 interfaces
#         (WAN + LAN, IPv4 addresses, gateway, DNS);
#     B - repeat run with the exact same unchanged context;
#     C - single interface change (LAN IPv4 address updated).
#   All counting is performed via PATH wrappers and stateful mocks inside a
#   private temporary sandbox without modifying production code or existing
#   tests. ContextOnly is executed under `env -i` with explicit sandbox paths
#   so inherited host/PFCTX_* variables cannot escape the sandbox.
# Inputs:
#   Optional env overrides (read by harness only, never leaked to ContextOnly):
#     PFCTX_SRC_DIR     - repository root containing etc/context.d (default: ..)
#     XMLSTARLET_BINARY - explicit xmlstarlet/xml path override
#     PHP_BINARY        - explicit php CLI path override
#     TMPDIR            - base directory for temporary sandbox
# Outputs / Exit codes:
#   Stdout: Markdown tables with baseline metrics for scenarios A, B, C,
#           per-command wrapped external call breakdown, and measurement notes.
#   Exit 0 on success; Exit 1 on missing dependencies, sandbox init failure,
#   or scenario failure; 129/130/143 on HUP/INT/TERM (with sandbox cleanup).
# Dependencies:
#   tests/lib_common.sh, tests/fixtures/config.xml,
#   etc/context.d/ContextOnly, etc/context.d/modules/*.sh,
#   host binaries: xmlstarlet/xml, php, flock, md5sum, standard POSIX utils.
# Modified files:
#   Only temporary files under a private mktemp -d sandbox, removed on EXIT
#   and on HUP/INT/TERM signals.
# Side effects:
#   None outside the temporary sandbox directory.
# FreeBSD / pfSense specifics:
#   Linux sandbox emulates FreeBSD/pfSense commands (ifconfig, route, netstat,
#   mount, umount, hostname, uname, pfctl, pfSsh.php, rc.reload_all,
#   dns-reload) and maps FreeBSD `sed -i ""` to GNU `sed -i`. Locking uses
#   Linux flock(1) instead of FreeBSD lockf(1); hashing uses md5sum instead
#   of FreeBSD md5 -q.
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
FIXTURE_XML="$SCRIPT_DIR/fixtures/config.xml"

REAL_XMLSTARLET=$(resolve_xmlstarlet_binary || true)
PHP_REAL=$(resolve_php_binary_from php php8.3 /opt/pf/php-tools/extracted/usr/bin/php8.3 || true)
REAL_FLOCK=$(first_executable flock || true)
REAL_MD5SUM=$(first_executable md5sum || true)

if [ -z "$REAL_XMLSTARLET" ] || [ -z "$PHP_REAL" ] || [ -z "$REAL_FLOCK" ] || [ -z "$REAL_MD5SUM" ]; then
    echo "ERROR: missing required host binary (xmlstarlet, php, flock, md5sum)" >&2
    exit 1
fi

for _req in "$CONTEXT_ONLY" "$FIXTURE_XML"; do
    if [ ! -f "$_req" ]; then
        echo "ERROR: missing required project file: $_req" >&2
        exit 1
    fi
done

TMPDIR_ROOT=""

# Remove the temporary sandbox directory on normal exit or signal termination.
# Args: none. Returns: 0. Side effects: deletes $TMPDIR_ROOT if non-empty.
cleanup() {
    if [ -n "${TMPDIR_ROOT:-}" ]; then
        rm -rf "$TMPDIR_ROOT"
    fi
}

trap cleanup EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM

if ! TMPDIR_ROOT=$(umask 077 && mktemp -d "${TMPDIR:-/tmp}/pfctx_baseline.XXXXXX") \
    || [ -z "$TMPDIR_ROOT" ] || [ ! -d "$TMPDIR_ROOT" ]; then
    echo "ERROR: failed to create temporary sandbox directory" >&2
    exit 1
fi

MOCK_BIN="$TMPDIR_ROOT/mock_bin"
WRAP_BIN="$TMPDIR_ROOT/wrap_bin"
mkdir -p "$MOCK_BIN" "$WRAP_BIN" || {
    echo "ERROR: failed to initialize mock/wrapper directories" >&2
    exit 1
}

# Locate a real host utility in /usr/bin or /bin (ignoring mock/wrap dirs).
# Args: $1 - utility name. Output: absolute path. Returns: 0 if found, 1 otherwise.
# Side effects: none.
resolve_sys_bin() {
    _rsb_name="$1"
    for _rsb_dir in /usr/bin /bin; do
        if [ -x "$_rsb_dir/$_rsb_name" ]; then
            printf '%s' "$_rsb_dir/$_rsb_name"
            return 0
        fi
    done
    return 1
}

# Create a zero-fork POSIX-builtin wrapper in $WRAP_BIN for a real host binary.
# Args: $1 - command name, $2 - real binary path,
#       $3 - mode (plain|reader|cp|mv|sed|xml|sleep|sh|ps).
# Returns: 0 on success, non-zero if write/chmod fails.
# Side effects: writes executable wrapper script $WRAP_BIN/$1.
make_wrapper() {
    _mw_cmd="$1"
    _mw_real="$2"
    _mw_mode="$3"
    _mw_out="$WRAP_BIN/$_mw_cmd"

    case "$_mw_mode" in
        plain)
            cat > "$_mw_out" <<EOF
#!/bin/sh
[ -n "\${TRACE_PROC_LOG:-}" ] && printf '%s\n' "$_mw_cmd" >> "\$TRACE_PROC_LOG"
exec "$_mw_real" "\$@"
EOF
            ;;
        sleep)
            cat > "$_mw_out" <<EOF
#!/bin/sh
[ -n "\${TRACE_LOCK_WAIT_LOG:-}" ] && printf '%s\n' "sleep" >> "\$TRACE_LOCK_WAIT_LOG"
exec "$_mw_real" "\$@"
EOF
            ;;
        sh)
            cat > "$_mw_out" <<EOF
#!/bin/sh
if [ "\${1:-}" = "-c" ] && [ "\${2:-}" = 'echo "\$PPID"' ]; then
    [ -n "\${TRACE_LOCK_WAIT_LOG:-}" ] && printf '%s\n' "sh" >> "\$TRACE_LOCK_WAIT_LOG"
else
    [ -n "\${TRACE_PROC_LOG:-}" ] && printf '%s\n' "sh" >> "\$TRACE_PROC_LOG"
fi
exec "$_mw_real" "\$@"
EOF
            ;;
        ps)
            cat > "$_mw_out" <<EOF
#!/bin/sh
if [ "\${1:-}" = "-o" ] && [ "\${2:-}" = "ppid=" ]; then
    if [ -n "\${TRACE_LOCK_WAIT_LOG:-}" ]; then
        printf '%s\n' "ps" >> "\$TRACE_LOCK_WAIT_LOG"
        printf '%s\n' "tr" >> "\$TRACE_LOCK_WAIT_LOG"
    fi
else
    [ -n "\${TRACE_PROC_LOG:-}" ] && printf '%s\n' "ps" >> "\$TRACE_PROC_LOG"
fi
exec "$_mw_real" "\$@"
EOF
            ;;
        reader)
            cat > "$_mw_out" <<EOF
#!/bin/sh
[ -n "\${TRACE_PROC_LOG:-}" ] && printf '%s\n' "$_mw_cmd" >> "\$TRACE_PROC_LOG"
for _tw_a in "\$@"; do
    case "\$_tw_a" in
        "\${TRACE_CONFIG_XML:-}")
            [ -n "\${TRACE_CFG_READ_LOG:-}" ] && printf '%s\n' "$_mw_cmd" >> "\$TRACE_CFG_READ_LOG"
            ;;
        "\${TRACE_BACKUP_DIR:-}"/config.xml.*)
            [ -n "\${TRACE_BAK_READ_LOG:-}" ] && printf '%s\n' "$_mw_cmd" >> "\$TRACE_BAK_READ_LOG"
            ;;
        "\${TRACE_TMP_DIR:-}"/pfctx_base.*)
            [ -n "\${TRACE_BASE_READ_LOG:-}" ] && printf '%s\n' "$_mw_cmd" >> "\$TRACE_BASE_READ_LOG"
            ;;
        "\${TRACE_CONTEXT_SH:-}")
            [ -n "\${TRACE_CTX_READ_LOG:-}" ] && printf '%s\n' "$_mw_cmd" >> "\$TRACE_CTX_READ_LOG"
            ;;
    esac
done
exec "$_mw_real" "\$@"
EOF
            ;;
        cp)
            cat > "$_mw_out" <<EOF
#!/bin/sh
[ -n "\${TRACE_PROC_LOG:-}" ] && printf '%s\n' "cp" >> "\$TRACE_PROC_LOG"
_tw_i=0
_tw_n=\$#
_tw_writes_cfg=0
for _tw_a in "\$@"; do
    _tw_i=\$((_tw_i + 1))
    if [ "\$_tw_i" -lt "\$_tw_n" ]; then
        case "\$_tw_a" in
            "\${TRACE_CONFIG_XML:-}")
                [ -n "\${TRACE_CFG_READ_LOG:-}" ] && printf '%s\n' "cp" >> "\$TRACE_CFG_READ_LOG"
                ;;
            "\${TRACE_BACKUP_DIR:-}"/config.xml.*)
                [ -n "\${TRACE_BAK_READ_LOG:-}" ] && printf '%s\n' "cp" >> "\$TRACE_BAK_READ_LOG"
                ;;
            "\${TRACE_TMP_DIR:-}"/pfctx_base.*)
                [ -n "\${TRACE_BASE_READ_LOG:-}" ] && printf '%s\n' "cp" >> "\$TRACE_BASE_READ_LOG"
                ;;
            "\${TRACE_CONTEXT_SH:-}")
                [ -n "\${TRACE_CTX_READ_LOG:-}" ] && printf '%s\n' "cp" >> "\$TRACE_CTX_READ_LOG"
                ;;
        esac
    else
        case "\$_tw_a" in
            "\${TRACE_CONFIG_XML:-}")
                _tw_writes_cfg=1
                ;;
        esac
    fi
done
if [ "\$_tw_writes_cfg" -eq 1 ]; then
    [ -n "\${TRACE_CFG_WRITE_ATT_LOG:-}" ] && printf '%s\n' "cp" >> "\$TRACE_CFG_WRITE_ATT_LOG"
    "$_mw_real" "\$@"
    _tw_rc=\$?
    if [ "\$_tw_rc" -eq 0 ] && [ -n "\${TRACE_CFG_WRITE_OK_LOG:-}" ]; then
        printf '%s\n' "cp" >> "\$TRACE_CFG_WRITE_OK_LOG"
    fi
    exit "\$_tw_rc"
fi
exec "$_mw_real" "\$@"
EOF
            ;;
        mv)
            cat > "$_mw_out" <<EOF
#!/bin/sh
[ -n "\${TRACE_PROC_LOG:-}" ] && printf '%s\n' "mv" >> "\$TRACE_PROC_LOG"
_tw_last=""
for _tw_a in "\$@"; do _tw_last="\$_tw_a"; done
case "\$_tw_last" in
    "\${TRACE_CONFIG_XML:-}")
        [ -n "\${TRACE_CFG_WRITE_ATT_LOG:-}" ] && printf '%s\n' "mv" >> "\$TRACE_CFG_WRITE_ATT_LOG"
        "$_mw_real" "\$@"
        _tw_rc=\$?
        if [ "\$_tw_rc" -eq 0 ] && [ -n "\${TRACE_CFG_WRITE_OK_LOG:-}" ]; then
            printf '%s\n' "mv" >> "\$TRACE_CFG_WRITE_OK_LOG"
        fi
        exit "\$_tw_rc"
        ;;
esac
exec "$_mw_real" "\$@"
EOF
            ;;
        sed)
            cat > "$_mw_out" <<EOF
#!/bin/sh
[ -n "\${TRACE_PROC_LOG:-}" ] && printf '%s\n' "sed" >> "\$TRACE_PROC_LOG"
for _tw_a in "\$@"; do
    case "\$_tw_a" in
        "\${TRACE_CONFIG_XML:-}")
            [ -n "\${TRACE_CFG_READ_LOG:-}" ] && printf '%s\n' "sed" >> "\$TRACE_CFG_READ_LOG"
            ;;
        "\${TRACE_BACKUP_DIR:-}"/config.xml.*)
            [ -n "\${TRACE_BAK_READ_LOG:-}" ] && printf '%s\n' "sed" >> "\$TRACE_BAK_READ_LOG"
            ;;
        "\${TRACE_TMP_DIR:-}"/pfctx_base.*)
            [ -n "\${TRACE_BASE_READ_LOG:-}" ] && printf '%s\n' "sed" >> "\$TRACE_BASE_READ_LOG"
            ;;
        "\${TRACE_CONTEXT_SH:-}")
            [ -n "\${TRACE_CTX_READ_LOG:-}" ] && printf '%s\n' "sed" >> "\$TRACE_CTX_READ_LOG"
            ;;
    esac
done
if [ "\${1:-}" = "-i" ] && [ "\${2:-}" = "" ]; then
    shift 2
    exec "$_mw_real" -i "\$@"
fi
exec "$_mw_real" "\$@"
EOF
            ;;
        xml)
            cat > "$_mw_out" <<EOF
#!/bin/sh
_tw_sub="\${1:-}"
[ -n "\${TRACE_PROC_LOG:-}" ] && printf '%s\n' "xml" >> "\$TRACE_PROC_LOG"
[ -n "\${TRACE_XML_LOG:-}" ] && printf '%s\n' "\$_tw_sub" >> "\$TRACE_XML_LOG"
_tw_inplace=0
_tw_targets_cfg=0
for _tw_a in "\$@"; do
    case "\$_tw_a" in
        -L|--inplace)
            _tw_inplace=1
            ;;
        "\${TRACE_CONFIG_XML:-}")
            [ -n "\${TRACE_CFG_READ_LOG:-}" ] && printf 'xml_%s\n' "\$_tw_sub" >> "\$TRACE_CFG_READ_LOG"
            _tw_targets_cfg=1
            ;;
        "\${TRACE_BACKUP_DIR:-}"/config.xml.*)
            [ -n "\${TRACE_BAK_READ_LOG:-}" ] && printf 'xml_%s\n' "\$_tw_sub" >> "\$TRACE_BAK_READ_LOG"
            ;;
        "\${TRACE_TMP_DIR:-}"/pfctx_base.*)
            [ -n "\${TRACE_BASE_READ_LOG:-}" ] && printf 'xml_%s\n' "\$_tw_sub" >> "\$TRACE_BASE_READ_LOG"
            ;;
    esac
done
if [ "\$_tw_sub" = "ed" ] && [ "\$_tw_inplace" -eq 1 ] && [ "\$_tw_targets_cfg" -eq 1 ]; then
    [ -n "\${TRACE_CFG_WRITE_ATT_LOG:-}" ] && printf '%s\n' "xml_ed_L" >> "\$TRACE_CFG_WRITE_ATT_LOG"
    "$_mw_real" "\$@"
    _tw_rc=\$?
    if [ "\$_tw_rc" -eq 0 ] && [ -n "\${TRACE_CFG_WRITE_OK_LOG:-}" ]; then
        printf '%s\n' "xml_ed_L" >> "\$TRACE_CFG_WRITE_OK_LOG"
    fi
    exit "\$_tw_rc"
fi
exec "$_mw_real" "\$@"
EOF
            ;;
    esac
    chmod +x "$_mw_out"
}

# Build all PATH wrappers for host binaries and stateful mocks for FreeBSD/pfSense tools.
# Args: none. Returns: 0 on success, non-zero on write/chmod error.
# Side effects: populates $WRAP_BIN and $MOCK_BIN.
build_wrappers_and_mocks() {
    make_wrapper xml "$REAL_XMLSTARLET" xml
    make_wrapper php "$PHP_REAL" plain
    make_wrapper flock "$REAL_FLOCK" plain
    make_wrapper md5sum "$REAL_MD5SUM" reader

    for _cmd in awk cat cmp diff grep head sha256sum tail wc; do
        _real=$(resolve_sys_bin "$_cmd" || true)
        [ -n "$_real" ] && make_wrapper "$_cmd" "$_real" reader
    done

    for _cmd in cp mv sed sleep sh ps; do
        _real=$(resolve_sys_bin "$_cmd" || true)
        [ -n "$_real" ] && make_wrapper "$_cmd" "$_real" "$_cmd"
    done

    for _cmd in basename chmod chown cut date dirname env expr timeout find id ls mkdir mkfifo \
                mktemp od printf readlink rm rmdir sort stat sync test touch tr; do
        _real=$(resolve_sys_bin "$_cmd" || true)
        [ -n "$_real" ] && make_wrapper "$_cmd" "$_real" plain
    done

    # Stateful network mocks (mount, umount, uname, hostname, ifconfig, netstat, route, pfctl)
    # come from lib_netmock.sh and count themselves into $TRACE_PROC_LOG.
    netmock_install "$MOCK_BIN"

    cat > "$MOCK_BIN/pfSsh.php" <<EOF
#!/bin/sh
[ -n "\${TRACE_PROC_LOG:-}" ] && printf '%s\n' "pfSsh.php" >> "\$TRACE_PROC_LOG"
if [ "\${1:-}" = "playback" ] && [ "\${2:-}" = "restartallwan" ]; then
    [ -n "\${TRACE_RELOAD_LOG:-}" ] && printf '%s\n' "restartallwan" >> "\$TRACE_RELOAD_LOG"
    exit 0
fi
exit 0
EOF

    cat > "$MOCK_BIN/rc.reload_all" <<EOF
#!/bin/sh
[ -n "\${TRACE_PROC_LOG:-}" ] && printf '%s\n' "rc.reload_all" >> "\$TRACE_PROC_LOG"
[ -n "\${TRACE_RELOAD_LOG:-}" ] && printf '%s\n' "rc.reload_all" >> "\$TRACE_RELOAD_LOG"
exit 0
EOF

    cat > "$MOCK_BIN/dns-reload" <<EOF
#!/bin/sh
[ -n "\${TRACE_PROC_LOG:-}" ] && printf '%s\n' "dns-reload" >> "\$TRACE_PROC_LOG"
[ -n "\${TRACE_RELOAD_LOG:-}" ] && printf '%s\n' "dns_reload" >> "\$TRACE_RELOAD_LOG"
exit 0
EOF

    chmod +x "$MOCK_BIN"/*
}

# Initialize a clean sandbox with patched ContextOnly/modules pointing to $MOCK_BIN:$WRAP_BIN.
# Args: $1 - sandbox directory path. Returns: 0 on success, non-zero on error.
# Side effects: creates directory tree and writes initial sandbox state and patched copies.
setup_sandbox() {
    d="$1"
    mkdir -p "$d/backup" "$d/tmp" "$d/mnt" "$d/modules" "$d/events" "$d/net/ifaces" "$d/var_etc" "$d/traces" || return 1

    netmock_fixture_xml "$d/config.xml" "$PHP_REAL" "$FIXTURE_XML" init || return 1
    : > "$d/ctx.log"
    : > "$d/firstboot"
    : > "$d/cd0"
    : > "$d/net/if_order"
    printf 'nameserver 1.1.1.1\nnameserver 8.8.8.8\n' > "$d/resolv.conf"
    printf 'pfsense-test\n' > "$d/net/hostname"
    printf 'default\t10.0.0.1\twan\n' > "$d/net/routes"
    printf 'Enabled\n' > "$d/pfctl.state"

    netmock_add_iface "$d/net" vtnet0 "02:00:00:00:4f:83" UP "" "10.0.0.10" "255.255.255.0"
    netmock_add_iface "$d/net" vtnet1 "02:00:00:00:c9:0f" UP "" "192.168.10.1" "255.255.255.0"

    # Only sandboxed copies are rewritten; production files in $SRC_DIR are untouched.
    # PATH uses ONLY $MOCK_BIN:$WRAP_BIN so any unwrapped external command fails loudly.
    netmock_patch_tree "$d" "$SRC_DIR" "$CONTEXT_ONLY" "$MOCK_BIN" "$MOCK_BIN:$WRAP_BIN"
}

# Write a 2-interface (WAN+LAN, gateway, DNS) context.sh into the sandbox.
# Includes a builtin-only hook (zero external processes, no exported vars) that
# records actual `. "$CONTEXT_FILE"` execution by fact into $TRACE_CTX_SOURCE_LOG.
# Args: $1 - sandbox dir, $2 - LAN IPv4 address. Returns: 0 on success.
# Side effects: writes $1/mnt/context.sh.
write_context_sh() {
    cat > "$1/mnt/context.sh" <<EOF
ETH0_MAC="02:00:00:00:4f:83"
ETH0_IP="198.18.79.131"
ETH0_MASK="255.255.255.0"
ETH0_GATEWAY="198.18.79.1"
ETH0_TYPE="wan"
ETH0_DNS="9.9.9.9 1.1.1.1"
ETH1_MAC="02:00:00:00:c9:0f"
ETH1_IP="$2"
ETH1_MASK="255.255.255.0"
ETH1_TYPE="lan"
[ -n "\${TRACE_CTX_SOURCE_LOG:-}" ] && printf '%s\n' "source" >> "\$TRACE_CTX_SOURCE_LOG"
EOF
}

# Count lines in a file (returns 0 if missing or empty).
# Args: $1 - file path. Output: integer count. Returns: 0. Side effects: none.
line_count() {
    if [ -f "$1" ]; then
        wc -l < "$1" | awk '{print $1}'
    else
        printf '0'
    fi
}

# Count exact line matches for $2 in file $1.
# Args: $1 - file path, $2 - exact line string. Output: integer count. Returns: 0.
# Side effects: none.
exact_count() {
    if [ -f "$1" ]; then
        grep -Fxc "$2" "$1" 2>/dev/null || true
    else
        printf '0'
    fi
}

# Run ContextOnly once under `env -i` with explicit sandbox paths and trace logs.
# Args: $1 - sandbox dir, $2 - scenario key (A|B|C).
# Returns: ContextOnly exit code. Side effects: populates $1/traces/$2.* files.
run_scenario() {
    _rs_d="$1"
    _rs_sc="$2"
    _rs_pfx="$_rs_d/traces/$_rs_sc"

    : > "${_rs_pfx}.proc"
    : > "${_rs_pfx}.lock_wait"
    : > "${_rs_pfx}.xml"
    : > "${_rs_pfx}.cfg_read"
    : > "${_rs_pfx}.bak_read"
    : > "${_rs_pfx}.base_read"
    : > "${_rs_pfx}.ctx_read"
    : > "${_rs_pfx}.ctx_source"
    : > "${_rs_pfx}.cfg_write_att"
    : > "${_rs_pfx}.cfg_write_ok"
    : > "${_rs_pfx}.reload"
    : > "${_rs_pfx}.iface_mut"
    : > "${_rs_pfx}.route_mut"

    _rs_rc=0
    env -i \
        PATH="$MOCK_BIN:$WRAP_BIN" \
        HOME="$_rs_d" \
        TMPDIR="$_rs_d/tmp" \
        PFCTX_CONFIG_LOCK="$_rs_d/config.lock" \
        PFCTX_CONFIG_CACHE="$_rs_d/config.cache" \
        PFCTX_RUN_LOCK="$_rs_d/pfcontext.lock" \
        PFCTX_EVENT_DIR="$_rs_d/events" \
        PFCTX_LOCK_TIMEOUT="5" \
        PFCTX_MODULES_DIR="$_rs_d/modules" \
        PFCTX_CONTEXT_BIN="$_rs_d/ContextOnly" \
        PFCTX_CONTEXT_DEV="$_rs_d/cd0" \
        PFCTX_CONTEXT_LABEL="$_rs_d/iso9660_CONTEXT" \
        PFCTX_LOG="$_rs_d/ctx.log" \
        PFCTX_LOGLEVEL_FILE="$_rs_d/loglevel" \
        PFCTX_FIRSTBOOT_FLAG="$_rs_d/firstboot" \
        PFCTX_RESIZE_LOCK="$_rs_d/resize.lock" \
        PFCTX_PKG_BUSY_FILE="$_rs_d/pkg.busy" \
        PFCTX_BOOTING_FILE="$_rs_d/booting" \
        PFCTX_VAR_ETC_DIR="$_rs_d/var_etc" \
        PFCTX_RESOLV_CONF="$_rs_d/resolv.conf" \
        PFCTX_DNS_PENDING_FILE="$_rs_d/pfcontext.dns.pending" \
        PFCTX_APPLY_PENDING_FILE="$_rs_d/pfcontext.apply.pending" \
        PFCTX_DNS_RELOAD_CMD="$MOCK_BIN/dns-reload" \
        PFCTX_PF_PID_FILE="$_rs_d/pfctlcontext.pid" \
        AUTHORIZED_KEYS_FILE="$_rs_d/authorized_keys" \
        MOCK_NET_DIR="$_rs_d/net" \
        MOCK_HOSTNAME_FILE="$_rs_d/net/hostname" \
        MOCK_ROUTES_FILE="$_rs_d/net/routes" \
        MOCK_PFCTL_STATE_FILE="$_rs_d/pfctl.state" \
        TRACE_CONFIG_XML="$_rs_d/config.xml" \
        TRACE_BACKUP_DIR="$_rs_d/backup" \
        TRACE_TMP_DIR="$_rs_d/tmp" \
        TRACE_CONTEXT_SH="$_rs_d/mnt/context.sh" \
        TRACE_PROC_LOG="${_rs_pfx}.proc" \
        TRACE_LOCK_WAIT_LOG="${_rs_pfx}.lock_wait" \
        TRACE_XML_LOG="${_rs_pfx}.xml" \
        TRACE_CFG_READ_LOG="${_rs_pfx}.cfg_read" \
        TRACE_BAK_READ_LOG="${_rs_pfx}.bak_read" \
        TRACE_BASE_READ_LOG="${_rs_pfx}.base_read" \
        TRACE_CTX_READ_LOG="${_rs_pfx}.ctx_read" \
        TRACE_CTX_SOURCE_LOG="${_rs_pfx}.ctx_source" \
        TRACE_CFG_WRITE_ATT_LOG="${_rs_pfx}.cfg_write_att" \
        TRACE_CFG_WRITE_OK_LOG="${_rs_pfx}.cfg_write_ok" \
        TRACE_RELOAD_LOG="${_rs_pfx}.reload" \
        IFACE_LOG="${_rs_pfx}.iface_mut" \
        ROUTE_LOG="${_rs_pfx}.route_mut" \
        /bin/sh "$_rs_d/ContextOnly" >/dev/null 2>&1 || _rs_rc=$?
    return "$_rs_rc"
}

# Verify expected WAN and LAN IPv4 addresses in config.xml after a scenario run.
# Args: $1 - sandbox dir, $2 - expected LAN IP. Returns: 0 if both match, 1 otherwise.
# Side effects: none.
verify_state() {
    _vs_d="$1"
    _vs_lan_ip="$2"
    _vs_wan=$("$REAL_XMLSTARLET" sel -t -v "//interfaces/wan/ipaddr" "$_vs_d/config.xml" 2>/dev/null || true)
    _vs_lan=$("$REAL_XMLSTARLET" sel -t -v "//interfaces/lan/ipaddr" "$_vs_d/config.xml" 2>/dev/null || true)
    [ "$_vs_wan" = "198.18.79.131" ] && [ "$_vs_lan" = "$_vs_lan_ip" ]
}

# Collect scalar metric values for scenario $2 into variables prefixed by $2_.
# Args: $1 - sandbox dir, $2 - scenario key (A|B|C). Returns: 0.
# Side effects: sets ${2}_CTX_READ, ${2}_CFG_READ, ${2}_BAK_READ, ${2}_BASE_READ,
#   ${2}_PROC, ${2}_LOCK_WAIT, ${2}_XML_SEL, ${2}_XML_ED, ${2}_XML_OTHER,
#   ${2}_CFG_WRITE_ATT, ${2}_CFG_WRITE_OK, ${2}_RESTART_WAN, ${2}_RELOAD_ALL,
#   ${2}_DNS_RELOAD, ${2}_RELOAD_TOTAL, ${2}_IFACE_MUT, ${2}_ROUTE_MUT.
collect_metrics() {
    _cm_pfx="$1/traces/$2"
    _cm_src=$(line_count "${_cm_pfx}.ctx_source")
    _cm_ext=$(line_count "${_cm_pfx}.ctx_read")
    _cm_ctx=$((_cm_src + _cm_ext))
    _cm_cfg=$(line_count "${_cm_pfx}.cfg_read")
    _cm_bak=$(line_count "${_cm_pfx}.bak_read")
    _cm_base=$(line_count "${_cm_pfx}.base_read")
    _cm_proc_raw=$(line_count "${_cm_pfx}.proc")
    # Each `ps -o ppid= -p ...` in lock.sh pfctx_flock_release is paired 1:1 with `| tr -d '[:space:]'`.
    _cm_ps_tr=$(exact_count "${_cm_pfx}.lock_wait" "ps")
    _cm_proc=$((_cm_proc_raw - _cm_ps_tr))
    _cm_lw=$(line_count "${_cm_pfx}.lock_wait")
    _cm_sel=$(exact_count "${_cm_pfx}.xml" "sel")
    _cm_ed=$(exact_count "${_cm_pfx}.xml" "ed")
    _cm_xml_tot=$(line_count "${_cm_pfx}.xml")
    _cm_xml_other=$((_cm_xml_tot - _cm_sel - _cm_ed))
    _cm_watt=$(line_count "${_cm_pfx}.cfg_write_att")
    _cm_wok=$(line_count "${_cm_pfx}.cfg_write_ok")
    _cm_rwan=$(exact_count "${_cm_pfx}.reload" "restartallwan")
    _cm_rall=$(exact_count "${_cm_pfx}.reload" "rc.reload_all")
    _cm_rdns=$(exact_count "${_cm_pfx}.reload" "dns_reload")
    _cm_rtot=$((_cm_rwan + _cm_rall + _cm_rdns))
    _cm_ifm=$(line_count "${_cm_pfx}.iface_mut")
    _cm_rtm=$(line_count "${_cm_pfx}.route_mut")

    eval "${2}_CTX_READ=\$_cm_ctx"
    eval "${2}_CFG_READ=\$_cm_cfg"
    eval "${2}_BAK_READ=\$_cm_bak"
    eval "${2}_BASE_READ=\$_cm_base"
    eval "${2}_PROC=\$_cm_proc"
    eval "${2}_LOCK_WAIT=\$_cm_lw"
    eval "${2}_XML_SEL=\$_cm_sel"
    eval "${2}_XML_ED=\$_cm_ed"
    eval "${2}_XML_OTHER=\$_cm_xml_other"
    eval "${2}_CFG_WRITE_ATT=\$_cm_watt"
    eval "${2}_CFG_WRITE_OK=\$_cm_wok"
    eval "${2}_RESTART_WAN=\$_cm_rwan"
    eval "${2}_RELOAD_ALL=\$_cm_rall"
    eval "${2}_DNS_RELOAD=\$_cm_rdns"
    eval "${2}_RELOAD_TOTAL=\$_cm_rtot"
    eval "${2}_IFACE_MUT=\$_cm_ifm"
    eval "${2}_ROUTE_MUT=\$_cm_rtm"
}

# Print one 4-column Markdown table row.
# Args: $1 - label, $2 - col A, $3 - col B, $4 - col C. Returns: 0.
# Side effects: writes one line to stdout.
print_md_row() {
    printf '| %s | %s | %s | %s |\n' "$1" "$2" "$3" "$4"
}

# Print the Markdown summary table, per-command wrapped call table, and notes.
# Args: $1 - sandbox dir. Returns: 0. Side effects: writes Markdown to stdout.
print_report() {
    _pr_d="$1"
    printf '### Baseline metrics (ContextOnly, pre-O1..O3)\n\n'
    printf '| Metric | A (fresh) | B (unchanged) | C (LAN IP changed) |\n'
    printf '| --- | ---: | ---: | ---: |\n'
    print_md_row "\`context.sh\` reads (actual source + external)" "$A_CTX_READ" "$B_CTX_READ" "$C_CTX_READ"
    print_md_row "\`config.xml\` reads (live file)" "$A_CFG_READ" "$B_CFG_READ" "$C_CFG_READ"
    print_md_row "\`backup/config.xml.*\` reads (working copy)" "$A_BAK_READ" "$B_BAK_READ" "$C_BAK_READ"
    print_md_row "\`pfctx_base.*\` reads (baseline snapshot)" "$A_BASE_READ" "$B_BASE_READ" "$C_BASE_READ"
    print_md_row "External command calls via PATH wrappers (excl. lock wait/release)" "$A_PROC" "$B_PROC" "$C_PROC"
    print_md_row "Lock wait/release calls (scheduler-dependent: \`sleep\`/\`sh\`/\`ps\`/\`tr\`)" "$A_LOCK_WAIT" "$B_LOCK_WAIT" "$C_LOCK_WAIT"
    print_md_row "\`xml sel\` calls" "$A_XML_SEL" "$B_XML_SEL" "$C_XML_SEL"
    print_md_row "\`xml ed\` calls" "$A_XML_ED" "$B_XML_ED" "$C_XML_ED"
    print_md_row "\`xml\` other (\`val\`/\`fo\`/\`tr\`)" "$A_XML_OTHER" "$B_XML_OTHER" "$C_XML_OTHER"
    print_md_row "\`config.xml\` write attempts (\`mv\`/\`cp\`/\`xml ed -L\`)" "$A_CFG_WRITE_ATT" "$B_CFG_WRITE_ATT" "$C_CFG_WRITE_ATT"
    print_md_row "\`config.xml\` writes succeeded (verified rc=0)" "$A_CFG_WRITE_OK" "$B_CFG_WRITE_OK" "$C_CFG_WRITE_OK"
    print_md_row "Service/interface reload mock calls (total)" "$A_RELOAD_TOTAL" "$B_RELOAD_TOTAL" "$C_RELOAD_TOTAL"
    print_md_row "— \`pfSsh.php playback restartallwan\` (mock)" "$A_RESTART_WAN" "$B_RESTART_WAN" "$C_RESTART_WAN"
    print_md_row "— \`rc.reload_all\` (mock)" "$A_RELOAD_ALL" "$B_RELOAD_ALL" "$C_RELOAD_ALL"
    print_md_row "— \`dns_reload\` (\`PFCTX_DNS_RELOAD_CMD\` mock)" "$A_DNS_RELOAD" "$B_DNS_RELOAD" "$C_DNS_RELOAD"
    print_md_row "Runtime \`ifconfig\` mutations (mock)" "$A_IFACE_MUT" "$B_IFACE_MUT" "$C_IFACE_MUT"
    print_md_row "Runtime \`route\` mutations (mock)" "$A_ROUTE_MUT" "$B_ROUTE_MUT" "$C_ROUTE_MUT"

    printf '\n### External command calls via PATH wrappers (by command, excl. lock wait/release)\n\n'
    printf '| Command | A (fresh) | B (unchanged) | C (LAN IP changed) |\n'
    printf '| --- | ---: | ---: | ---: |\n'
    _pr_ps_a=$(exact_count "$_pr_d/traces/A.lock_wait" "ps")
    _pr_ps_b=$(exact_count "$_pr_d/traces/B.lock_wait" "ps")
    _pr_ps_c=$(exact_count "$_pr_d/traces/C.lock_wait" "ps")
    cat "$_pr_d/traces/A.proc" "$_pr_d/traces/B.proc" "$_pr_d/traces/C.proc" \
        | sort -u \
        | while IFS= read -r _cmd; do
            [ -n "$_cmd" ] || continue
            _ca=$(exact_count "$_pr_d/traces/A.proc" "$_cmd")
            _cb=$(exact_count "$_pr_d/traces/B.proc" "$_cmd")
            _cc=$(exact_count "$_pr_d/traces/C.proc" "$_cmd")
            if [ "$_cmd" = "tr" ]; then
                _ca=$((_ca - _pr_ps_a))
                _cb=$((_cb - _pr_ps_b))
                _cc=$((_cc - _pr_ps_c))
            fi
            printf '%s\t%s\t%s\t%s\t%s\n' "$((_ca + _cb + _cc))" "$_cmd" "$_ca" "$_cb" "$_cc"
        done \
        | sort -t '	' -k1,1nr -k2,2 \
        | while IFS='	' read -r _tot _cmd _ca _cb _cc; do
            print_md_row "\`${_cmd}\`" "$_ca" "$_cb" "$_cc"
        done

    cat <<'EOF'

### Notes

- External command count reflects only commands invoked via PATH wrappers (excluding scheduler-dependent lock wait/release calls in `lock.sh`); shell subshells, builtins, and background lock-holder subshells (`lock.sh`) are not counted.
- Lock wait/release calls (`sleep`, `sh -c 'echo "$PPID"'`, `ps -o ppid= -p ...`, and its paired `tr -d '[:space:]'` in `pfctx_flock_acquire`/`pfctx_flock_release`) are reported separately because they depend on OS scheduling.
- XML and `context.sh` read counts are detected by matching target file paths in arguments of selected file-reading wrappers (`md5sum`, `sha256sum`, `cp`, `cmp`, `diff`, `xml`, `cat`, `grep`, `sed`, `awk`, `head`, `tail`, `wc`).
- Reload counts reflect mock invocations (`pfSsh.php`, `rc.reload_all`, `PFCTX_DNS_RELOAD_CMD`), not real FreeBSD/pfSense services.
- Post-scenario verification (`verify_state`) checks WAN and LAN IPv4 addresses in `config.xml` only.
EOF
}

build_wrappers_and_mocks || {
    echo "ERROR: failed to build wrappers and mocks" >&2
    exit 1
}

SANDBOX="$TMPDIR_ROOT/sb"
setup_sandbox "$SANDBOX" || {
    echo "ERROR: failed to initialize sandbox" >&2
    exit 1
}

# Scenario A: fresh fixtures/config.xml, 2 interfaces (WAN + LAN, gateway, DNS)
write_context_sh "$SANDBOX" "10.201.0.15"
if ! run_scenario "$SANDBOX" "A" || ! verify_state "$SANDBOX" "10.201.0.15"; then
    echo "ERROR: Scenario A failed" >&2
    exit 1
fi
collect_metrics "$SANDBOX" "A"

# Scenario B: repeat run with the exact same unchanged context
if ! run_scenario "$SANDBOX" "B" || ! verify_state "$SANDBOX" "10.201.0.15"; then
    echo "ERROR: Scenario B failed" >&2
    exit 1
fi
collect_metrics "$SANDBOX" "B"

# Scenario C: single interface change (LAN IPv4 address updated)
write_context_sh "$SANDBOX" "10.201.0.25"
if ! run_scenario "$SANDBOX" "C" || ! verify_state "$SANDBOX" "10.201.0.25"; then
    echo "ERROR: Scenario C failed" >&2
    exit 1
fi
collect_metrics "$SANDBOX" "C"

print_report "$SANDBOX"
