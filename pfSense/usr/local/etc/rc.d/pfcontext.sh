#!/bin/sh
# PROVIDE: pfcontext
# REQUIRE: NETWORKING
# KEYWORD: nojail
# =============================================================================
# Service: /usr/local/etc/rc.d/pfcontext.sh
# Purpose: Native pfSense/FreeBSD rc.d boot service replacing the legacy
#   /etc/rc.initial uptime hack and cron @reboot 180s delay. Runs ResizeZfs
#   and ContextOnly strictly in order once per OS boot inside a short-lived
#   detached one-shot worker so pfSense boot is never blocked and no extra
#   persistent daemon is left running.
# Inputs:
#   $1 - rc.d action (start|onestart|faststart|forcestart|stop|onestop|
#        faststop|forcestop|restart|onerestart|fastrestart|forcerestart|
#        status|onestatus|faststatus|forcestatus; empty -> start)
#   Env overrides: PFCTX_BOOT_LOCK, PFCTX_BOOT_STATE, PFCTX_BOOT_LOCK_TIMEOUT,
#     PFCTX_RESIZE_BIN, PFCTX_CONTEXT_BIN, PFCTX_EVENT_DIR, PFCTX_MODULES_DIR,
#     PFCTX_VAR_ETC_DIR, PFCTX_NEWSYSLOG_SRC,
#     PFCTX_LOG, PFCTX_BOOT_ID, PFCTX_MAX_RETRIES, PFCTX_RETRY_BASE_DELAY,
#     PFCTX_RETRY_MAX_DELAY, PFCTX_VERSION.
# Outputs / Exit codes:
#   start/stop/restart:
#     0 - dispatched once for this boot or already executed for current boot
#     >0 - security error (symlink state/lock) or boot lock acquisition failure
#   status:
#     0 - STARTED, COMPLETED, PARTIAL, or DEFERRED in current boot
#     1 - FAILED in current boot or symlink state file
#     3 - not started in current boot
#   unknown action:
#     2 - usage error
# Dependencies:
#   etc/context.d/modules/lock.sh (pfctx_flock_acquire, pfctx_flock_release,
#   pfctx_event_write_atomic, pfctx_event_read_field, pfctx_event_transition_retry,
#   pfctx_now_epoch, pfctx_read_version, pfctx_boot_id),
#   etc/context.d/modules/ResizeZfs, etc/context.d/ContextOnly.
# Modified system files:
#   $PFCTX_BOOT_LOCK (/var/run/pfcontext.boot.lock),
#   $PFCTX_BOOT_STATE (/var/run/pfcontext.boot.state),
#   $PFCTX_VAR_ETC_DIR/newsyslog.conf.d/pfcontext.conf,
#   $LOG (/var/log/context.log), and $PFCTX_EVENT_DIR (bounded retry on crash).
# Side effects:
#   Releases fd 7 BEFORE spawning the one-shot background worker so the child
#   never inherits the lock FIFO descriptor. Worker runs ResizeZfs then
#   ContextOnly (PFCTX_EVENT_TYPE=boot) and exits cleanly.
# FreeBSD / pfSense specifics:
#   pfSense /etc/rc.bootup (start_packages) executes executable
#   /usr/local/etc/rc.d/*.sh scripts with "start" automatically without
#   requiring pfcontext_enable="YES" in /etc/rc.conf.
# =============================================================================

PATH=/sbin:/bin:/usr/sbin:/usr/bin:/usr/local/sbin:/usr/local/bin:/root/bin
LOG="${PFCTX_LOG:-/var/log/context.log}"
PFCTX_EVENT_TYPE="${PFCTX_EVENT_TYPE:-rc.d}"
PFCTX_RUN_ID="${PFCTX_RUN_ID:-$(date +%Y%m%d%H%M%S 2>/dev/null || echo 0).$$}"
PFCTX_BOOT_LOCK="${PFCTX_BOOT_LOCK:-/var/run/pfcontext.boot.lock}"
PFCTX_BOOT_STATE="${PFCTX_BOOT_STATE:-/var/run/pfcontext.boot.state}"
PFCTX_BOOT_LOCK_TIMEOUT="${PFCTX_BOOT_LOCK_TIMEOUT:-5}"
case "$PFCTX_BOOT_LOCK_TIMEOUT" in
    ''|*[!0-9]*) PFCTX_BOOT_LOCK_TIMEOUT=5 ;;
esac
PFCTX_RESIZE_BIN="${PFCTX_RESIZE_BIN:-/etc/context.d/modules/ResizeZfs}"
PFCTX_CONTEXT_BIN="${PFCTX_CONTEXT_BIN:-/etc/context.d/ContextOnly}"
PFCTX_EVENT_DIR="${PFCTX_EVENT_DIR:-/var/run/pfcontext.events}"
PFCTX_VAR_ETC_DIR="${PFCTX_VAR_ETC_DIR:-/var/etc}"
PFCTX_NEWSYSLOG_SRC="${PFCTX_NEWSYSLOG_SRC:-/usr/local/etc/newsyslog.conf.d/pfcontext.conf}"
PFCTX_MAX_RETRIES="${PFCTX_MAX_RETRIES:-5}"
case "$PFCTX_MAX_RETRIES" in
    ''|*[!0-9]*) PFCTX_MAX_RETRIES=5 ;;
esac
[ "$PFCTX_MAX_RETRIES" -ge 1 ] || PFCTX_MAX_RETRIES=1
PFCTX_RETRY_BASE_DELAY="${PFCTX_RETRY_BASE_DELAY:-60}"
case "$PFCTX_RETRY_BASE_DELAY" in
    ''|*[!0-9]*) PFCTX_RETRY_BASE_DELAY=60 ;;
esac
PFCTX_RETRY_MAX_DELAY="${PFCTX_RETRY_MAX_DELAY:-300}"
case "$PFCTX_RETRY_MAX_DELAY" in
    ''|*[!0-9]*) PFCTX_RETRY_MAX_DELAY=300 ;;
esac

# Locate and source shared lock/boot/event helpers from modules/lock.sh.
# Args: none. Returns: 0 on success, 1 if lock.sh cannot be found.
_svc_load_lock() {
    command -v pfctx_flock_acquire >/dev/null 2>&1 && return 0
    if [ -n "${PFCTX_MODULES_DIR:-}" ] && [ -r "${PFCTX_MODULES_DIR}/lock.sh" ]; then
        # shellcheck source=/dev/null
        . "${PFCTX_MODULES_DIR}/lock.sh"
        return 0
    fi
    for _sl_cand in "/etc/context.d/modules/lock.sh" "./etc/context.d/modules/lock.sh"; do
        if [ -r "$_sl_cand" ]; then
            # shellcheck source=/dev/null
            . "$_sl_cand"
            return 0
        fi
    done
    return 1
}

if ! _svc_load_lock; then
    _pfs_ver=$(cat /etc/context.d/VERSION 2>/dev/null || true)
    _pfs_src=$(printf '%s' "${PFCTX_EVENT_TYPE:-rc.d}" | tr -cs 'A-Za-z0-9_.-' '_' | sed -e 's/^_//' -e 's/_$//')
    [ -n "$_pfs_src" ] || _pfs_src="rc.d"
    printf '%s [ERROR] [pfcontext:%s] [PID:%s] [RUN:%s] [SRC:%s] [rc.d/pfcontext.sh] [RES:ERROR] [RC:1] Unable to load lock.sh\n' \
        "$(date '+%Y-%m-%d %H:%M:%S' 2>/dev/null || echo '1970-01-01 00:00:00')" \
        "${PFCTX_VERSION:-${_pfs_ver:-unknown}}" "$$" "${PFCTX_RUN_ID}" "$_pfs_src" >> "$LOG" 2>/dev/null || true
    exit 1
fi

PFCTX_VERSION=$(pfctx_read_version "${PFCTX_MODULES_DIR:+${PFCTX_MODULES_DIR}/..}")
export PFCTX_VERSION PFCTX_EVENT_TYPE PFCTX_RUN_ID

# Signal handler for INT/TERM while holding PFCTX_BOOT_LOCK (fd 7) and/or worker lock (fd 5).
# Args: $1 - signal name. Side effects: releases fd 7 and fd 5, clears traps, exits 130/143.
# shellcheck disable=SC2329 # Called by the INT/TERM traps.
_svc_on_signal() {
    _sos_sig="${1:-TERM}"
    _sos_rc=143
    [ "$_sos_sig" = "INT" ] && _sos_rc=130
    pfctx_log "WARN" "rc.d/pfcontext.sh" "SKIPPED" "$_sos_rc" "Interrupted by signal ${_sos_sig}; releasing boot lock"
    pfctx_flock_release 7 _svc_bl
    pfctx_flock_release 5 _sw_wl
    trap - EXIT INT TERM
    exit "$_sos_rc"
}

# Validate that the boot state path and its parent directory are safe (no symlinks or directories).
# Args: none. Returns: 0 if safe, 1 on invalid/symlink path or missing parent dir.
_svc_validate_state_path() {
    [ -n "$PFCTX_BOOT_STATE" ] || return 1
    [ ! -L "$PFCTX_BOOT_STATE" ] || return 1
    [ ! -d "$PFCTX_BOOT_STATE" ] || return 1
    _svp_dir=$(dirname -- "$PFCTX_BOOT_STATE")
    [ -d "$_svp_dir" ] && [ ! -L "$_svp_dir" ]
}

# Persist boot state payload to $PFCTX_BOOT_STATE atomically via lock.sh helper.
# Args: $1 - state, $2 - boot_id, $3 - worker_pid, $4 - resize_rc, $5 - context_rc, $6 - detail.
# Returns: 0 on success, 1 on failure. Side effects: atomically replaces $PFCTX_BOOT_STATE.
_svc_write_state() {
    _sws_dir=$(dirname -- "$PFCTX_BOOT_STATE")
    _sws_now=$(pfctx_now_epoch)
    _sws_body=$(printf 'state=%s\nboot_id=%s\nworker_pid=%s\nresize_rc=%s\ncontext_rc=%s\ndetail=%s\nupdated_at=%s' \
        "$1" "$2" "$3" "$4" "$5" "$6" "$_sws_now")
    pfctx_event_write_atomic "$_sws_dir" "$PFCTX_BOOT_STATE" "$_sws_body"
}

# Check whether $PFCTX_EVENT_DIR already contains any queued/inflight/retry/failed marker.
# Args: none. Returns: 0 if any marker exists, 1 otherwise.
_svc_queue_has_any_marker() {
    [ -d "$PFCTX_EVENT_DIR" ] && [ ! -L "$PFCTX_EVENT_DIR" ] || return 1
    for _sqm_f in "$PFCTX_EVENT_DIR"/ev.* "$PFCTX_EVENT_DIR"/inflight.* "$PFCTX_EVENT_DIR"/retry.* "$PFCTX_EVENT_DIR"/failed.*; do
        [ -f "$_sqm_f" ] && return 0
    done
    return 1
}

# Ensure /var/etc/newsyslog.conf.d/pfcontext.conf matches the packaged template on boot
# (survives pfSense RAM-disk /var wipes and system_log_rotation_setup()).
# Args: none. Returns: 0 (logs WARN on invalid/symlink target without aborting boot).
_svc_sync_newsyslog() {
    [ -f "$PFCTX_NEWSYSLOG_SRC" ] && [ ! -L "$PFCTX_NEWSYSLOG_SRC" ] && [ -r "$PFCTX_NEWSYSLOG_SRC" ] || return 0
    if [ -L "$PFCTX_VAR_ETC_DIR" ]; then
        pfctx_log "WARN" "rc.d/pfcontext.sh" "SKIPPED" 1 "Refusing symlink PFCTX_VAR_ETC_DIR=$PFCTX_VAR_ETC_DIR for newsyslog sync"
        return 0
    fi
    [ -d "$PFCTX_VAR_ETC_DIR" ] || return 0
    _ssn_dir="${PFCTX_VAR_ETC_DIR}/newsyslog.conf.d"
    if [ -L "$_ssn_dir" ] || { [ -e "$_ssn_dir" ] && [ ! -d "$_ssn_dir" ]; }; then
        pfctx_log "WARN" "rc.d/pfcontext.sh" "SKIPPED" 1 "Refusing invalid newsyslog directory $_ssn_dir"
        return 0
    fi
    if [ ! -d "$_ssn_dir" ]; then
        # shellcheck disable=SC2015 # Either directory creation or chmod can fail.
        mkdir -p "$_ssn_dir" 2>/dev/null && chmod 0755 "$_ssn_dir" 2>/dev/null || {
            pfctx_log "WARN" "rc.d/pfcontext.sh" "ERROR" 1 "Failed creating $_ssn_dir for newsyslog sync"
            return 0
        }
    fi
    _ssn_dst="${_ssn_dir}/pfcontext.conf"
    if [ -L "$_ssn_dst" ] || [ -d "$_ssn_dst" ]; then
        pfctx_log "WARN" "rc.d/pfcontext.sh" "SKIPPED" 1 "Refusing symlink or directory $_ssn_dst"
        return 0
    fi
    if [ -f "$_ssn_dst" ] && cmp -s "$PFCTX_NEWSYSLOG_SRC" "$_ssn_dst" 2>/dev/null; then
        return 0
    fi
    _ssn_tmp=$(umask 022 && mktemp "${_ssn_dir}/.pfcontext.conf.XXXXXX" 2>/dev/null || printf '%s' "${_ssn_dst}.tmp.$$")
    if [ ! -L "$_ssn_tmp" ] && cp "$PFCTX_NEWSYSLOG_SRC" "$_ssn_tmp" 2>/dev/null && chmod 0644 "$_ssn_tmp" 2>/dev/null && mv -f "$_ssn_tmp" "$_ssn_dst" 2>/dev/null; then
        pfctx_log "INFO" "rc.d/pfcontext.sh" "CHANGED" 0 "Synchronized newsyslog rule $_ssn_dst"
    else
        [ -L "$_ssn_tmp" ] || rm -f "$_ssn_tmp" 2>/dev/null || true
        pfctx_log "WARN" "rc.d/pfcontext.sh" "ERROR" 1 "Failed synchronizing newsyslog rule $_ssn_dst"
    fi
    return 0
}

# Check whether a boot worker is currently alive via non-blocking worker lock probe (fd 5) or live PID (D-03).
# Args: $1 - recorded worker_pid from PFCTX_BOOT_STATE. Returns: 0 if live, 1 if stale/dead.
_svc_worker_is_live() {
    _swl_target_pid="${1:-0}"
    _swl_wlock="${PFCTX_BOOT_LOCK}.worker"
    if [ ! -L "$_swl_wlock" ]; then
        _swl_rc=0
        _swl_lk_dir=""
        _swl_lk_pid=""
        pfctx_flock_acquire "$_swl_wlock" 0 5 _swl_lk 0644 || _swl_rc=$?
        if [ "$_swl_rc" -eq 2 ]; then
            return 0
        elif [ "$_swl_rc" -eq 0 ]; then
            pfctx_flock_release 5 _swl_lk
        fi
    fi
    case "$_swl_target_pid" in
        ''|*[!0-9]*) return 1 ;;
    esac
    [ "$_swl_target_pid" -gt 1 ] 2>/dev/null && kill -0 "$_swl_target_pid" 2>/dev/null
}

# One-shot background boot worker: runs ResizeZfs then ContextOnly strictly in order and exits.
# Holds ${PFCTX_BOOT_LOCK}.worker (fd 5) for its lifetime to prevent double-launch and detect stale state (D-03).
# Closes inherited lock descriptors (6/7/8/9) and ignores SIGHUP so rc.bootup returns without waiting.
# Args: $1 - boot_id recorded at dispatch time. Returns: 0 on completion, >0 on internal error.
_svc_run_worker() {
    _w_boot_id="$1"
    trap '' HUP
    exec 5>&- 6>&- 7>&- 8>&- 9>&-
    PFCTX_EVENT_TYPE="boot"
    PFCTX_RUN_ID="$(date +%Y%m%d%H%M%S 2>/dev/null || echo 0).$$"
    export PFCTX_EVENT_TYPE PFCTX_RUN_ID

    _sw_wlock="${PFCTX_BOOT_LOCK}.worker"
    _sw_wl_dir=""
    _sw_wl_pid=""
    _sw_wl_rc=0
    if [ ! -L "$_sw_wlock" ]; then
        pfctx_flock_acquire "$_sw_wlock" 0 5 _sw_wl 0644 || _sw_wl_rc=$?
        if [ "$_sw_wl_rc" -eq 2 ]; then
            pfctx_log "INFO" "rc.d/pfcontext.sh" "SKIPPED" 0 "Another live boot worker already holds $_sw_wlock; exiting duplicate worker"
            return 0
        fi
    fi
    trap 'pfctx_flock_release 5 _sw_wl' EXIT

    # Transition boot state to RUNNING with actual worker PID under PFCTX_BOOT_LOCK (D-03).
    _svc_bl_dir=""
    _svc_bl_pid=""
    if _svc_validate_state_path; then
        trap 'pfctx_flock_release 7 _svc_bl; pfctx_flock_release 5 _sw_wl' EXIT
        if pfctx_flock_acquire "$PFCTX_BOOT_LOCK" "$PFCTX_BOOT_LOCK_TIMEOUT" 7 _svc_bl 0644; then
            _w_init_bid=""
            if [ -f "$PFCTX_BOOT_STATE" ] && [ ! -L "$PFCTX_BOOT_STATE" ]; then
                _w_init_bid=$(pfctx_event_read_field "$PFCTX_BOOT_STATE" "boot_id")
            fi
            if [ -z "$_w_init_bid" ] || [ "$_w_init_bid" = "$_w_boot_id" ]; then
                _svc_write_state "RUNNING" "$_w_boot_id" "$$" "pending" "pending" "running" || true
            fi
            pfctx_flock_release 7 _svc_bl
        fi
        trap 'pfctx_flock_release 5 _sw_wl' EXIT
    fi

    pfctx_log "INFO" "rc.d/pfcontext.sh" "OK" 0 "Boot worker started (boot_id=${_w_boot_id})"
    _svc_sync_newsyslog

    _w_resize_rc=0
    if [ -x "$PFCTX_RESIZE_BIN" ]; then
        PFCTX_EVENT_TYPE="boot" "$PFCTX_RESIZE_BIN" 5>&- 6>&- 7>&- 8>&- 9>&- || _w_resize_rc=$?
        if [ "$_w_resize_rc" -eq 75 ]; then
            if ! pfctx_queue_scan_actionable "$PFCTX_EVENT_DIR" "$(pfctx_now_epoch)" "" "resize." >/dev/null 2>&1; then
                pfctx_resize_enqueue_event "$PFCTX_EVENT_DIR" "boot" "$$" "boot_deferred" >/dev/null 2>&1 || true
            fi
            pfctx_log "WARN" "rc.d/pfcontext.sh" "DEFERRED" 75 "ResizeZfs deferred (rc=75); queued for automatic recovery and continuing with ContextOnly"
        elif [ "$_w_resize_rc" -ne 0 ]; then
            pfctx_log "WARN" "rc.d/pfcontext.sh" "PARTIAL" "$_w_resize_rc" "ResizeZfs exited with rc=${_w_resize_rc}; continuing with ContextOnly"
        fi
    else
        pfctx_log "WARN" "rc.d/pfcontext.sh" "SKIPPED" 0 "ResizeZfs binary not executable ($PFCTX_RESIZE_BIN); skipping"
    fi

    _w_ctx_rc=0
    if [ -x "$PFCTX_CONTEXT_BIN" ]; then
        PFCTX_EVENT_TYPE="boot" PFCTX_NO_ENQUEUE_ON_BUSY="0" "$PFCTX_CONTEXT_BIN" 5>&- 6>&- 7>&- 8>&- 9>&- || _w_ctx_rc=$?
    else
        _w_ctx_rc=127
        pfctx_log "ERROR" "rc.d/pfcontext.sh" "ERROR" 127 "ContextOnly binary not executable ($PFCTX_CONTEXT_BIN)"
    fi

    if [ "$_w_ctx_rc" -eq 0 ] && [ "$_w_resize_rc" -eq 0 ]; then
        _w_state="COMPLETED"
        _w_detail="ok"
        _w_res="OK"
    elif [ "$_w_ctx_rc" -eq 0 ] && [ "$_w_resize_rc" -eq 75 ]; then
        _w_state="DEFERRED"
        _w_detail="resize_deferred_context_ok"
        _w_res="DEFERRED"
    elif [ "$_w_ctx_rc" -eq 0 ]; then
        _w_state="PARTIAL"
        _w_detail="resize_failed_context_ok"
        _w_res="PARTIAL"
    elif [ "$_w_ctx_rc" -eq 75 ]; then
        _w_state="DEFERRED"
        _w_res="DEFERRED"
        if [ "$_w_resize_rc" -eq 75 ]; then
            _w_detail="deferred_to_pkg_or_resize_and_run"
        else
            _w_detail="deferred_to_active_run"
        fi
    else
        _w_state="FAILED"
        _w_detail="context_rc_${_w_ctx_rc}"
        _w_res="ERROR"
        # If ContextOnly failed before acquiring run lock / recording retry or failed marker,
        # schedule a bounded retry so queue-runner.sh recovers automatically without an infinite loop.
        if [ -x "$PFCTX_CONTEXT_BIN" ] && ! _svc_queue_has_any_marker; then
            _pfctx_tr_state=""
            if pfctx_event_transition_retry "$PFCTX_EVENT_DIR" "" "boot" "boot_worker_rc_${_w_ctx_rc}" \
                "$PFCTX_MAX_RETRIES" "$PFCTX_RETRY_BASE_DELAY" "$PFCTX_RETRY_MAX_DELAY" >/dev/null 2>&1; then
                if [ "${_pfctx_tr_state:-}" = "RETRY_PENDING" ]; then
                    pfctx_log "WARN" "rc.d/pfcontext.sh" "DEFERRED" "$_w_ctx_rc" "Scheduled bounded retry for boot worker failure (rc=${_w_ctx_rc})"
                else
                    pfctx_log "ERROR" "rc.d/pfcontext.sh" "ERROR" "$_w_ctx_rc" "Recorded PERMANENT_FAILED for boot worker failure (rc=${_w_ctx_rc})"
                fi
            else
                pfctx_log "ERROR" "rc.d/pfcontext.sh" "ERROR" "$_w_ctx_rc" "Failed scheduling bounded retry after boot worker failure (rc=${_w_ctx_rc})"
            fi
        fi
    fi

    _svc_bl_dir=""
    _svc_bl_pid=""
    if _svc_validate_state_path; then
        trap 'pfctx_flock_release 7 _svc_bl; pfctx_flock_release 5 _sw_wl' EXIT
        trap '_svc_on_signal INT' INT
        trap '_svc_on_signal TERM' TERM
        if pfctx_flock_acquire "$PFCTX_BOOT_LOCK" "$PFCTX_BOOT_LOCK_TIMEOUT" 7 _svc_bl 0644; then
            _w_cur_bid=""
            if [ -f "$PFCTX_BOOT_STATE" ] && [ ! -L "$PFCTX_BOOT_STATE" ]; then
                _w_cur_bid=$(pfctx_event_read_field "$PFCTX_BOOT_STATE" "boot_id")
            fi
            if [ -z "$_w_cur_bid" ] || [ "$_w_cur_bid" = "$_w_boot_id" ]; then
                _svc_write_state "$_w_state" "$_w_boot_id" "$$" "$_w_resize_rc" "$_w_ctx_rc" "$_w_detail" || \
                    pfctx_log "ERROR" "rc.d/pfcontext.sh" "ERROR" 1 "Failed updating boot state $PFCTX_BOOT_STATE"
            fi
            pfctx_flock_release 7 _svc_bl
            trap 'pfctx_flock_release 5 _sw_wl' EXIT
            trap - INT TERM
        else
            trap 'pfctx_flock_release 5 _sw_wl' EXIT
            trap - INT TERM
            pfctx_log "WARN" "rc.d/pfcontext.sh" "ERROR" 1 "Unable to acquire boot lock to record final worker state (${_w_state})"
        fi
    else
        pfctx_log "WARN" "rc.d/pfcontext.sh" "ERROR" 1 "Unable to acquire boot lock to record final worker state (${_w_state})"
    fi

    pfctx_flock_release 5 _sw_wl
    trap - EXIT INT TERM
    pfctx_log "INFO" "rc.d/pfcontext.sh" "$_w_res" "$_w_ctx_rc" "Boot worker finished (boot_id=${_w_boot_id}, state=${_w_state}, resize_rc=${_w_resize_rc}, context_rc=${_w_ctx_rc})"
    return 0
}

# Handle rc.d start: atomically ensure single execution per OS boot and dispatch one-shot worker.
# Args: none. Returns: 0 on dispatch or same-boot skip, 1 on lock/security error.
# Side effects: acquires PFCTX_BOOT_LOCK, writes STARTED to PFCTX_BOOT_STATE, spawns detached worker.
_svc_start() {
    if ! _svc_validate_state_path; then
        pfctx_log "ERROR" "rc.d/pfcontext.sh" "ERROR" 1 "Refusing invalid or symlink boot state path $PFCTX_BOOT_STATE"
        return 1
    fi
    if [ -L "$PFCTX_BOOT_LOCK" ]; then
        pfctx_log "ERROR" "rc.d/pfcontext.sh" "ERROR" 1 "Refusing symlink boot lock $PFCTX_BOOT_LOCK"
        return 1
    fi

    _svc_bl_dir=""
    _svc_bl_pid=""
    _svc_lrc=0
    trap 'pfctx_flock_release 7 _svc_bl' EXIT
    trap '_svc_on_signal INT' INT
    trap '_svc_on_signal TERM' TERM
    pfctx_flock_acquire "$PFCTX_BOOT_LOCK" "$PFCTX_BOOT_LOCK_TIMEOUT" 7 _svc_bl 0644 || _svc_lrc=$?
    if [ "$_svc_lrc" -ne 0 ]; then
        trap - EXIT INT TERM
        pfctx_log "ERROR" "rc.d/pfcontext.sh" "ERROR" "$_svc_lrc" "Unable to acquire boot lock $PFCTX_BOOT_LOCK (rc=${_svc_lrc})"
        return 1
    fi

    if ! _svc_validate_state_path; then
        pfctx_log "ERROR" "rc.d/pfcontext.sh" "ERROR" 1 "Boot state path $PFCTX_BOOT_STATE became invalid under lock"
        pfctx_flock_release 7 _svc_bl
        trap - EXIT INT TERM
        return 1
    fi

    _svc_boot_id=$(pfctx_boot_id)
    if [ -f "$PFCTX_BOOT_STATE" ] && [ ! -L "$PFCTX_BOOT_STATE" ]; then
        _svc_prev_id=$(pfctx_event_read_field "$PFCTX_BOOT_STATE" "boot_id")
        if [ "$_svc_prev_id" = "$_svc_boot_id" ]; then
            _svc_prev_state=$(pfctx_event_read_field "$PFCTX_BOOT_STATE" "state")
            _svc_prev_wpid=$(pfctx_event_read_field "$PFCTX_BOOT_STATE" "worker_pid")
            case "$_svc_prev_state" in
                STARTED|DISPATCHING|RUNNING)
                    if _svc_worker_is_live "$_svc_prev_wpid"; then
                        pfctx_log "INFO" "rc.d/pfcontext.sh" "SKIPPED" 0 "Boot worker already active for boot_id=${_svc_boot_id} (state=${_svc_prev_state}, worker_pid=${_svc_prev_wpid:-0}); skipping"
                        pfctx_flock_release 7 _svc_bl
                        trap - EXIT INT TERM
                        return 0
                    fi
                    pfctx_log "WARN" "rc.d/pfcontext.sh" "RECOVERED" 0 "Recovering stale boot state ${_svc_prev_state} for boot_id=${_svc_boot_id} (dead worker_pid=${_svc_prev_wpid:-0}); re-dispatching"
                    ;;
                *)
                    pfctx_log "INFO" "rc.d/pfcontext.sh" "SKIPPED" 0 "Boot service already executed for boot_id=${_svc_boot_id} (state=${_svc_prev_state}); skipping"
                    pfctx_flock_release 7 _svc_bl
                    trap - EXIT INT TERM
                    return 0
                    ;;
            esac
        fi
    fi

    # Spawn worker with fd 7 closed BEFORE releasing PFCTX_BOOT_LOCK so PFCTX_BOOT_STATE records actual worker_pid (D-03).
    if [ -r "$0" ]; then
        ( trap '' HUP; exec 7>&-; PFCTX_BOOT_WORKER_ID="$_svc_boot_id" exec sh "$0" _worker ) </dev/null >/dev/null 2>&1 &
    else
        ( trap '' HUP; exec 7>&-; _svc_run_worker "$_svc_boot_id" ) </dev/null >/dev/null 2>&1 &
    fi
    _svc_wpid=$!

    if ! _svc_write_state "STARTED" "$_svc_boot_id" "$_svc_wpid" "pending" "pending" "dispatched"; then
        pfctx_log "ERROR" "rc.d/pfcontext.sh" "ERROR" 1 "Failed persisting initial boot state $PFCTX_BOOT_STATE"
        pfctx_flock_release 7 _svc_bl
        trap - EXIT INT TERM
        return 1
    fi

    pfctx_flock_release 7 _svc_bl
    trap - EXIT INT TERM

    pfctx_log "INFO" "rc.d/pfcontext.sh" "OK" 0 "Dispatched one-shot boot worker (worker_pid=${_svc_wpid}, boot_id=${_svc_boot_id})"
    return 0
}

# Handle rc.d stop: one-shot boot service keeps its per-boot state marker intact.
# Args: none. Returns: 0.
_svc_stop() {
    pfctx_log "INFO" "rc.d/pfcontext.sh" "SKIPPED" 0 "pfcontext is a one-shot boot service; keeping per-boot marker intact"
    return 0
}

# Handle rc.d status: inspect per-boot state file and return standard rc.d status codes.
# Args: none. Returns: 0 if active/completed/partial/deferred, 1 if failed/symlink, 3 if not started.
_svc_status() {
    if ! _svc_validate_state_path; then
        echo "pfcontext: invalid state file $PFCTX_BOOT_STATE" >&2
        return 1
    fi
    if [ ! -f "$PFCTX_BOOT_STATE" ]; then
        echo "pfcontext: not started in current boot"
        return 3
    fi
    _sst_cur_id=$(pfctx_boot_id)
    _sst_file_id=$(pfctx_event_read_field "$PFCTX_BOOT_STATE" "boot_id")
    if [ "$_sst_file_id" != "$_sst_cur_id" ]; then
        echo "pfcontext: not started in current boot"
        return 3
    fi
    _sst_state=$(pfctx_event_read_field "$PFCTX_BOOT_STATE" "state")
    _sst_wpid=$(pfctx_event_read_field "$PFCTX_BOOT_STATE" "worker_pid")
    _sst_detail=$(pfctx_event_read_field "$PFCTX_BOOT_STATE" "detail")
    echo "pfcontext: state=${_sst_state:-UNKNOWN} boot_id=${_sst_file_id} worker_pid=${_sst_wpid:-0} detail=${_sst_detail:-}"
    case "$_sst_state" in
        FAILED) return 1 ;;
        STARTED|DISPATCHING|RUNNING)
            if _svc_worker_is_live "$_sst_wpid"; then
                return 0
            fi
            echo "pfcontext: stale worker state=${_sst_state} boot_id=${_sst_file_id} worker_pid=${_sst_wpid:-0}"
            return 1
            ;;
        COMPLETED|PARTIAL|DEFERRED) return 0 ;;
        *) return 1 ;;
    esac
}

_svc_cmd="${1:-start}"
case "$_svc_cmd" in
    start|onestart|faststart|forcestart)
        _svc_start
        exit $?
        ;;
    _worker)
        if [ -n "${PFCTX_BOOT_WORKER_ID:-}" ]; then
            _w_arg="$PFCTX_BOOT_WORKER_ID"
            unset PFCTX_BOOT_WORKER_ID
            _svc_run_worker "$_w_arg"
            exit $?
        fi
        exit 2
        ;;
    stop|onestop|faststop|forcestop)
        _svc_stop
        exit $?
        ;;
    restart|onerestart|fastrestart|forcerestart)
        _svc_stop
        _svc_start
        exit $?
        ;;
    status|onestatus|faststatus|forcestatus)
        _svc_status
        exit $?
        ;;
    *)
        echo "Usage: $0 {start|stop|restart|status}" >&2
        exit 2
        ;;
esac
