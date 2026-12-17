#!/bin/sh
# =============================================================================
# Module: queue-runner.sh
# Purpose: Cron-triggered background queue processor for both ResizeZfs
#   (resize.ev.*/resize.inflight.*/resize.retry.*) and ContextOnly
#   (ev.*/inflight.*/retry.*) deferred, orphaned inflight, and retry-pending
#   events when no new devd/boot event arrives (e.g., after pkg deferral rc=75,
#   concurrent lock contention rc=75, max reruns, transient errors, or SIGKILL).
#   Strictly enforces ResizeZfs -> ContextOnly execution order.
# Inputs:
#   PFCTX_RESIZE_LOCK (default /var/run/pfcontext.resize.lock),
#   PFCTX_RESIZE_BIN (default /etc/context.d/modules/ResizeZfs),
#   PFCTX_RUN_LOCK (default /var/run/pfcontext.lock),
#   PFCTX_EVENT_DIR (default /var/run/pfcontext.events),
#   PFCTX_CONTEXT_BIN (default /etc/context.d/ContextOnly),
#   PFCTX_MODULES_DIR, PFCTX_LOG, PFCTX_NOW_EPOCH, PFCTX_VERSION,
#   PFCTX_PKG_BUSY_FILE, PFCTX_DEVD_RELOAD_FILE (default /var/run/pfcontext.devd.reload),
#   PFCTX_DHCP_PENDING, PFCTX_DHCP_DONE, PFCTX_CERT_STATE, PFCTX_CERT_HOLD, PFCTX_BOOTING_FILE,
#   PFCTX_SSHKEY_STATE, PFCTX_SSH_DIR, PFCTX_BOOT_EPOCH,
#   PFCTX_CONTEXT_DEV (default /dev/cd0) and PFCTX_CONTEXT_LABEL (default /dev/iso9660/CONTEXT),
#   read only for a leftover apply intent, see below.
# Outputs / Exit codes:
#   0   - queues empty / only permanent failures or future retries / locks busy /
#         or handlers completed (including rc=75 on concurrent race)
#   130 - interrupted by SIGINT while holding resize or run lock
#   143 - interrupted by SIGTERM while holding resize or run lock
#   >0  - ResizeZfs/ContextOnly failed or critical lock/security error
# Dependencies:
#   etc/context.d/modules/lock.sh (pfctx_flock_acquire, pfctx_flock_release,
#   pfctx_queue_scan_actionable, pfctx_now_epoch, pfctx_read_version, pfctx_ctx_policy),
#   ResizeZfs, ContextOnly, tar, timeout, env, /bin/sh (PF_CONTEXT of the context ISO, at most once
#   per tick, see _qr_apply_pending_reason).
# Modified system files:
#   $LOG (only when actionable queue work triggers execution or on error).
# Side effects:
#   Never launches ResizeZfs/ContextOnly on empty queues or non-due backoff retries;
#   never writes to the queue directory when locks are busy; sets
#   PFCTX_NO_ENQUEUE_ON_BUSY=1 so queue-runner never generates self-events;
#   ResizeZfs failure never blocks queued ContextOnly execution.
# FreeBSD / pfSense specifics:
#   Invoked every 60 seconds via /etc/cron.d/context (* * * * * root) instead of
#   maintaining an extra persistent resident daemon on pfSense.
# =============================================================================

PATH=/sbin:/bin:/usr/sbin:/usr/bin:/usr/local/sbin:/usr/local/bin:/root/bin
LOG="${PFCTX_LOG:-/var/log/context.log}"
PFCTX_RESIZE_LOCK="${PFCTX_RESIZE_LOCK:-/var/run/pfcontext.resize.lock}"
PFCTX_RESIZE_BIN="${PFCTX_RESIZE_BIN:-/etc/context.d/modules/ResizeZfs}"
PFCTX_RUN_LOCK="${PFCTX_RUN_LOCK:-/var/run/pfcontext.lock}"
PFCTX_EVENT_DIR="${PFCTX_EVENT_DIR:-/var/run/pfcontext.events}"
PFCTX_CONTEXT_BIN="${PFCTX_CONTEXT_BIN:-/etc/context.d/ContextOnly}"
PFCTX_PKG_BUSY_FILE="${PFCTX_PKG_BUSY_FILE:-/var/run/pfcontext.pkg.busy}"
PFCTX_DEVD_RELOAD_FILE="${PFCTX_DEVD_RELOAD_FILE:-/var/run/pfcontext.devd.reload}"
PFCTX_DNS_PENDING_FILE="${PFCTX_DNS_PENDING_FILE:-/var/run/pfcontext.dns.pending}"
if [ -z "${PFCTX_APPLY_PENDING_FILE:-}" ]; then
    if [ "$PFCTX_DNS_PENDING_FILE" != "/var/run/pfcontext.dns.pending" ]; then
        PFCTX_APPLY_PENDING_FILE="$(dirname -- "$PFCTX_DNS_PENDING_FILE")/pfcontext.apply.pending"
    elif [ "$PFCTX_RUN_LOCK" != "/var/run/pfcontext.lock" ]; then
        PFCTX_APPLY_PENDING_FILE="$(dirname -- "$PFCTX_RUN_LOCK")/pfcontext.apply.pending"
    else
        PFCTX_APPLY_PENDING_FILE="/var/run/pfcontext.apply.pending"
    fi
fi
PFCTX_EVENT_TYPE="${PFCTX_EVENT_TYPE:-cron}"
PFCTX_RUN_ID="${PFCTX_RUN_ID:-$(date +%Y%m%d%H%M%S 2>/dev/null || echo 0).$$}"
export PFCTX_EVENT_TYPE PFCTX_RUN_ID

# Locate and source modules/lock.sh if queue lifecycle helpers are not yet loaded.
# Args: none. Returns: 0 on success, 1 if lock.sh cannot be found.
_qr_load_lock() {
    command -v pfctx_queue_scan_actionable >/dev/null 2>&1 && return 0
    if [ -n "${PFCTX_MODULES_DIR:-}" ] && [ -r "${PFCTX_MODULES_DIR}/lock.sh" ]; then
        # shellcheck source=/dev/null
        . "${PFCTX_MODULES_DIR}/lock.sh"
        return 0
    fi
    for _ql_cand in "$(dirname -- "$0")/lock.sh" \
        "/etc/context.d/modules/lock.sh" \
        "./etc/context.d/modules/lock.sh"; do
        if [ -r "$_ql_cand" ]; then
            # shellcheck source=/dev/null
            . "$_ql_cand"
            return 0
        fi
    done
    return 1
}

if ! _qr_load_lock; then
    _pfs_ver=$(cat "$(dirname -- "$0")/../VERSION" 2>/dev/null || true)
    _pfs_src=$(printf '%s' "${PFCTX_EVENT_TYPE:-cron}" | tr -cs 'A-Za-z0-9_.-' '_' | sed -e 's/^_//' -e 's/_$//')
    [ -n "$_pfs_src" ] || _pfs_src="cron"
    printf '%s [ERROR] [pfcontext:%s] [PID:%s] [RUN:%s] [SRC:%s] [queue-runner.sh] [RES:ERROR] [RC:1] Unable to load lock.sh\n' \
        "$(date '+%Y-%m-%d %H:%M:%S' 2>/dev/null || echo '1970-01-01 00:00:00')" \
        "${PFCTX_VERSION:-${_pfs_ver:-unknown}}" "$$" "${PFCTX_RUN_ID}" "$_pfs_src" >> "$LOG" 2>/dev/null || true
    exit 1
fi

PFCTX_VERSION=$(pfctx_read_version "$(dirname -- "$0")/..")
export PFCTX_VERSION

if pfctx_pkg_is_busy "$PFCTX_PKG_BUSY_FILE"; then
    exit 0
fi

# Verify that live PID $1 belongs to devd (or custom mock binary in tests) before sending SIGTERM.
# Args: $1 - numeric PID, $2 - configured devd binary path. Returns: 0 if verified, 1 otherwise.
_qr_pid_is_devd() {
    _qpd_p="$1"
    _qpd_bin="$2"
    _qpd_comm=$(ps -o comm= -p "$_qpd_p" 2>/dev/null | tr -d '[:space:]' || true)
    case "$_qpd_comm" in
        devd|'[devd]') return 0 ;;
    esac
    if [ "$_qpd_bin" != "/sbin/devd" ]; then
        _qpd_bname=$(basename -- "$_qpd_bin" 2>/dev/null || true)
        [ -n "$_qpd_bname" ] && [ "$_qpd_comm" = "$_qpd_bname" ] && return 0
        _qpd_args=$(ps -o args= -p "$_qpd_p" 2>/dev/null || true)
        case "$_qpd_args" in
            *mock_devd*|*"$_qpd_bin"*) return 0 ;;
        esac
    fi
    return 1
}

# Read a live, identity-verified devd PID (> 1) from a regular non-symlink pidfile.
# Args: $1 - pidfile path, $2 - devd binary path. Output: PID on stdout. Returns: 0/1.
_qr_alive_devd_pid() {
    _qad_f="$1"
    _qad_bin="$2"
    [ -f "$_qad_f" ] && [ ! -L "$_qad_f" ] || return 1
    _qad_pid=$(tr -d '[:space:]' < "$_qad_f" 2>/dev/null || true)
    case "$_qad_pid" in
        ''|*[!0-9]*) return 1 ;;
    esac
    [ "$_qad_pid" -gt 1 ] 2>/dev/null || return 1
    kill -0 "$_qad_pid" 2>/dev/null || return 1
    _qr_pid_is_devd "$_qad_pid" "$_qad_bin" || return 1
    printf '%s' "$_qad_pid"
    return 0
}

# Process a reaper-safe deferred devd reload marker created by pkg-post-install (D-21).
# Runs under PID-1-parented cron outside pkg(8)'s PROC_REAP_KILL tree so the restarted devd persists.
# Args: none. Returns: 0 on no-op/success, 1 on failure.
_qr_process_devd_reload() {
    [ -e "$PFCTX_DEVD_RELOAD_FILE" ] || [ -L "$PFCTX_DEVD_RELOAD_FILE" ] || return 0
    if [ -L "$PFCTX_DEVD_RELOAD_FILE" ] || [ ! -f "$PFCTX_DEVD_RELOAD_FILE" ]; then
        pfctx_log "WARN" "queue-runner.sh" "SKIPPED" 1 "Refusing invalid or symlink devd reload marker $PFCTX_DEVD_RELOAD_FILE"
        return 1
    fi
    _qdr_bid=$(pfctx_event_read_field "$PFCTX_DEVD_RELOAD_FILE" "boot_id")
    _qdr_cur_bid=$(pfctx_boot_id)
    if [ -n "$_qdr_bid" ] && [ "$_qdr_bid" != "$_qdr_cur_bid" ]; then
        rm -f "$PFCTX_DEVD_RELOAD_FILE" 2>/dev/null || true
        pfctx_log "INFO" "queue-runner.sh" "SKIPPED" 0 "Removed stale devd reload marker from previous boot (boot_id=${_qdr_bid})"
        return 0
    fi
    _qdr_att=$(pfctx_event_read_field "$PFCTX_DEVD_RELOAD_FILE" "attempts")
    case "$_qdr_att" in
        ''|*[!0-9]*) _qdr_att=0 ;;
    esac
    if [ "$_qdr_att" -ge 3 ]; then
        rm -f "$PFCTX_DEVD_RELOAD_FILE" 2>/dev/null || true
        pfctx_log "ERROR" "queue-runner.sh" "ERROR" 1 "Deferred devd reload exceeded max attempts (3); clearing marker $PFCTX_DEVD_RELOAD_FILE"
        return 1
    fi

    _qdr_bin="${PFCTX_DEVD_BIN:-/sbin/devd}"
    _qdr_pidf="${PFCTX_DEVD_PID:-/var/run/devd.pid}"
    if [ -n "${PFCTX_DEVD_CONF:-}" ]; then
        _qdr_conf="$PFCTX_DEVD_CONF"
    elif [ -r "/etc/pfSense-devd.conf" ]; then
        _qdr_conf="/etc/pfSense-devd.conf"
    else
        _qdr_conf="/etc/devd.conf"
    fi

    if [ ! -x "$_qdr_bin" ] || [ ! -r "$_qdr_conf" ]; then
        _qdr_next=$((_qdr_att + 1))
        pfctx_event_write_atomic "$(dirname -- "$PFCTX_DEVD_RELOAD_FILE")" "$PFCTX_DEVD_RELOAD_FILE" \
            "$(printf 'boot_id=%s\nreason=pkg_post_install\nold_pid=\nattempts=%s' "$_qdr_cur_bid" "$_qdr_next")" >/dev/null 2>&1 || true
        pfctx_log "ERROR" "queue-runner.sh" "ERROR" 1 "Deferred devd reload failed (attempt=${_qdr_next}/3): missing binary (${_qdr_bin}) or config (${_qdr_conf})"
        return 1
    fi

    _qdr_old=$(_qr_alive_devd_pid "$_qdr_pidf" "$_qdr_bin" || true)
    if [ -n "$_qdr_old" ]; then
        kill -TERM "$_qdr_old" 2>/dev/null || true
        _qdr_w=0
        while kill -0 "$_qdr_old" 2>/dev/null && [ "$_qdr_w" -lt 40 ]; do
            pfctx_sleep_short
            _qdr_w=$((_qdr_w + 1))
        done
        if kill -0 "$_qdr_old" 2>/dev/null; then
            pfctx_log "ERROR" "queue-runner.sh" "ERROR" 1 "Deferred devd reload failed: existing devd (pid=${_qdr_old}) did not stop"
            _qdr_next=$((_qdr_att + 1))
            pfctx_event_write_atomic "$(dirname -- "$PFCTX_DEVD_RELOAD_FILE")" "$PFCTX_DEVD_RELOAD_FILE" \
                "$(printf 'boot_id=%s\nreason=pkg_post_install\nold_pid=%s\nattempts=%s' "$_qdr_cur_bid" "$_qdr_old" "$_qdr_next")" >/dev/null 2>&1 || true
            return 1
        fi
    else
        # A stale/missing pidfile does not prove devd is absent. Discover exact
        # names and independently verify each PID before signalling it.
        if ! command -v pgrep >/dev/null 2>&1; then
            pfctx_log "ERROR" "queue-runner.sh" "ERROR" 1 "Cannot discover devd without a valid pidfile or pgrep; retaining reload marker"
            return 1
        fi
        _qdr_pgrep_rc=0
        _qdr_candidates=$(pgrep -x devd 2>/dev/null) || _qdr_pgrep_rc=$?
        if [ "$_qdr_pgrep_rc" -gt 1 ]; then
            pfctx_log "ERROR" "queue-runner.sh" "ERROR" 1 "devd discovery failed; retaining reload marker"
            return 1
        fi
        for _qdr_candidate in $_qdr_candidates; do
            case "$_qdr_candidate" in ''|*[!0-9]*|0|1) continue ;; esac
            kill -0 "$_qdr_candidate" 2>/dev/null || continue
            _qdr_comm=$(ps -o comm= -p "$_qdr_candidate" 2>/dev/null | tr -d '[:space:]')
            if [ -z "$_qdr_comm" ]; then
                pfctx_log "ERROR" "queue-runner.sh" "ERROR" 1 "Cannot verify discovered devd PID; retaining reload marker"
                return 1
            fi
            _qr_pid_is_devd "$_qdr_candidate" "$_qdr_bin" || continue
            _qdr_old="$_qdr_candidate"
            kill -TERM "$_qdr_candidate" 2>/dev/null || true
            _qdr_w=0
            while kill -0 "$_qdr_candidate" 2>/dev/null \
                && _qr_pid_is_devd "$_qdr_candidate" "$_qdr_bin" && [ "$_qdr_w" -lt 40 ]; do
                pfctx_sleep_short
                _qdr_w=$((_qdr_w + 1))
            done
            if kill -0 "$_qdr_candidate" 2>/dev/null && _qr_pid_is_devd "$_qdr_candidate" "$_qdr_bin"; then
                pfctx_log "ERROR" "queue-runner.sh" "ERROR" 1 "Discovered devd did not stop; retaining reload marker"
                return 1
            fi
        done
    fi

    # devd outlives this run and passes its environment to every rule action:
    # do not leak this run's identity into later ResizeZfs/ContextOnly logs (ND-03).
    (
        unset PFCTX_RUN_ID PFCTX_VERSION PFCTX_EVENT_TYPE
        exec "$_qdr_bin" -q -f "$_qdr_conf"
    ) </dev/null >/dev/null 2>&1 || true
    _qdr_pw=0
    while [ "$_qdr_pw" -lt 40 ]; do
        _qdr_new=$(_qr_alive_devd_pid "$_qdr_pidf" "$_qdr_bin" || true)
        if [ -n "$_qdr_new" ] && [ "$_qdr_new" != "$_qdr_old" ]; then
            rm -f "$PFCTX_DEVD_RELOAD_FILE" 2>/dev/null || true
            pfctx_log "INFO" "queue-runner.sh" "CHANGED" 0 "Completed reaper-safe deferred devd reload (old_pid=${_qdr_old:-none}, new_pid=${_qdr_new})"
            return 0
        fi
        pfctx_sleep_short
        _qdr_pw=$((_qdr_pw + 1))
    done

    _qdr_next=$((_qdr_att + 1))
    pfctx_event_write_atomic "$(dirname -- "$PFCTX_DEVD_RELOAD_FILE")" "$PFCTX_DEVD_RELOAD_FILE" \
        "$(printf 'boot_id=%s\nreason=pkg_post_install\nold_pid=%s\nattempts=%s' "$_qdr_cur_bid" "$_qdr_old" "$_qdr_next")" >/dev/null 2>&1 || true
    pfctx_log "ERROR" "queue-runner.sh" "ERROR" 1 "Deferred devd reload failed health verification (attempt=${_qdr_next}/3, pidfile=${_qdr_pidf})"
    return 1
}

_qr_devd_rc=0
_qr_process_devd_reload || _qr_devd_rc=1

# Fixed per-task run-lock wait (seconds) for the three one-time maintenance tasks: at most 3s each
# (<= 9s total per cron tick), independent of wall-clock jumps. Pattern matching avoids arithmetic
# overflow and leading-zero quirks.
case "${PFCTX_QR_MAINT_LOCK_WAIT:-}" in
    0|1|2|3) _qr_maint_wait="$PFCTX_QR_MAINT_LOCK_WAIT" ;;
    *) _qr_maint_wait=3 ;;
esac

# Acquire $PFCTX_RUN_LOCK for a one-time maintenance task within the fixed per-task wait limit
# so a concurrent pfctl_off cron tick does not starve it while keeping queue-runner well below one cron minute.
# Args: $1 - task label for log messages.
# Returns: 0 on acquired, 2 on busy/timeout (INFO logged), 3 on lock error (ERROR logged).
_qr_acquire_run_lock() {
    _qal_label="$1"
    _qal_rc=0
    pfctx_flock_acquire "$PFCTX_RUN_LOCK" "$_qr_maint_wait" 9 _qr_rl 0644 || _qal_rc=$?
    if [ "$_qal_rc" -eq 0 ]; then
        return 0
    elif [ "$_qal_rc" -eq 2 ]; then
        pfctx_log "INFO" "queue-runner.sh" "DEFERRED" 0 "${_qal_label}: run lock $PFCTX_RUN_LOCK busy; will retry on next tick"
        return 2
    fi
    pfctx_log "ERROR" "queue-runner.sh" "ERROR" "$_qal_rc" "${_qal_label}: failed acquiring run lock $PFCTX_RUN_LOCK (rc=${_qal_rc}); will retry on next tick"
    return 3
}

# One-time removal of the installer default LAN DHCP and DHCPv6 settings, requested by a fresh package
# installation. Runs outside the pkg(8) reaper, after boot and under the run lock; the
# request is kept until pfSense confirms the result. Args: none. Returns: 0, or 1 on failure.
_qr_dhcp_cleanup() {
    _qdc_pending="${PFCTX_DHCP_PENDING:-/etc/context.d/dhcp.cleanup.pending}"
    _qdc_done="${PFCTX_DHCP_DONE:-/etc/context.d/dhcp.cleanup.done}"
    [ -f "$_qdc_pending" ] && [ ! -L "$_qdc_pending" ] || return 0
    [ ! -e "${PFCTX_BOOTING_FILE:-/var/run/booting}" ] || return 0
    ! pfctx_pkg_is_busy "$PFCTX_PKG_BUSY_FILE" || return 0
    _qdc_lrc=0
    _qr_acquire_run_lock "One-time DHCP cleanup" || _qdc_lrc=$?
    [ "$_qdc_lrc" -eq 0 ] || { [ "$_qdc_lrc" -eq 2 ] && return 0 || return 1; }
    if [ ! -f "$_qdc_pending" ] || [ -L "$_qdc_pending" ] \
        || [ -e "${PFCTX_BOOTING_FILE:-/var/run/booting}" ] \
        || pfctx_pkg_is_busy "$PFCTX_PKG_BUSY_FILE"; then
        pfctx_flock_release 9 _qr_rl
        return 0
    fi
    _qdc_rc=0
    _qdc_out=$(pfSsh.php playback pfctxDhcpCleanup 9>&- 2>&1) || _qdc_rc=$?
    case "$_qdc_out" in
        *PFCTX_DHCP:cleaned*) _qdc_msg="removed the installer default LAN DHCP settings"; _qdc_res="CHANGED" ;;
        *PFCTX_DHCP:kept*) _qdc_msg="LAN DHCP settings are not the installer default; kept"; _qdc_res="UNCHANGED" ;;
        *) _qdc_msg="" ;;
    esac
    if [ -n "$_qdc_msg" ] && [ ! -L "$_qdc_done" ] && : > "$_qdc_done" && rm -f "$_qdc_pending"; then
        pfctx_log "INFO" "queue-runner.sh" "$_qdc_res" 0 "One-time DHCP cleanup: $_qdc_msg"
        pfctx_flock_release 9 _qr_rl
        return 0
    fi
    pfctx_log "ERROR" "queue-runner.sh" "ERROR" "$_qdc_rc" "One-time DHCP cleanup failed; it will be retried"
    pfctx_flock_release 9 _qr_rl
    return 1
}

_qr_dhcp_cleanup || _qr_devd_rc=1

# Replace the web GUI certificate remembered at installation, once, on a later boot: the
# hold marker written at installation lives in /var/run, which pfSense clears at boot.
# Args: none. Returns: 0, or 1 on failure (the request is kept and retried).
_qr_gui_cert() {
    _qgc_state="${PFCTX_CERT_STATE:-/etc/context.d/webgui.cert.installed}"
    [ -f "$_qgc_state" ] && [ ! -L "$_qgc_state" ] || return 0
    [ ! -e "${PFCTX_CERT_HOLD:-/var/run/pfcontext.cert.hold}" ] || return 0
    [ ! -e "${PFCTX_BOOTING_FILE:-/var/run/booting}" ] || return 0
    ! pfctx_pkg_is_busy "$PFCTX_PKG_BUSY_FILE" || return 0
    _qgc_lrc=0
    _qr_acquire_run_lock "Web GUI certificate" || _qgc_lrc=$?
    [ "$_qgc_lrc" -eq 0 ] || { [ "$_qgc_lrc" -eq 2 ] && return 0 || return 1; }
    if [ ! -f "$_qgc_state" ] || [ -L "$_qgc_state" ] \
        || [ -e "${PFCTX_CERT_HOLD:-/var/run/pfcontext.cert.hold}" ] \
        || [ -e "${PFCTX_BOOTING_FILE:-/var/run/booting}" ] \
        || pfctx_pkg_is_busy "$PFCTX_PKG_BUSY_FILE"; then
        pfctx_flock_release 9 _qr_rl
        return 0
    fi
    _qgc_sum=$(tr -cd '0-9a-f' < "$_qgc_state" 2>/dev/null || echo "")
    _qgc_rc=0
    _qgc_out=$(PFCTX_CERT_SHA256="$_qgc_sum" pfSsh.php playback pfctxGuiCert 9>&- 2>&1) || _qgc_rc=$?
    _qgc_lvl="INFO"
    case "$_qgc_out" in
        *PFCTX_CERT:replaced_old_in_use*) _qgc_lvl="WARN"; _qgc_res="CHANGED"; _qgc_msg="replaced; the old certificate is still used elsewhere and was kept" ;;
        *PFCTX_CERT:replaced*) _qgc_res="CHANGED"; _qgc_msg="replaced the certificate present at installation" ;;
        *PFCTX_CERT:kept*) _qgc_res="UNCHANGED"; _qgc_msg="the certificate differs from the installation one or is user-defined; kept" ;;
        *) _qgc_msg="" ;;
    esac
    if [ -n "$_qgc_msg" ] && rm -f "$_qgc_state"; then
        pfctx_log "$_qgc_lvl" "queue-runner.sh" "$_qgc_res" 0 "Web GUI certificate: $_qgc_msg"
        pfctx_flock_release 9 _qr_rl
        return 0
    fi
    pfctx_log "ERROR" "queue-runner.sh" "ERROR" "$_qgc_rc" "Web GUI certificate replacement failed; it will be retried"
    pfctx_flock_release 9 _qr_rl
    return 1
}

_qr_gui_cert || _qr_devd_rc=1

# Args: file. Output: its SHA-256 in hex, empty on failure.
_qr_file_sha256() {
    if command -v sha256 >/dev/null 2>&1; then
        sha256 -q < "$1" 2>/dev/null
    else
        sha256sum < "$1" 2>/dev/null | awk '{print $1}'
    fi
}

# Args: file. Output: modification time in epoch seconds (GNU stat, then FreeBSD stat).
_qr_file_mtime() {
    stat -c %Y "$1" 2>/dev/null || stat -f %m "$1" 2>/dev/null
}

# Replace the SSH host keys that came with the installation, once, on a later boot (same
# hold marker as the web GUI certificate). A key is replaced if its public part equals the
# one remembered at installation, or if no key of that type existed then and it predates
# the current boot (created afterwards on the image). Other keys are kept. All new keys
# are generated before any old one is overwritten. Args: none. Returns: 0, or 1 on failure.
_qr_ssh_keys() {
    _qsk_state="${PFCTX_SSHKEY_STATE:-/etc/context.d/sshkeys.installed}"
    [ -f "$_qsk_state" ] && [ ! -L "$_qsk_state" ] || return 0
    [ ! -e "${PFCTX_CERT_HOLD:-/var/run/pfcontext.cert.hold}" ] || return 0
    [ ! -e "${PFCTX_BOOTING_FILE:-/var/run/booting}" ] || return 0
    ! pfctx_pkg_is_busy "$PFCTX_PKG_BUSY_FILE" || return 0
    _qsk_dir="${PFCTX_SSH_DIR:-/etc/ssh}"
    _qsk_boot="${PFCTX_BOOT_EPOCH:-$(sysctl -n kern.boottime 2>/dev/null | sed -n 's/^{ sec = \([0-9][0-9]*\),.*/\1/p')}"
    case "$_qsk_boot" in
        ''|*[!0-9]*)
            pfctx_log "ERROR" "queue-runner.sh" "ERROR" 1 "SSH host keys: boot time is unknown; it will be retried"
            return 1 ;;
    esac
    _qsk_lrc=0
    _qr_acquire_run_lock "SSH host keys" || _qsk_lrc=$?
    [ "$_qsk_lrc" -eq 0 ] || { [ "$_qsk_lrc" -eq 2 ] && return 0 || return 1; }
    if [ ! -f "$_qsk_state" ] || [ -L "$_qsk_state" ] \
        || [ -e "${PFCTX_CERT_HOLD:-/var/run/pfcontext.cert.hold}" ] \
        || [ -e "${PFCTX_BOOTING_FILE:-/var/run/booting}" ] \
        || pfctx_pkg_is_busy "$PFCTX_PKG_BUSY_FILE"; then
        pfctx_flock_release 9 _qr_rl
        return 0
    fi
    # Leftovers of an interrupted run hold private keys.
    for _qsk_old in "$_qsk_dir"/.pfctx.*; do
        [ -d "$_qsk_old" ] && [ ! -L "$_qsk_old" ] || continue
        rm -f "$_qsk_old"/ssh_host_* 2>/dev/null
        rmdir "$_qsk_old" 2>/dev/null
    done
    _qsk_list=""
    for _qsk_t in rsa ecdsa ed25519; do
        _qsk_key="${_qsk_dir}/ssh_host_${_qsk_t}_key"
        [ -f "$_qsk_key" ] && [ ! -L "$_qsk_key" ] && [ -f "$_qsk_key.pub" ] && [ ! -L "$_qsk_key.pub" ] || continue
        _qsk_rec=$(awk -v t="$_qsk_t" '$1 == t {print $2; exit}' "$_qsk_state" 2>/dev/null)
        if [ -n "$_qsk_rec" ]; then
            [ "$(_qr_file_sha256 "$_qsk_key.pub")" = "$_qsk_rec" ] || continue
        else
            _qsk_mt=$(_qr_file_mtime "$_qsk_key.pub")
            case "$_qsk_mt" in ''|*[!0-9]*) continue ;; esac
            [ "$_qsk_mt" -lt "$_qsk_boot" ] || continue
        fi
        _qsk_list="${_qsk_list}${_qsk_list:+ }${_qsk_t}"
    done
    _qsk_rc=0
    _qsk_tmp=""
    if [ -n "$_qsk_list" ]; then
        _qsk_tmp=$(mktemp -d "${_qsk_dir}/.pfctx.XXXXXX" 2>/dev/null) || _qsk_rc=1
        for _qsk_t in $_qsk_list; do
            [ "$_qsk_rc" -eq 0 ] || break
            _qsk_bits=""
            [ "$_qsk_t" != "rsa" ] || _qsk_bits="-b 4096"
            # shellcheck disable=SC2086
            ssh-keygen -q -t "$_qsk_t" $_qsk_bits -N '' -f "${_qsk_tmp}/ssh_host_${_qsk_t}_key" </dev/null >/dev/null 2>&1 9>&- || _qsk_rc=$?
        done
        # The public part is moved last: until then a retry still recognizes the old key.
        for _qsk_t in $_qsk_list; do
            [ "$_qsk_rc" -eq 0 ] || break
            _qsk_f="ssh_host_${_qsk_t}_key"
            mv -f "${_qsk_tmp}/${_qsk_f}" "${_qsk_dir}/${_qsk_f}" \
                && mv -f "${_qsk_tmp}/${_qsk_f}.pub" "${_qsk_dir}/${_qsk_f}.pub" || _qsk_rc=1
        done
        if [ -n "$_qsk_tmp" ]; then
            rm -f "$_qsk_tmp"/ssh_host_* 2>/dev/null
            rmdir "$_qsk_tmp" 2>/dev/null
        fi
    fi
    if [ "$_qsk_rc" -eq 0 ] && rm -f "$_qsk_state"; then
        if [ -n "$_qsk_list" ]; then
            pfctx_log "INFO" "queue-runner.sh" "CHANGED" 0 "SSH host keys: replaced those present at installation ($_qsk_list)"
            # pfSense restarts the listener with the new keys; it does nothing if SSH is off.
            pfSctl -c 'service reload sshd' >/dev/null 2>&1 9>&- \
                || pfctx_log "WARN" "queue-runner.sh" "PARTIAL" 1 "SSH host keys replaced, but Secure Shell was not restarted; restart it or reboot"
        else
            pfctx_log "INFO" "queue-runner.sh" "UNCHANGED" 0 "SSH host keys: none to replace; kept"
        fi
        pfctx_flock_release 9 _qr_rl
        return 0
    fi
    pfctx_log "ERROR" "queue-runner.sh" "ERROR" "$_qsk_rc" "SSH host key replacement failed; it will be retried"
    pfctx_flock_release 9 _qr_rl
    return 1
}

_qr_ssh_keys || _qr_devd_rc=1

if [ -L "$PFCTX_EVENT_DIR" ]; then
    pfctx_log "ERROR" "queue-runner.sh" "ERROR" 1 "Refusing symlink event queue dir $PFCTX_EVENT_DIR"
    exit 1
fi

# An apply intent left by SIGKILL can be the only recovery evidence. Do not
# bypass an existing retry/backoff or a permanent failure on every cron tick.
# With PF_CONTEXT=NO on the context disk ContextOnly keeps the intent and applies
# nothing, so a wakeup every minute would only repeat its log lines; the next enabled
# run (new CD-ROM, manual run) takes the intent over.
# PF_CONTEXT is read (context.sh is run) at most once per tick: the result is kept in _qr_ctx_pol,
# so the function must run in this shell, not in a command substitution.
# Args: none. Output: _qr_apr = apply_pending if a wakeup is needed, else empty; return 0/1.
_qr_ctx_pol=""
_qr_apply_pending_reason() {
    _qr_apr=""
    [ -f "$PFCTX_APPLY_PENDING_FILE" ] && [ ! -L "$PFCTX_APPLY_PENDING_FILE" ] || return 1
    _qap_run=$(pfctx_event_read_field "$PFCTX_APPLY_PENDING_FILE" run_id)
    for _qap_f in "$PFCTX_EVENT_DIR"/retry.* "$PFCTX_EVENT_DIR"/failed.*; do
        [ -f "$_qap_f" ] || continue
        _qap_other_run=$(pfctx_event_read_field "$_qap_f" run_id)
        _qap_origin=$(pfctx_event_read_field "$_qap_f" apply_run_id)
        if [ -n "$_qap_run" ] && { [ "$_qap_run" = "$_qap_other_run" ] || [ "$_qap_run" = "$_qap_origin" ]; }; then
            return 1
        fi
    done
    if [ -z "$_qr_ctx_pol" ]; then
        pfctx_ctx_policy iso "${PFCTX_CONTEXT_DEV:-/dev/cd0}" || true
        unset PFCTX_CTX_TEXT
        _qr_ctx_pol="$PFCTX_CTX_POLICY"
    fi
    [ "$_qr_ctx_pol" != "disabled" ] || return 1
    _qr_apr="apply_pending"
}

# Fast path: do not create a queue directory unless an apply intent needs recovery.
if [ ! -e "$PFCTX_EVENT_DIR" ]; then
    if _qr_apply_pending_reason; then
        pfctx_event_dir_prepare "$PFCTX_EVENT_DIR" || exit 1
    else
        exit "$_qr_devd_rc"
    fi
fi
if [ ! -d "$PFCTX_EVENT_DIR" ]; then
    pfctx_log "ERROR" "queue-runner.sh" "ERROR" 1 "Invalid non-directory event queue path $PFCTX_EVENT_DIR"
    exit 1
fi

_qr_now=$(pfctx_now_epoch)
_qr_rz_reason=$(pfctx_queue_scan_actionable "$PFCTX_EVENT_DIR" "$_qr_now" "" "resize." || true)
_qr_ctx_reason=$(pfctx_queue_scan_actionable "$PFCTX_EVENT_DIR" "$_qr_now" || true)
[ -n "$_qr_ctx_reason" ] || { _qr_apply_pending_reason || true; _qr_ctx_reason="$_qr_apr"; }
if pfctx_apply_pending_delayed "$PFCTX_APPLY_PENDING_FILE" "$PFCTX_EVENT_DIR" "$_qr_now"; then
    _qr_ctx_reason=""
fi
if [ -z "$_qr_rz_reason" ] && [ -z "$_qr_ctx_reason" ]; then
    exit "$_qr_devd_rc"
fi

# Release held resize/run locks (fd 6 / fd 9) and exit cleanly on SIGINT/SIGTERM.
# Args: $1 - signal name. Side effects: releases fd 6 and fd 9, clears traps, logs WARN, exits 130/143.
# shellcheck disable=SC2329 # Called by the INT/TERM traps.
_qr_on_signal() {
    _qos_sig="${1:-TERM}"
    _qos_rc=143
    [ "$_qos_sig" = "INT" ] && _qos_rc=130
    pfctx_log "WARN" "queue-runner.sh" "SKIPPED" "$_qos_rc" "Interrupted by signal ${_qos_sig}; releasing lock(s) and exiting"
    pfctx_flock_release 6 _qr_rzl
    pfctx_flock_release 9 _qr_rl
    trap - EXIT INT TERM
    exit "$_qos_rc"
}

_qr_rzl_dir=""
_qr_rzl_pid=""
_qr_rl_dir=""
_qr_rl_pid=""
_qr_rz_rc=0
_qr_ctx_rc=0

# Step 1: Process deferred/orphaned/retry ResizeZfs queue strictly BEFORE ContextOnly.
if [ -n "$_qr_rz_reason" ]; then
    _qr_lrc=0
    trap 'pfctx_flock_release 6 _qr_rzl; pfctx_flock_release 9 _qr_rl' EXIT
    trap '_qr_on_signal INT' INT
    trap '_qr_on_signal TERM' TERM
    pfctx_flock_acquire "$PFCTX_RESIZE_LOCK" 0 6 _qr_rzl 0644 || _qr_lrc=$?
    if [ "$_qr_lrc" -eq 2 ]; then
        trap - EXIT INT TERM
        pfctx_log "INFO" "queue-runner.sh" "DEFERRED" 75 "Active ResizeZfs holds $PFCTX_RESIZE_LOCK; deferring queue tick to preserve ResizeZfs -> ContextOnly order"
        exit 0
    elif [ "$_qr_lrc" -ne 0 ]; then
        trap - EXIT INT TERM
        pfctx_log "ERROR" "queue-runner.sh" "ERROR" "$_qr_lrc" "Unable to probe resize lock $PFCTX_RESIZE_LOCK (rc=$_qr_lrc)"
        _qr_rz_rc=1
    else
        if pfctx_pkg_is_busy "$PFCTX_PKG_BUSY_FILE"; then
            pfctx_flock_release 6 _qr_rzl
            trap - EXIT INT TERM
            exit 0
        fi
        _qr_now=$(pfctx_now_epoch)
        _qr_rz_reason2=$(pfctx_queue_scan_actionable "$PFCTX_EVENT_DIR" "$_qr_now" "" "resize." || true)
        pfctx_flock_release 6 _qr_rzl
        trap - EXIT INT TERM

        if [ -n "$_qr_rz_reason2" ]; then
            if [ "$_qr_rz_reason2" = "inflight_orphan" ]; then
                pfctx_log "INFO" "queue-runner.sh" "RECOVERED" 0 "Recovering orphaned resize inflight state with free lock $PFCTX_RESIZE_LOCK; launching ResizeZfs"
            else
                pfctx_log "INFO" "queue-runner.sh" "OK" 0 "Actionable resize queue items (${_qr_rz_reason2}) detected; launching ResizeZfs"
            fi
            if [ -x "$PFCTX_RESIZE_BIN" ]; then
                PFCTX_EVENT_TYPE="queue_runner" PFCTX_NO_ENQUEUE_ON_BUSY="1" "$PFCTX_RESIZE_BIN" 6>&- 7>&- 8>&- 9>&- || _qr_rz_rc=$?
                if [ "$_qr_rz_rc" -eq 75 ]; then
                    pfctx_log "INFO" "queue-runner.sh" "DEFERRED" 75 "Concurrent ResizeZfs or pkg transaction acquired lock during handoff (rc=75); deferring ContextOnly to preserve order"
                    exit 0
                elif [ "$_qr_rz_rc" -ne 0 ]; then
                    pfctx_log "WARN" "queue-runner.sh" "PARTIAL" "$_qr_rz_rc" "ResizeZfs exited with rc=${_qr_rz_rc}; continuing with ContextOnly queue check"
                fi
            else
                _qr_rz_rc=1
                pfctx_log "ERROR" "queue-runner.sh" "ERROR" 1 "ResizeZfs binary not executable ($PFCTX_RESIZE_BIN); continuing with ContextOnly queue check"
            fi
        fi
    fi
fi

# Step 2: Re-scan and process ContextOnly queue after ResizeZfs.
_qr_now=$(pfctx_now_epoch)
_qr_ctx_reason=$(pfctx_queue_scan_actionable "$PFCTX_EVENT_DIR" "$_qr_now" || true)
[ -n "$_qr_ctx_reason" ] || { _qr_apply_pending_reason || true; _qr_ctx_reason="$_qr_apr"; }
if pfctx_apply_pending_delayed "$PFCTX_APPLY_PENDING_FILE" "$PFCTX_EVENT_DIR" "$_qr_now"; then
    _qr_ctx_reason=""
fi
if [ -z "$_qr_ctx_reason" ]; then
    exit "$_qr_rz_rc"
fi

if pfctx_pkg_is_busy "$PFCTX_PKG_BUSY_FILE"; then
    exit "$_qr_rz_rc"
fi

# Non-blocking run-lock check: if an active ContextOnly holds the lock, exit without creating events.
_qr_lrc=0
trap 'pfctx_flock_release 6 _qr_rzl; pfctx_flock_release 9 _qr_rl' EXIT
trap '_qr_on_signal INT' INT
trap '_qr_on_signal TERM' TERM
pfctx_flock_acquire "$PFCTX_RUN_LOCK" 0 9 _qr_rl 0644 || _qr_lrc=$?
if [ "$_qr_lrc" -eq 2 ]; then
    trap - EXIT INT TERM
    exit "$_qr_rz_rc"
elif [ "$_qr_lrc" -ne 0 ]; then
    trap - EXIT INT TERM
    pfctx_log "ERROR" "queue-runner.sh" "ERROR" "$_qr_lrc" "Unable to probe run lock $PFCTX_RUN_LOCK (rc=$_qr_lrc)"
    exit 1
fi
if pfctx_pkg_is_busy "$PFCTX_PKG_BUSY_FILE"; then
    pfctx_flock_release 9 _qr_rl
    trap - EXIT INT TERM
    exit "$_qr_rz_rc"
fi
_qr_now=$(pfctx_now_epoch)
_qr_reason2=$(pfctx_queue_scan_actionable "$PFCTX_EVENT_DIR" "$_qr_now" || true)
[ -n "$_qr_reason2" ] || { _qr_apply_pending_reason || true; _qr_reason2="$_qr_apr"; }
if [ -z "$_qr_reason2" ]; then
    pfctx_flock_release 9 _qr_rl
    trap - EXIT INT TERM
    exit "$_qr_rz_rc"
fi

if [ "$_qr_reason2" = "inflight_orphan" ]; then
    pfctx_log "INFO" "queue-runner.sh" "RECOVERED" 0 "Recovering orphaned inflight event(s) with free run lock $PFCTX_RUN_LOCK; launching ContextOnly"
else
    pfctx_log "INFO" "queue-runner.sh" "OK" 0 "Actionable queue items (${_qr_reason2}) detected; launching ContextOnly"
fi

pfctx_flock_release 9 _qr_rl
trap - EXIT INT TERM

PFCTX_EVENT_TYPE="queue_runner" PFCTX_NO_ENQUEUE_ON_BUSY="1" "$PFCTX_CONTEXT_BIN" 6>&- 7>&- 8>&- 9>&- || _qr_ctx_rc=$?
if [ "$_qr_ctx_rc" -eq 75 ]; then
    pfctx_log "INFO" "queue-runner.sh" "DEFERRED" 75 "Concurrent ContextOnly acquired run lock during handoff (rc=75); exiting cleanly"
    [ "$_qr_rz_rc" -ne 0 ] && exit "$_qr_rz_rc"
    exit "$_qr_devd_rc"
fi
[ "$_qr_ctx_rc" -ne 0 ] && exit "$_qr_ctx_rc"
[ "$_qr_rz_rc" -ne 0 ] && exit "$_qr_rz_rc"
exit "$_qr_devd_rc"
