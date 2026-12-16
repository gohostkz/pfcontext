# shellcheck shell=sh disable=SC2034,SC2154
# =============================================================================
# Module: tests/lib_common.sh
# Purpose: Shared test-only helpers (T-01..T-03) for pfcontext regression suites.
#   Contains ONLY test reporting, polling, event counting, and host binary
#   resolution helpers; never contains production logic or stateful mocks.
# =============================================================================

# Keep direct suite runs (outside tests/run.sh) isolated from host /etc/context.d/loglevel.
if [ -z "${PFCTX_LOGLEVEL_FILE:-}" ]; then
    PFCTX_LOGLEVEL_FILE="${TMPDIR:-/tmp}/pfctx_test_loglevel.$$"
    export PFCTX_LOGLEVEL_FILE
fi

# Host paths of queue-runner.sh and ContextOnly (S2). tests/run.sh puts them under each suite's own
# directory; a suite run directly would otherwise leave them on the host (/etc/ssh and the certificate
# and SSH key records of an installed pfcontext, the devd reload request, the pkg and resize markers).
# Each one that is not set yet points into ${TMPDIR:-/tmp} with this shell's PID: plain file names
# whose directory exists (lock files are created there), and a directory name that is never created.
_t_host_base="${TMPDIR:-/tmp}/pfctx_test_host.$$"
: "${PFCTX_CERT_STATE:=$_t_host_base.webgui.cert.installed}"
: "${PFCTX_SSHKEY_STATE:=$_t_host_base.sshkeys.installed}"
: "${PFCTX_CERT_HOLD:=$_t_host_base.cert.hold}"
: "${PFCTX_DHCP_PENDING:=$_t_host_base.dhcp.cleanup.pending}"
: "${PFCTX_DHCP_DONE:=$_t_host_base.dhcp.cleanup.done}"
: "${PFCTX_DEVD_RELOAD_FILE:=$_t_host_base.devd.reload}"
: "${PFCTX_PKG_BUSY_FILE:=$_t_host_base.pkg.busy}"
: "${PFCTX_RESIZE_LOCK:=$_t_host_base.resize.lock}"
: "${PFCTX_SSH_DIR:=$_t_host_base.ssh.d}"
export PFCTX_CERT_STATE PFCTX_SSHKEY_STATE PFCTX_CERT_HOLD PFCTX_DHCP_PENDING PFCTX_DHCP_DONE \
    PFCTX_DEVD_RELOAD_FILE PFCTX_PKG_BUSY_FILE PFCTX_RESIZE_LOCK PFCTX_SSH_DIR

# Every other host default of etc/, usr/, pkg/ that production writes, removes, signals or executes (VM3;
# list: ${PFCTX_*:-/host/path} in etc/ usr/ pkg/). Same rule as above: a file in /tmp or /var/run gets a
# plain name next to the ones above (its directory exists, as on pfSense); a path under a directory that
# Linux does not have (/etc/context.d, /var/etc) or that only root may write (/root, /var/log,
# /etc/cron.d) lives in "$_t_host_base.host.d", which is never created, so a write fails as it does on
# Linux today instead of landing on the host. The ones tests/run.sh sets per suite (locks, boot state,
# DNS pending, events, firstboot, var_etc, config cache/lock) get writable names here as there, so a
# suite run directly behaves as under run.sh. Daemon pid files and binaries (devd,
# cron) point there too: production would signal or start the host's daemons. A suite that needs one of
# them sets it (run.sh sets several per suite; its values win, these only fill what is unset).
# Not set here, because the suites rewrite the default inside their copy of the production script with sed
# and an environment value would win over that copy (production reads ${PFCTX_X:-default}): PFCTX_RESOLV_CONF,
# PFCTX_LOG, PFCTX_CONFIG_XML, PFCTX_XML_FILE, PFCTX_BACKUP_DIR, PFCTX_PF_PID_FILE, PFCTX_CONTEXT_BIN,
# PFCTX_RESIZE_BIN. For these the sed lines of each suite are the isolation (README checklist; the host guard
# of tests/emulate_pfsense_path.sh --guard-only checks them on pfSense).
# Kept on the host default, read only and never reached for a write: PFCTX_BOOTING_FILE (existence of
# pfSense's boot flag), PFCTX_CHANGEPASS and PFCTX_NEWSYSLOG_SRC (files read and copied from),
# PFCTX_MODULES_DIR (code read; empty default), PFCTX_PFSENSE_INC_DIR (only the DNS reload reads it;
# PFCTX_DNS_RELOAD_CMD below closes that), PFCTX_APPLY_PENDING_FILE (derived from
# PFCTX_DNS_PENDING_FILE or PFCTX_RUN_LOCK; run.sh unsets it).
# PFCTX_CONTEXT_DEV/PFCTX_CONTEXT_LABEL point to nonexistent sandbox paths too: modules that read the
# context ISO (`queue-runner.sh`, `pfctl_off`, `iface-remap.sh`) default to the host's real /dev/cd0 and
# /dev/iso9660/CONTEXT without them. A suite that tests a context sets both to its own sandbox paths;
# copies of ContextOnly also rewrite the hard-coded /dev/cd0 to their sandbox path in the suite sed.
_t_host_nodir="$_t_host_base.host.d"
t_host_context_dev_default="${_t_host_nodir}/dev/cd0"
t_host_context_label_default="${_t_host_nodir}/dev/iso9660/CONTEXT"
: "${PFCTX_CONTEXT_DEV:=$t_host_context_dev_default}"
: "${PFCTX_CONTEXT_LABEL:=$t_host_context_label_default}"
: "${PFCTX_CONFIG_CACHE:=$_t_host_base.config.cache}"
: "${PFCTX_CONFIG_LOCK:=$_t_host_base.config.lock}"
: "${PFCTX_RUN_LOCK:=$_t_host_base.pfcontext.lock}"
: "${PFCTX_BOOT_LOCK:=$_t_host_base.boot.lock}"
: "${PFCTX_BOOT_STATE:=$_t_host_base.boot.state}"
: "${PFCTX_DNS_PENDING_FILE:=$_t_host_base.dns.pending}"
: "${PFCTX_EVENT_DIR:=$_t_host_base.events}"
: "${PFCTX_STATE_DIR:=$_t_host_nodir/etc/context.d}"
: "${PFCTX_BRIDGES_FILE:=$_t_host_nodir/etc/context.d/bridges}"
: "${PFCTX_FIRSTBOOT_FLAG:=$_t_host_base.firstboot}"
: "${PFCTX_VAR_ETC_DIR:=$_t_host_base.var_etc}"
: "${PFCTX_CRON_DIR:=$_t_host_nodir/etc/cron.d}"
: "${PFCTX_ROOT_HOME:=$_t_host_nodir/root}"
: "${AUTHORIZED_KEYS_FILE:=$_t_host_nodir/root/.ssh/authorized_keys}"
: "${PFCTX_LOG_DIR:=$_t_host_nodir/var/log}"
: "${PFCTX_CRON_PID:=$_t_host_nodir/var/run/cron.pid}"
: "${PFCTX_DEVD_PID:=$_t_host_nodir/var/run/devd.pid}"
: "${PFCTX_SSHD_PID:=$_t_host_nodir/var/run/sshd.pid}"
: "${PFCTX_CRON_BIN:=$_t_host_nodir/usr/sbin/cron}"
: "${PFCTX_DEVD_BIN:=$_t_host_nodir/sbin/devd}"
export PFCTX_CONFIG_CACHE PFCTX_CONFIG_LOCK PFCTX_RUN_LOCK PFCTX_BOOT_LOCK PFCTX_BOOT_STATE PFCTX_DNS_PENDING_FILE \
    PFCTX_EVENT_DIR PFCTX_STATE_DIR PFCTX_BRIDGES_FILE PFCTX_FIRSTBOOT_FLAG PFCTX_VAR_ETC_DIR PFCTX_CRON_DIR \
    PFCTX_ROOT_HOME AUTHORIZED_KEYS_FILE PFCTX_LOG_DIR PFCTX_CRON_PID PFCTX_DEVD_PID PFCTX_SSHD_PID \
    PFCTX_CRON_BIN PFCTX_DEVD_BIN PFCTX_CONTEXT_DEV PFCTX_CONTEXT_LABEL

# Fail fast if a suite or its environment points at the host's real context disk or label. Tests must
# use nonexistent sandbox defaults or their own sandbox paths. This check runs on Linux and pfSense.
case "$PFCTX_CONTEXT_DEV" in
    /dev/cd*|/dev/acd*|/dev/iso9660/*)
        printf 'ERROR: tests must not use the real context device %s (set PFCTX_CONTEXT_DEV to a sandbox path)\n' "$PFCTX_CONTEXT_DEV" >&2
        exit 3
        ;;
esac
case "$PFCTX_CONTEXT_LABEL" in
    /dev/iso9660/*)
        printf 'ERROR: tests must not use the real context label %s (set PFCTX_CONTEXT_LABEL to a sandbox path)\n' "$PFCTX_CONTEXT_LABEL" >&2
        exit 3
        ;;
esac

# T_SYS_PATH - the system directories a sandbox puts after its mock directory when it rewrites the
# "PATH=" line of a production script: sed "s|^PATH=.*|PATH=$MOCK_BIN:$T_SYS_PATH|". Never /sbin or
# /usr/sbin (real ifconfig, route, sysctl, mount...). tests/emulate_pfsense_path.sh sets it to a directory
# laid out like pfSense: no md5/md5sum/sha256/sha256sum (in /sbin there), no python3, no flock, fsync(1).
: "${T_SYS_PATH:=/usr/bin:/bin}"
export T_SYS_PATH

# Print a 4-column tab-separated test result row and update PASS/FAIL/SKIP counters.
# Args: $1 - case number, $2 - title, $3 - status (PASS|FAIL|SKIP), $4 - detail.
report_case() {
    printf '%s\t%s\t%s\t%s\n' "$1" "$2" "$3" "$4"
    case "$3" in
        PASS) PASS_COUNT=$((PASS_COUNT + 1)) ;;
        FAIL) FAIL_COUNT=$((FAIL_COUNT + 1)) ;;
        SKIP) SKIP_COUNT=$((SKIP_COUNT + 1)) ;;
    esac
}

# Wait until path $1 exists, polling every 0.05s up to $2 iterations (default 200).
# Args: $1 - path, $2 - optional max iterations (default 200). Returns: 0 if exists, 1 on timeout.
_wait_for_file_n() {
    _wfi=0
    _wfm="${2:-200}"
    while [ ! -e "$1" ] && [ "$_wfi" -lt "$_wfm" ]; do
        sleep 0.05
        _wfi=$((_wfi + 1))
    done
    [ -e "$1" ]
}

# Wait until path $1 exists, polling every 0.05s up to $2 iterations (default 200).
# Args: $1 - path, $2 - optional max iterations (default 200). Returns: 0 if exists, 1 on timeout.
wait_for_file() {
    _wait_for_file_n "$1" "${2:-200}"
}

# Wait until process $1 exits, polling every 0.05s up to 100 iterations.
# Args: $1 - PID (empty returns 0 immediately). Returns: 0 if exited, 1 if still alive.
wait_for_pid_exit() {
    _wpe_pid="${1:-}"
    [ -n "$_wpe_pid" ] || return 0
    _wpe_i=0
    while kill -0 "$_wpe_pid" 2>/dev/null && [ "$_wpe_i" -lt 100 ]; do
        sleep 0.05
        _wpe_i=$((_wpe_i + 1))
    done
    ! kill -0 "$_wpe_pid" 2>/dev/null
}

# Wait until process $1 has command name $2 (basename of ps -o comm=), polling every 0.1 s up to
# $3 polls (default 50 = about 5 s). A child started in the background may still be sh between
# fork and exec, so a name or start-time check made immediately can observe sh instead of the
# stand-in binary. Prints a diagnostic on timeout.
# Args: $1 - PID, $2 - expected command name, $3 - optional max polls (default 50).
# Returns: 0 if the command name matched, 1 on timeout.
wait_for_process_comm() {
    _wpc_pid="${1:-}"
    _wpc_name="${2:-}"
    _wpc_max="${3:-50}"
    case "$_wpc_max" in ''|*[!0-9]*|0) _wpc_max=50 ;; esac
    _wpc_i=0
    _wpc_comm=""
    while :; do
        _wpc_comm=$(ps -o comm= -p "$_wpc_pid" 2>/dev/null | tr -d '[:space:]')
        [ "${_wpc_comm##*/}" = "$_wpc_name" ] && return 0
        [ "$_wpc_i" -lt "$_wpc_max" ] || break
        sleep 0.1
        _wpc_i=$((_wpc_i + 1))
    done
    printf 'wait_for_process_comm: PID %s did not become %s (last comm=%s)\n' \
        "$_wpc_pid" "$_wpc_name" "${_wpc_comm:-unavailable}" >&2
    return 1
}

# Succeeds while process $1 exists and is not a zombie (a finished child not yet reaped still
# answers kill -0). Args: $1 - PID. Returns: 0 if running, 1 otherwise.
t_pid_running() {
    _tpr_st=$(ps -o stat= -p "$1" 2>/dev/null) || return 1
    case "$_tpr_st" in *Z*|'') return 1 ;; esac
    return 0
}

# Bounded reap of child $1: wait up to $2 polls of 0.05 s (default 600) for it to exit, else kill -KILL
# it and the optional extra PIDs $3... (for example the command a lock holder runs); then wait for it.
# Sets T_REAP_RC to the child's exit status (that of the kill when it was killed).
# Args: $1 - child PID, $2 - polls, $3... - PIDs killed with it. Returns: 0 if it exited by itself
# (whatever its status: check T_REAP_RC), 1 if it had to be killed.
t_reap() {
    _trp_pid="$1"; _trp_m="${2:-600}"
    if [ "$#" -ge 2 ]; then shift 2; else shift "$#"; fi
    _trp_i=0
    while t_pid_running "$_trp_pid" && [ "$_trp_i" -lt "$_trp_m" ]; do
        sleep 0.05
        _trp_i=$((_trp_i + 1))
    done
    _trp_rc=0
    if t_pid_running "$_trp_pid"; then
        kill -KILL "$_trp_pid" "$@" 2>/dev/null
        _trp_rc=1
    fi
    T_REAP_RC=0
    wait "$_trp_pid" 2>/dev/null || T_REAP_RC=$?
    return "$_trp_rc"
}

# Count matching entries in $PFCTX_EVENT_DIR at maxdepth 1.
# Args: $@ - find predicate arguments. Output: integer count on stdout.
ev_count() {
    find "$PFCTX_EVENT_DIR" -maxdepth 1 "$@" 2>/dev/null | wc -l | awk '{print $1}'
}

# Return the first executable path or PATH command from $@ (direct -x check then command -v).
# Args: $@ - candidate paths or command names. Output: resolved path. Returns: 0 if found, 1 otherwise.
first_executable() {
    for _fe_cand in "$@"; do
        if [ -x "$_fe_cand" ]; then printf '%s' "$_fe_cand"; return 0; fi
        _fe_r=$(command -v "$_fe_cand" 2>/dev/null || true)
        if [ -n "$_fe_r" ] && [ -x "$_fe_r" ]; then printf '%s' "$_fe_r"; return 0; fi
    done
    return 1
}

# Strict variant: skip empty args; resolve absolute paths only via -x, bare names only via PATH.
# Args: $@ - candidate paths or command names. Output: resolved path. Returns: 0 if found, 1 otherwise.
first_executable_strict() {
    for _fes_cand in "$@"; do
        [ -n "$_fes_cand" ] || continue
        case "$_fes_cand" in
            /*) if [ -x "$_fes_cand" ]; then printf '%s' "$_fes_cand"; return 0; fi ;;
            *)
                _fes_r=$(command -v "$_fes_cand" 2>/dev/null || true)
                if [ -n "$_fes_r" ] && [ -x "$_fes_r" ]; then printf '%s' "$_fes_r"; return 0; fi
                ;;
        esac
    done
    return 1
}

# DNS reload of reload-iface.sh (L1). Without PFCTX_DNS_RELOAD_CMD it loads the pfSense PHP API from
# PFCTX_PFSENSE_INC_DIR (default /etc/inc) whenever that is set, /etc/inc or /etc/version exists or uname
# says FreeBSD, i.e. on pfSense: system_resolvconf_generate(), services_dnsmasq_configure() and
# services_unbound_configure() of the HOST then rewrite /etc/resolv.conf, /var/etc, /tmp/config.cache. On
# Linux it skips with a WARN instead; a stub inc dir would need php and stub .inc files. A command that does
# nothing takes the same branch on both: the reload "succeeds" ("pfSense DNS services synchronized") and
# the resolv.conf check that follows runs as before. A suite that tests the PHP branch unsets it and points
# PFCTX_PFSENSE_INC_DIR and PFCTX_DNS_PHP_BIN at stubs (test_dns.sh); never at /etc/inc.
if [ -z "${PFCTX_DNS_RELOAD_CMD:-}" ]; then
    PFCTX_DNS_RELOAD_CMD=$(first_executable_strict /usr/bin/true /bin/true) || PFCTX_DNS_RELOAD_CMD=/usr/bin/true
fi
export PFCTX_DNS_RELOAD_CMD

# Every variable above that keeps production off a host path. A case that runs production under "env -i"
# (an empty environment) passes them on itself, before its own assignments (later ones win in env):
#   set --; for _v in $T_SANDBOX_ENV_VARS; do eval "set -- \"\$@\" \"$_v=\${$_v}\""; done
#   env -i PATH="$MOCK_BIN:$T_SYS_PATH" "$@" PFCTX_LOG="$d/log" ... sh "$d/ContextOnly"
T_SANDBOX_ENV_VARS="PFCTX_LOGLEVEL_FILE PFCTX_CERT_STATE PFCTX_SSHKEY_STATE PFCTX_CERT_HOLD PFCTX_DHCP_PENDING
PFCTX_DHCP_DONE PFCTX_DEVD_RELOAD_FILE PFCTX_PKG_BUSY_FILE PFCTX_RESIZE_LOCK PFCTX_SSH_DIR PFCTX_CONFIG_CACHE
PFCTX_CONFIG_LOCK PFCTX_RUN_LOCK PFCTX_BOOT_LOCK PFCTX_BOOT_STATE PFCTX_DNS_PENDING_FILE PFCTX_EVENT_DIR
PFCTX_STATE_DIR PFCTX_BRIDGES_FILE PFCTX_FIRSTBOOT_FLAG PFCTX_VAR_ETC_DIR PFCTX_CRON_DIR PFCTX_ROOT_HOME
AUTHORIZED_KEYS_FILE PFCTX_LOG_DIR PFCTX_CRON_PID PFCTX_DEVD_PID PFCTX_SSHD_PID PFCTX_CRON_BIN PFCTX_DEVD_BIN
PFCTX_DNS_RELOAD_CMD PFCTX_CONTEXT_DEV PFCTX_CONTEXT_LABEL"

# Resolve real xmlstarlet binary respecting XMLSTARLET_BINARY override.
# Output: executable path on stdout. Returns: 0 if found, 1 otherwise.
resolve_xmlstarlet_binary() {
    if [ -n "${XMLSTARLET_BINARY:-}" ]; then
        first_executable "$XMLSTARLET_BINARY"
        return $?
    fi
    first_executable xmlstarlet xml /opt/pf/php-tools/extracted/usr/bin/xmlstarlet
}

# Resolve real PHP CLI binary respecting PHP_BINARY override and caller-supplied fallback candidates.
# Args: $@ - fallback candidate list. Output: executable path on stdout. Returns: 0 if found, 1 otherwise.
resolve_php_binary_from() {
    if [ -n "${PHP_BINARY:-}" ]; then
        first_executable "$PHP_BINARY"
        return $?
    fi
    first_executable "$@"
}

# ---- Advisory lock tool of the host: lockf(1) (FreeBSD, pfSense) or flock(1) (util-linux) ----
# Resolved once when this file is sourced, in the order lock.sh uses (lockf first), so a later PATH
# change (a case that puts the lockf model first) does not change the probes. Both take flock(2)-style
# locks (FreeBSD lockf opens with O_EXLOCK), the same kind as the holder in lock.sh.
# T_LOCK_TOOL - lockf|flock|"" (none); T_LOCK_BIN - its absolute path. Option lists, for scripts and
# mocks written by a suite ("$T_LOCK_BIN" $T_LOCK_NB <file> <cmd...>):
#   T_LOCK_NB   - take the lock on a file without waiting, run the command;
#   T_LOCK_HOLD - wait for the lock on a file without a limit, run the command;
#   T_LOCK_FDX  - wait for the lock on an open descriptor without a limit (the lock stays on it).
# lockf without -k removes the lock file afterwards, so every lockf form on a file passes -k.
if T_LOCK_BIN=$(first_executable_strict lockf); then
    T_LOCK_TOOL=lockf; T_LOCK_NB="-k -s -t 0"; T_LOCK_HOLD="-k -s"; T_LOCK_FDX="-s"
elif T_LOCK_BIN=$(first_executable_strict flock); then
    T_LOCK_TOOL=flock; T_LOCK_NB="-n"; T_LOCK_HOLD="-x"; T_LOCK_FDX="-x"
else
    T_LOCK_BIN=""; T_LOCK_TOOL=""; T_LOCK_NB=""; T_LOCK_HOLD=""; T_LOCK_FDX=""
fi

# T_SED_GNU - 1 when sed is GNU sed (has --version). The sed mocks of the suites turn the FreeBSD form
# "sed -i ''" into GNU "sed -i" only then: BSD sed (pfSense) takes "-i ''" itself.
T_SED_GNU=0
if sed --version >/dev/null 2>&1; then T_SED_GNU=1; fi

# Put wrappers of the host's hash tools into directory $1: for each of md5 md5sum sha256 sha256sum found
# in PATH or in /sbin, /usr/bin, /bin (pfSense keeps them in /sbin, which a sandbox PATH never contains),
# "$1/<name>" runs it by absolute path. A file of that name already in $1 is kept, so a fake stays a fake.
# Only these read-only tools are reachable this way. Args: $1 - directory. Returns: 0 on success.
t_hash_tools_install() {
    [ -d "$1" ] || mkdir -p "$1" || return 1
    for _thi_n in md5 md5sum sha256 sha256sum; do
        [ -e "$1/$_thi_n" ] && continue
        _thi_p=$(first_executable_strict "$_thi_n" /sbin/"$_thi_n" /usr/bin/"$_thi_n" /bin/"$_thi_n") || continue
        case "$_thi_p" in "$1"/*) continue ;; esac
        [ ! -L "$1/$_thi_n" ] || continue
        ( set -C; printf '#!/bin/sh\nexec "%s" "$@"\n' "$_thi_p" > "$1/$_thi_n" ) && chmod 0755 "$1/$_thi_n" || return 1
    done
    return 0
}

# Print the permission bits of file $1 as octal digits without a leading zero (640, 4755), the same
# on GNU (stat -c %a) and BSD (stat -f %Lp gives the rwx bits, %Mp the setuid/setgid/sticky digit;
# "%Mp%Lp" would print 0640). Args: $1 - path. Output: the mode. Returns: 0 on success, 1 otherwise.
t_file_mode() {
    if _tfm_v=$(stat -c '%a' "$1" 2>/dev/null); then
        printf '%s\n' "$_tfm_v"
        return 0
    fi
    _tfm_l=$(stat -f '%Lp' "$1" 2>/dev/null) || return 1
    _tfm_m=$(stat -f '%Mp' "$1" 2>/dev/null) || return 1
    case "$_tfm_m" in ''|0) printf '%s\n' "$_tfm_l" ;; *) printf '%s%s\n' "$_tfm_m" "$_tfm_l" ;; esac
}

# Write an fsync(1) mock to "$1/fsync" that first runs the shell command in $MOCK_SYNC_HOOK_CMD (when
# set), then the host's fsync if there is one (FreeBSD: /usr/bin/fsync; sync-conf.sh prefers it to
# sync), else sync. Suites that hook the flush before rename install it next to their sync mock, so the
# hook runs on both branches. Args: $1 - directory. Returns: 0 on success.
t_fsync_mock_install() {
    _tfs_real=$(first_executable_strict fsync /usr/bin/fsync /bin/fsync || true)
    case "$_tfs_real" in "$1"/*) _tfs_real="" ;; esac
    _tfs_sync=$(first_executable_strict sync /bin/sync /usr/bin/sync) || return 1
    rm -f "$1/fsync" || return 1
    ( set -C
      {
        printf '#!/bin/sh\n'
        printf 'if [ -n "${MOCK_SYNC_HOOK_CMD:-}" ]; then sh -c "$MOCK_SYNC_HOOK_CMD"; fi\n'
        if [ -n "$_tfs_real" ]; then
            printf 'exec "%s" "$@"\n' "$_tfs_real"
        else
            printf 'for _f in "$@"; do [ -e "$_f" ] || { echo "fsync: $_f: No such file or directory" >&2; exit 1; }; done\n'
            printf 'exec "%s"\n' "$_tfs_sync"
        fi
      } > "$1/fsync" ) && chmod 0755 "$1/fsync"
}

# Try to take the lock on file $1 without waiting and release it at once.
# Args: $1 - lock file. Returns: 0 if the lock was free, non-zero otherwise.
t_lock_try() {
    # shellcheck disable=SC2086 # An option list.
    "$T_LOCK_BIN" $T_LOCK_NB "$1" true
}

# Wait up to $1 seconds for the lock on file $2, then release it at once.
# Args: $1 - seconds, $2 - lock file. Returns: 0 if the lock was taken in time, non-zero otherwise.
t_lock_wait() {
    if [ "$T_LOCK_TOOL" = "lockf" ]; then
        "$T_LOCK_BIN" -k -s -t "$1" "$2" true
    else
        "$T_LOCK_BIN" -w "$1" "$2" true
    fi
}

# Run a command while holding the lock on file $1 (waits for the lock without a limit).
# Args: $1 - lock file, $2... - command and arguments. Returns: exit code of the command (or of the tool).
t_lock_hold() {
    _tlh_f="$1"; shift
    # shellcheck disable=SC2086 # An option list.
    "$T_LOCK_BIN" $T_LOCK_HOLD "$_tlh_f" "$@"
}

# Like t_lock_hold, but gives up (exit 75) when the lock is not taken within $1 seconds.
# Args: $1 - seconds, $2 - lock file, $3... - command. Returns: the command's status, or 75.
t_lock_hold_to() {
    _tlt_s="$1"; _tlt_f="$2"; shift 2
    if [ "$T_LOCK_TOOL" = "lockf" ]; then
        "$T_LOCK_BIN" -k -s -t "$_tlt_s" "$_tlt_f" "$@"
    else
        "$T_LOCK_BIN" -x -w "$_tlt_s" -E 75 "$_tlt_f" "$@"
    fi
}

# Put the host lock tool (lockf or flock) into directory $1 under its own name, so a PATH that starts
# with $1 and then has fixed system directories finds it before /usr/bin/flock: lock.sh then takes the
# same branch as with the suite's PATH (lockf under tests/emulate_pfsense_path.sh). An existing file of
# that name (a suite's own mock) is kept. Args: $1 - directory. Returns: 0 on success.
t_lock_tool_install() {
    [ -n "$T_LOCK_TOOL" ] && [ -n "$T_LOCK_BIN" ] || return 0
    mkdir -p "$1" || return 1
    [ -e "$1/$T_LOCK_TOOL" ] && return 0
    printf '#!/bin/sh\nexec "%s" "$@"\n' "$T_LOCK_BIN" > "$1/$T_LOCK_TOOL" && chmod 0755 "$1/$T_LOCK_TOOL"
}

# Copy the script $1 into directory $2 with its "PATH=" line led by $2/lockbin, which holds only the
# host lock tool (t_lock_tool_install); the production PATH follows unchanged. For scripts run
# from the source tree that reset PATH to system directories (rc.d/pfcontext.sh). Prints the copy's path.
# Args: $1 - script, $2 - directory. Returns: 0 on success, 1 if the copy has no such PATH line.
t_lock_path_copy() {
    _tlp_dst="$2/$(basename -- "$1")"
    t_lock_tool_install "$2/lockbin" || return 1
    sed "s|^PATH=|PATH=$2/lockbin:|" "$1" > "$_tlp_dst" || return 1
    grep -q "^PATH=$2/lockbin:" "$_tlp_dst" || return 1
    chmod 0755 "$_tlp_dst"
    printf '%s\n' "$_tlp_dst"
}

# Lock the open file description of descriptor $1 of the calling shell (waits without a limit); the lock
# stays until every copy of that descriptor is closed. Args: $1 - fd number. Returns: 0 when locked.
t_lock_fd() {
    # shellcheck disable=SC2086 # An option list.
    "$T_LOCK_BIN" $T_LOCK_FDX "$1"
}

# Print "<dev>:<inode>" of the file open on descriptor $2 of the calling process, through php://fd
# (FreeBSD has /dev/fd/N for N > 2 only with fdescfs, Linux /proc is absent on FreeBSD).
# Args: $1 - php binary, $2 - fd number. Output: dev:inode. Returns: 0 on success.
t_fd_devino() {
    # shellcheck disable=SC2016 # PHP expands its own variables.
    "$1" -r '$f = @fopen("php://fd/" . $argv[1], "r"); if ($f === false) { exit(1); }
        $s = fstat($f); if ($s === false) { exit(1); } echo $s["dev"], ":", $s["ino"], "\n";' "$2"
}

# Print "<dev>:<inode>" of path $2 (the same numbers t_fd_devino prints for an open descriptor).
# Args: $1 - php binary, $2 - path. Output: dev:inode. Returns: 0 on success.
t_path_devino() {
    # shellcheck disable=SC2016 # PHP expands its own variables.
    "$1" -r '$s = @stat($argv[1]); if ($s === false) { exit(1); } echo $s["dev"], ":", $s["ino"], "\n";' "$2"
}

# Replace the current process with "sh <script> <args>" after setting signal $2 back to its default
# action. A background job of a non-interactive sh starts with SIGINT/SIGQUIT ignored and no script can
# undo that (trap - keeps a signal that was ignored on entry); php pcntl can.
# Args: $1 - php binary, $2 - INT|QUIT|TERM, $3 - script, $4... - arguments.
# Returns: does not return on success; 70 when pcntl is missing, 71 when the exec fails.
t_exec_dfl() {
    _ted_php="$1"; _ted_sig="$2"; shift 2
    # shellcheck disable=SC2016 # PHP expands its own variables.
    exec "$_ted_php" -r 'if (!function_exists("pcntl_exec")) { exit(70); }
        pcntl_signal(constant("SIG" . $argv[1]), SIG_DFL);
        $sh = is_executable("/bin/sh") ? "/bin/sh" : "sh";
        pcntl_exec($sh, array_slice($argv, 2)); exit(71);' "$_ted_sig" "$@"
}

# True when php $1 has pcntl (t_exec_dfl and the lockf model's command mode need it).
# Args: $1 - php binary. Returns: 0 if pcntl is available.
t_php_has_pcntl() {
    "$1" -r 'exit(function_exists("pcntl_exec") ? 0 : 1);' 2>/dev/null
}

# Install the FreeBSD lockf(1) model (tests/fixtures/lockf_freebsd_model.php) as "lockf" in directory $2.
# Needs SCRIPT_DIR (the tests directory). Args: $1 - php binary, $2 - directory. Returns: 0 on success.
t_lockf_model_install() {
    _tlm_src="$SCRIPT_DIR/fixtures/lockf_freebsd_model.php"
    [ -f "$_tlm_src" ] || return 1
    # A new file only (noclobber after rm): never written through a link to the host's lockf.
    rm -f "$2/lockf" || return 1
    ( set -C; printf '#!/bin/sh\nexec "%s" "%s" "$@"\n' "$1" "$_tlm_src" > "$2/lockf" ) && chmod 0755 "$2/lockf"
}

# Run one test case: `run_case <num> <title> <function>`; needs TMPDIR_ROOT.
# The case function passes with exit code 0, skips with skip_case (77 plus marker), and fails otherwise.
# With PFCTX_CASE_JOBS > 1 the case runs in the background (at most that many
# at once) and its result is printed by run_cases_wait, in submission order.
# Only for suites whose cases use separate sandboxes and share no state.
# Without PFCTX_CASE_JOBS the case runs and is reported at once.
_RC_PIDS=""
# True when process $1 no longer runs. An unreaped child shows up as a zombie
# (state Z) and still answers kill -0, so ask ps.
_rc_gone() {
    _rc_state=$(ps -o stat= -p "$1" 2>/dev/null | tr -d '[:space:]')
    case "$_rc_state" in ''|Z*) return 0 ;; esac
    return 1
}

# Mark the running case as skipped: print the skip marker and return 77. A case function uses it as
# `skip_case "reason"; return` (a bare `return` keeps the 77). Only this marker plus exit code 77 is a SKIP;
# a 77 without the marker (a stray exit code of some command) stays a FAIL, so a failure cannot hide as a skip.
# Args: $* - reason, shown in the SKIP row. Output: the marker line on stdout. Returns: 77.
skip_case() {
    printf 'PFCTX_SKIP: %s\n' "$*"
    return 77
}

# Report one finished case. Args: $1 - number, $2 - title, $3 - exit code of the case function,
# $4 - file with its output. Exit code 0 is PASS; 77 with the skip marker in the output is SKIP (the reason
# is the marker text); anything else, including an empty or non-numeric code of a killed worker, is FAIL.
# Output: one result row via report_case (and the case output when PFCTX_DEBUG is set for a FAIL).
_rc_report() {
    case "$3" in
        0)
            report_case "$1" "$2" "PASS" "ok"
            return 0
            ;;
        77)
            if grep -q '^PFCTX_SKIP: ' "$4" 2>/dev/null; then
                report_case "$1" "$2" "SKIP" "$(sed -n 's/^PFCTX_SKIP: //p' "$4" | tail -n 1 | tr '\t' ' ')"
                return 0
            fi
            ;;
    esac
    report_case "$1" "$2" "FAIL" "assertion_failed"
    if [ -n "${PFCTX_DEBUG:-}" ] && [ -f "$4" ]; then
        sed 's/^/    | /' "$4"
    fi
    return 0
}

run_case() {
    _rc_num="$1"; _rc_title="$2"; _rc_fn="$3"
    _rc_jobs="${PFCTX_CASE_JOBS:-1}"
    case "$_rc_jobs" in ''|*[!0-9]*|0) _rc_jobs=1 ;; esac
    if [ "$_rc_jobs" -le 1 ]; then
        _rc_code=0
        ( PFCTX_LOGLEVEL_FILE="$TMPDIR_ROOT/case_${_rc_num}.loglevel"; export PFCTX_LOGLEVEL_FILE; "$_rc_fn" ) > "$TMPDIR_ROOT/case_$_rc_num.out" 2>&1 || _rc_code=$?
        _rc_report "$_rc_num" "$_rc_title" "$_rc_code" "$TMPDIR_ROOT/case_$_rc_num.out"
        return 0
    fi
    # A repeated number would share its result files with the first case.
    if [ -e "$TMPDIR_ROOT/case_$_rc_num.title" ]; then
        echo "run_case: duplicate case number $_rc_num" >&2
        return 1
    fi
    # shellcheck disable=SC2015 # Either write can fail and reject the case.
    printf '%s' "$_rc_title" > "$TMPDIR_ROOT/case_$_rc_num.title" \
        && printf '%s\n' "$_rc_num" >> "$TMPDIR_ROOT/case_order" || {
        echo "run_case: cannot record case $_rc_num" >&2
        return 1
    }
    # Wait for a free slot. Entries of _RC_PIDS are "pid:case"; a case is done
    # when its .rc exists. A worker that died without one (killed) frees its slot
    # too and is reported as a failure by run_cases_wait.
    _rc_polls=0
    while :; do
        _rc_live=""; _rc_n=0
        _rc_polls=$((_rc_polls + 1))
        for _rc_e in $_RC_PIDS; do
            # Look for a dead worker only about once a second (ps costs a fork).
            if [ -e "$TMPDIR_ROOT/case_${_rc_e#*:}.rc" ] \
                || { [ $((_rc_polls % 20)) -eq 0 ] && _rc_gone "${_rc_e%%:*}"; }; then
                wait "${_rc_e%%:*}" 2>/dev/null || true
                continue
            fi
            _rc_live="$_rc_live $_rc_e"; _rc_n=$((_rc_n + 1))
        done
        _RC_PIDS="$_rc_live"
        [ "$_rc_n" -lt "$_rc_jobs" ] && break
        sleep 0.05
    done
    (
        # The raw exit code is kept: run_cases_wait tells PASS (0) and SKIP (77 + marker) from FAIL.
        _rc_st=0
        ( PFCTX_LOGLEVEL_FILE="$TMPDIR_ROOT/case_${_rc_num}.loglevel"; export PFCTX_LOGLEVEL_FILE; "$_rc_fn" ) > "$TMPDIR_ROOT/case_$_rc_num.out" 2>&1 || _rc_st=$?
        printf '%s\n' "$_rc_st" > "$TMPDIR_ROOT/case_$_rc_num.tmp"
        mv "$TMPDIR_ROOT/case_$_rc_num.tmp" "$TMPDIR_ROOT/case_$_rc_num.rc"
    ) &
    _RC_PIDS="$_RC_PIDS $!:$_rc_num"
}

# Wait for the background cases and report them in submission order.
# A case that left no result (killed) is a failure.
run_cases_wait() {
    wait
    _RC_PIDS=""
    [ -f "$TMPDIR_ROOT/case_order" ] || return 0
    while IFS= read -r _rc_num; do
        _rc_title=$(cat "$TMPDIR_ROOT/case_$_rc_num.title")
        _rc_code=$(cat "$TMPDIR_ROOT/case_$_rc_num.rc" 2>/dev/null)
        case "$_rc_code" in ''|*[!0-9]*) _rc_code=1 ;; esac
        _rc_report "$_rc_num" "$_rc_title" "$_rc_code" "$TMPDIR_ROOT/case_$_rc_num.out"
    done < "$TMPDIR_ROOT/case_order"
    rm -f "$TMPDIR_ROOT/case_order"
}
