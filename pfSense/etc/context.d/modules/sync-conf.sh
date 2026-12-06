# shellcheck shell=sh disable=SC1091,SC2148,SC2154
# =============================================================================
# Module: sync-conf.sh
# Purpose: Atomically synchronize working copy $backup_xml_file into pfSense
#   $xml_file (/cf/conf/config.xml) only when differences exist and no external
#   concurrent modification occurred, holding pfSense's /tmp/config.lock.
# Inputs:
#   xml_file, backup_xml_file, LOG, XML_BASELINE_FILE, XML_BASELINE_HASH,
#   XML_BASELINE_TRACKED, PASSWORD_SYNC_FAILED, XML_SYNC_FAILED, CONTEXT_ERROR,
#   PFCTX_CONFIG_LOCK, PFCTX_LOCK_TIMEOUT, PFCTX_CONFIG_CACHE, PFCTX_FORCE_CHOWN,
#   PFCTX_MODULES_DIR, RC_RELOAD_DNS, _PFCTX_PARENT_EXIT_TRAP, _PFCTX_PARENT_INT_TRAP,
#   _PFCTX_PARENT_TERM_TRAP.
# Outputs / Exit codes:
#   Exports XML_COMMIT_STATE (NOT_SAVED|SAVED_UNVERIFIED|UNKNOWN|SAVED|UNCHANGED),
#   and on error sets XML_SYNC_FAILED=YES, CONTEXT_ERROR=YES, RC_RELOAD_IFACE=NO,
#   RC_RELOAD_ALL=NO, RC_RELOAD_DNS=NO (and RC_RELOAD_DNS=NO when UNCHANGED).
#   Defines shared _cfg_commit_file() for addsshkey.sh.
# Dependencies:
#   etc/context.d/modules/lock.sh (pfctx_flock_acquire, pfctx_flock_release,
#   pfctx_file_hash, pfctx_validate_xml, pfctx_file_mode, pfctx_file_ug, pfctx_log),
#   xml (xmlstarlet), diff, cmp, cp, mv, chmod, chown, mktemp, readlink, fsync/sync.
# Modified system files:
#   /cf/conf/config.xml (via target resolution + atomic rename),
#   /tmp/config.lock (created with 0666 if missing, never unlinked),
#   /tmp/config.cache (removed after verified replacement), $backup_xml_file.
# Side effects:
#   Acquires/releases /tmp/config.lock; removes XML_BASELINE_FILE at module end.
# FreeBSD / pfSense specifics:
#   Shares /tmp/config.lock (flock(2) via lockf -k -t) with pfSense WebGUI /
#   write_config() / config_restore() / config_install(); preserves symlinks
#   (/cf/conf/config.xml -> /conf/config.xml) and runs fsync on file and dir.
# =============================================================================

# Load shared primitives from modules/lock.sh when sync-conf.sh is sourced standalone.
if ! command -v pfctx_flock_acquire >/dev/null 2>&1 || ! command -v pfctx_log >/dev/null 2>&1; then
    for _sc_lcand in "${PFCTX_MODULES_DIR:-}/lock.sh" \
        "$(dirname -- "${SYNC_CONF:-/etc/context.d/modules/sync-conf.sh}")/lock.sh" \
        "/etc/context.d/modules/lock.sh" \
        "./etc/context.d/modules/lock.sh"; do
        if [ -r "$_sc_lcand" ]; then
            # shellcheck source=/dev/null
            . "$_sc_lcand"
            break
        fi
    done
    if ! command -v pfctx_log >/dev/null 2>&1 || ! command -v pfctx_flock_acquire >/dev/null 2>&1; then
        printf 'pfcontext: ERROR: unable to load modules/lock.sh for sync-conf.sh\n' >&2
        XML_SYNC_FAILED="YES"
        CONTEXT_ERROR="YES"
        export XML_SYNC_FAILED CONTEXT_ERROR
        # shellcheck disable=SC2317 # Return when sourced, otherwise exit on a missing lock helper.
        return 1 2>/dev/null || exit 1
    fi
fi

_sync_own_tmp=""
_sync_extra_tmp=""
_cfl_dir=""
_cfl_pid=""
_cfl_file=""
_cfl_to=10
XML_COMMIT_STATE=""
export XML_COMMIT_STATE

# Clean up temporary staging files owned exclusively by this process.
# Args: none. Returns: 0. Side effects: unlinks _sync_own_tmp and _sync_extra_tmp if set.
_sync_cleanup_own_tmp() {
    if [ -n "${_sync_own_tmp:-}" ]; then
        rm -f "$_sync_own_tmp" 2>/dev/null || true
        _sync_own_tmp=""
    fi
    if [ -n "${_sync_extra_tmp:-}" ]; then
        rm -f "$_sync_extra_tmp" 2>/dev/null || true
        _sync_extra_tmp=""
    fi
}

# Release pfSense /tmp/config.lock (delegates to shared pfctx_flock_release on fd 8).
# Args: none. Returns: 0.
_cfl_release() {
    pfctx_flock_release 8 _cfl
}

# Cleanup handler on exit/error inside _cfg_commit_file; also releases parent run lock if exiting on signal.
# Args: none. Side effects: removes own temp files, releases config lock (and parent run lock if inherited).
_sync_cleanup_all() {
    _sync_cleanup_own_tmp
    _cfl_release
    if [ -n "${_PFCTX_PARENT_EXIT_TRAP:-}" ]; then
        eval "$_PFCTX_PARENT_EXIT_TRAP"
    fi
}

# Restore parent ContextOnly traps (if loaded) or reset traps after _cfg_commit_file finishes.
# Args: none. Returns: 0.
_sync_restore_traps() {
    if [ -n "${_PFCTX_PARENT_EXIT_TRAP:-}" ]; then
        # shellcheck disable=SC2064
        trap "$_PFCTX_PARENT_EXIT_TRAP" EXIT
    else
        trap - EXIT
    fi
    if [ -n "${_PFCTX_PARENT_INT_TRAP:-}" ]; then
        # shellcheck disable=SC2064
        trap "$_PFCTX_PARENT_INT_TRAP" INT
    else
        trap - INT
    fi
    if [ -n "${_PFCTX_PARENT_TERM_TRAP:-}" ]; then
        # shellcheck disable=SC2064
        trap "$_PFCTX_PARENT_TERM_TRAP" TERM
    else
        trap - TERM
    fi
}

# Signal handler during _cfg_commit_file. Release the config lock, then delegate
# network recovery and run-lock cleanup to ContextOnly's one signal handler.
# Args: none. Side effects: releases fd 8, invokes parent handler or exits 130.
_sync_on_signal() {
    trap '' INT TERM
    # The shell handles the signal after the mv child finishes. Resolve the
    # ambiguous result while config.lock is still held, before network rollback.
    if [ "${XML_COMMIT_STATE:-}" = "UNKNOWN" ] && [ -n "${_cc_expect:-}" ] && [ -n "${_cc_src_hash:-}" ]; then
        _sync_signal_hash=$(pfctx_file_hash "$xml_file" 2>/dev/null || echo "")
        if [ "$_sync_signal_hash" = "$_cc_expect" ]; then
            XML_COMMIT_STATE="NOT_SAVED"
        elif [ "$_sync_signal_hash" = "$_cc_src_hash" ]; then
            XML_COMMIT_STATE="SAVED_UNVERIFIED"
        fi
        export XML_COMMIT_STATE
    fi
    _sync_cleanup_own_tmp
    if [ -n "${_PFCTX_PARENT_TERM_TRAP:-}" ] && command -v _ctx_on_signal >/dev/null 2>&1; then
        _ctx_on_signal TERM
    fi
    _cfl_release
    trap - INT TERM EXIT
    exit 130
}

# Mark rename as uncertain before invoking mv: a pending signal can be handled
# immediately after the child has replaced XML and before the shell resumes.
# Args: $1 - staging file, $2 - destination. Returns: mv status; sets XML_COMMIT_STATE.
_sync_replace_xml() {
    # Early mode (ContextOnly --early) reloads nothing, so it leaves no apply intent behind.
    if [ "${_ctx_primary_sync:-0}" -eq 1 ] && [ "${_ctx_early:-0}" -eq 0 ] && [ -n "${_PFCTX_PARENT_TERM_TRAP:-}" ] && [ -n "${PFCTX_APPLY_PENDING_FILE:-}" ]; then
        _ctx_apply_write_started=1
        if ! pfctx_apply_pending_write "$PFCTX_APPLY_PENDING_FILE" "$_cc_src_hash" "${RC_RELOAD_ALL:-NO}" "${RC_RELOAD_IFACE:-NO}" \
            "${_ctx_ssh_key_hash:-}" "$_cc_expect"; then
            pfctx_log "ERROR" "sync-conf.sh" "ERROR" 1 "Cannot persist apply intent before XML commit"
            return 1
        fi
    elif [ "${_ctx_network_committed:-0}" -eq 1 ] && [ -n "${_PFCTX_PARENT_TERM_TRAP:-}" ] && [ -n "${PFCTX_APPLY_PENDING_FILE:-}" ]; then
        # The separate SSH generation is pending until authorized_keys is synchronized.
        if { [ -e "$PFCTX_APPLY_PENDING_FILE" ] || [ -L "$PFCTX_APPLY_PENDING_FILE" ]; } \
            && [ "${_ctx_ssh_ready_hash:-}" != "$_cc_expect" ]; then
            pfctx_log "ERROR" "sync-conf.sh" "ERROR" 1 "Refusing to replace an unresolved apply intent during SSH commit"
            return 1
        fi
        if [ -z "${_ctx_ssh_input_hash:-}" ] \
            || ! pfctx_apply_pending_write "$PFCTX_APPLY_PENDING_FILE" "$_cc_src_hash" NO NO "$_ctx_ssh_input_hash" "$_cc_expect"; then
            pfctx_log "ERROR" "sync-conf.sh" "ERROR" 1 "Cannot persist apply intent before SSH XML commit"
            return 1
        fi
        _ctx_ssh_ready_hash="$_cc_src_hash"
    fi
    XML_COMMIT_STATE="UNKNOWN"
    export XML_COMMIT_STATE
    mv -f "$1" "$2" >/dev/null 2>&1
}

# Record sync failure flags, clear reload flags, clean own temp files and append error to $LOG.
# Args: $1 - error message. Returns: 0.
_sync_fail() {
    XML_SYNC_FAILED="YES"
    CONTEXT_ERROR="YES"
    RC_RELOAD_IFACE="NO"
    RC_RELOAD_ALL="NO"
    RC_RELOAD_DNS="NO"
    export XML_SYNC_FAILED CONTEXT_ERROR RC_RELOAD_IFACE RC_RELOAD_ALL RC_RELOAD_DNS
    _sync_cleanup_own_tmp
    pfctx_log "ERROR" "sync-conf.sh" "ERROR" 1 "ERROR: $1"
}

# Resolve symlink chain (up to 16 hops) to the real target path so atomic mv happens in the same directory.
# Args: $1 - path to config.xml (or symlink). Output: canonical target path. Returns: 0 on success, 1 on loop/error.
_sync_resolve_target() {
    _rt_path="$1"
    _rt_depth=0
    while [ -L "$_rt_path" ] && [ "$_rt_depth" -lt 16 ]; do
        _rt_link=$(readlink "$_rt_path" 2>/dev/null) || return 1
        [ -n "$_rt_link" ] || return 1
        case "$_rt_link" in
            /*) _rt_path="$_rt_link" ;;
            *)
                _rt_dir=$(dirname -- "$_rt_path")
                _rt_path="${_rt_dir%/}/$_rt_link"
                ;;
        esac
        _rt_depth=$((_rt_depth + 1))
    done
    [ ! -L "$_rt_path" ] || return 1
    _rt_parent=$(dirname -- "$_rt_path")
    _rt_base=$(basename -- "$_rt_path")
    _rt_abs_dir=$(CDPATH='' cd -- "$_rt_parent" 2>/dev/null && pwd -P) || return 1
    printf '%s/%s' "${_rt_abs_dir%/}" "$_rt_base"
}

# Copy mode and uid:gid from $1 to $2 (calling chown only when uid:gid differs or PFCTX_FORCE_CHOWN=1).
# Args: $1 - source file, $2 - destination temp file. Returns: 0 on success, 1 on error.
_sync_copy_attrs() {
    _ca_src="$1"
    _ca_dst="$2"
    _ca_mode=""
    _ca_mode=$(pfctx_file_mode "$_ca_src") || return 1
    chmod "$_ca_mode" "$_ca_dst" >/dev/null 2>&1 || return 1
    _ca_src_ug=""
    _ca_dst_ug=""
    _ca_src_ug=$(pfctx_file_ug "$_ca_src") || return 1
    _ca_dst_ug=$(pfctx_file_ug "$_ca_dst") || return 1
    if [ "$_ca_src_ug" != "$_ca_dst_ug" ] || [ "${PFCTX_FORCE_CHOWN:-0}" = "1" ]; then
        chown "$_ca_src_ug" "$_ca_dst" >/dev/null 2>&1 || return 1
    fi
    return 0
}

# Acquire pfSense's /tmp/config.lock via shared pfctx_flock_acquire on fd 8.
# Returns: 0 (held), 2 (timeout), 3 (facility unavailable).
_cfl_acquire() {
    _cfl_file="${PFCTX_CONFIG_LOCK:-/tmp/config.lock}"
    _cfl_to="${PFCTX_LOCK_TIMEOUT:-10}"
    case "$_cfl_to" in
        ''|*[!0-9]*) _cfl_to=10 ;;
    esac
    [ "$_cfl_to" -ge 1 ] || _cfl_to=1
    pfctx_flock_acquire "$_cfl_file" "$_cfl_to" 8 _cfl 0666
}

# Atomically replace $xml_file with the content of $1, provided $xml_file still has checksum $2.
# Returns: 0 saved & verified; 1 NOT_SAVED; 2 SAVED_UNVERIFIED; 3 UNKNOWN. Sets XML_COMMIT_STATE.
_cfg_commit_file() {
    _cc_src="$1"
    _cc_expect="$2"
    XML_COMMIT_STATE="NOT_SAVED"
    export XML_COMMIT_STATE
    if [ -z "$_cc_expect" ]; then
        _sync_fail "baseline checksum of $xml_file is empty, refusing to write without a verified baseline (STATE=NOT_SAVED, backup preserved at $_cc_src)"
        return 1
    fi
    _cc_cur=$(pfctx_file_hash "$xml_file") || _cc_cur=""
    if [ -z "$_cc_cur" ] || [ "$_cc_cur" != "$_cc_expect" ]; then
        command -v pfctx_set_error_class >/dev/null 2>&1 && pfctx_set_error_class "TRANSIENT" "config_concurrent_modification"
        _sync_fail "concurrent modification of $xml_file detected before sync, aborting config.xml sync (STATE=NOT_SAVED, backup preserved at $_cc_src)"
        return 1
    fi
    _target_xml=""
    if ! _target_xml=$(_sync_resolve_target "$xml_file"); then
        _sync_fail "failed resolving target path for $xml_file, aborting config.xml sync (STATE=NOT_SAVED)"
        return 1
    fi
    _target_dir=$(dirname -- "$_target_xml")
    trap '_sync_cleanup_all' EXIT
    trap '_sync_on_signal' INT TERM
    _cc_rc=1
    _sync_own_tmp=$(mktemp "${_target_dir}/.config.xml.tmp.${$}.XXXXXX" 2>/dev/null) || _sync_own_tmp=""
    if [ -z "$_sync_own_tmp" ] || [ ! -f "$_sync_own_tmp" ]; then
        command -v pfctx_set_error_class >/dev/null 2>&1 && pfctx_set_error_class "TRANSIENT" "config_commit_io_error"
        _sync_fail "failed to create temporary file in $_target_dir, aborting config.xml sync (STATE=NOT_SAVED)"
    elif ! cp "$_cc_src" "$_sync_own_tmp" >/dev/null 2>&1; then
        command -v pfctx_set_error_class >/dev/null 2>&1 && pfctx_set_error_class "TRANSIENT" "config_commit_io_error"
        _sync_fail "failed to copy $_cc_src into temporary file $_sync_own_tmp, aborting config.xml sync (STATE=NOT_SAVED)"
    elif [ ! -s "$_sync_own_tmp" ]; then
        command -v pfctx_set_error_class >/dev/null 2>&1 && pfctx_set_error_class "TRANSIENT" "config_commit_io_error"
        _sync_fail "temporary file $_sync_own_tmp is empty after copy, aborting config.xml sync (STATE=NOT_SAVED)"
    elif ! cmp -s "$_cc_src" "$_sync_own_tmp" >/dev/null 2>&1; then
        command -v pfctx_set_error_class >/dev/null 2>&1 && pfctx_set_error_class "TRANSIENT" "config_commit_io_error"
        _sync_fail "temporary file $_sync_own_tmp does not match $_cc_src, aborting config.xml sync (STATE=NOT_SAVED)"
    elif ! pfctx_validate_xml "$_sync_own_tmp"; then
        command -v pfctx_set_error_class >/dev/null 2>&1 && pfctx_set_error_class "PERMANENT" "invalid_backup_xml"
        _sync_fail "XML validation failed for temporary file $_sync_own_tmp, aborting config.xml sync (STATE=NOT_SAVED)"
    elif ! _sync_copy_attrs "$_target_xml" "$_sync_own_tmp"; then
        command -v pfctx_set_error_class >/dev/null 2>&1 && pfctx_set_error_class "TRANSIENT" "config_commit_io_error"
        _sync_fail "failed preserving permissions/ownership for $_sync_own_tmp, aborting config.xml sync (STATE=NOT_SAVED)"
    elif ! _cc_src_hash=$(pfctx_file_hash "$_sync_own_tmp"); then
        command -v pfctx_set_error_class >/dev/null 2>&1 && pfctx_set_error_class "TRANSIENT" "config_commit_io_error"
        _sync_fail "failed to compute checksum of $_sync_own_tmp, aborting config.xml sync (STATE=NOT_SAVED)"
    else
        if command -v fsync >/dev/null 2>&1; then
            fsync "$_sync_own_tmp" >/dev/null 2>&1 || sync
        else
            sync
        fi
        _cc_lrc=0
        _cfl_acquire || _cc_lrc=$?
        if [ "$_cc_lrc" -eq 2 ]; then
            command -v pfctx_set_error_class >/dev/null 2>&1 && pfctx_set_error_class "TRANSIENT" "config_lock_timeout"
            _sync_fail "timed out waiting for pfSense config lock ($_cfl_file) after ${_cfl_to}s, aborting config.xml sync (STATE=NOT_SAVED, backup preserved at $_cc_src)"
        elif [ "$_cc_lrc" -ne 0 ]; then
            command -v pfctx_set_error_class >/dev/null 2>&1 && pfctx_set_error_class "PERMANENT" "config_lock_unavailable"
            _sync_fail "pfSense config lock ($_cfl_file) is unavailable (no lockf/flock/php, or lock file/directory cannot be created), refusing to write without the lock (STATE=NOT_SAVED, backup preserved at $_cc_src)"
        else
            # ---- critical section: pfSense /tmp/config.lock is held ----
            _target_xml_now=$(_sync_resolve_target "$xml_file" 2>/dev/null || echo "")
            _cc_cur2=$(pfctx_file_hash "$xml_file") || _cc_cur2=""
            if [ "$_target_xml_now" != "$_target_xml" ]; then
                command -v pfctx_set_error_class >/dev/null 2>&1 && pfctx_set_error_class "TRANSIENT" "config_concurrent_modification"
                _sync_fail "target path of $xml_file changed before rename, aborting config.xml sync (STATE=NOT_SAVED, backup preserved at $_cc_src)"
            elif [ -z "$_cc_cur2" ] || [ "$_cc_cur2" != "$_cc_expect" ]; then
                command -v pfctx_set_error_class >/dev/null 2>&1 && pfctx_set_error_class "TRANSIENT" "config_concurrent_modification"
                _sync_fail "concurrent modification of $xml_file detected before rename, aborting config.xml sync (STATE=NOT_SAVED, backup preserved at $_cc_src)"
            elif ! _sync_replace_xml "$_sync_own_tmp" "$_target_xml"; then
                _cc_now=$(pfctx_file_hash "$xml_file") || _cc_now=""
                if [ "$_cc_now" = "$_cc_expect" ]; then
                    XML_COMMIT_STATE="NOT_SAVED"
                    export XML_COMMIT_STATE
                    command -v pfctx_set_error_class >/dev/null 2>&1 && pfctx_set_error_class "TRANSIENT" "config_commit_io_error"
                    _sync_fail "failed to replace $_target_xml atomically from $_sync_own_tmp, aborting reload (STATE=NOT_SAVED, config.xml unchanged)"
                elif [ "$_cc_now" = "$_cc_src_hash" ]; then
                    _sync_own_tmp=""
                    XML_COMMIT_STATE="SAVED_UNVERIFIED"
                    export XML_COMMIT_STATE
                    command -v pfctx_set_error_class >/dev/null 2>&1 && pfctx_set_error_class "PERMANENT" "xml_commit_saved_unverified"
                    _sync_fail "mv reported an error but $xml_file already has the new content (STATE=SAVED_UNVERIFIED)"
                    _cc_rc=2
                else
                    XML_COMMIT_STATE="UNKNOWN"
                    export XML_COMMIT_STATE
                    command -v pfctx_set_error_class >/dev/null 2>&1 && pfctx_set_error_class "PERMANENT" "xml_commit_unknown"
                    _sync_fail "failed to replace $_target_xml atomically and its state cannot be determined (STATE=UNKNOWN)"
                    _cc_rc=3
                fi
            else
                _sync_own_tmp=""
                if command -v fsync >/dev/null 2>&1; then
                    fsync "$_target_dir" 2>/dev/null || true
                fi
                _cc_post=$(pfctx_file_hash "$xml_file") || _cc_post=""
                _cc_cache="${PFCTX_CONFIG_CACHE:-/tmp/config.cache}"
                if [ "$_cc_post" != "$_cc_src_hash" ]; then
                    XML_COMMIT_STATE="UNKNOWN"
                    export XML_COMMIT_STATE
                    command -v pfctx_set_error_class >/dev/null 2>&1 && pfctx_set_error_class "PERMANENT" "xml_commit_unknown"
                    _sync_fail "post-write verification failed for $xml_file after atomic replace: content differs from what was written (STATE=UNKNOWN)"
                    _cc_rc=3
                elif ! pfctx_validate_xml "$xml_file"; then
                    XML_COMMIT_STATE="SAVED_UNVERIFIED"
                    export XML_COMMIT_STATE
                    command -v pfctx_set_error_class >/dev/null 2>&1 && pfctx_set_error_class "PERMANENT" "xml_commit_saved_unverified"
                    _sync_fail "post-write verification failed for $xml_file after atomic replace (STATE=SAVED_UNVERIFIED: the new content is already in place, config.xml is NOT unchanged; backup at $_cc_src)"
                    _cc_rc=2
                else
                    if [ -e "$_cc_cache" ] || [ -L "$_cc_cache" ]; then
                        rm -f "$_cc_cache" >/dev/null 2>&1 || true
                    fi
                    if [ -e "$_cc_cache" ] || [ -L "$_cc_cache" ]; then
                        XML_COMMIT_STATE="SAVED_UNVERIFIED"
                        export XML_COMMIT_STATE
                        command -v pfctx_set_error_class >/dev/null 2>&1 && pfctx_set_error_class "PERMANENT" "xml_commit_saved_unverified"
                        _sync_fail "failed to remove stale config.cache ($_cc_cache) after atomic replace; pfSense may keep serving the old configuration (STATE=SAVED_UNVERIFIED)"
                        _cc_rc=2
                    else
                        XML_COMMIT_STATE="SAVED"
                        export XML_COMMIT_STATE
                        _cc_rc=0
                    fi
                fi
            fi
            _cfl_release
        fi
    fi
    _cfl_release
    _sync_restore_traps
    _sync_cleanup_own_tmp
    return "$_cc_rc"
}

# Prune old pfcontext-created working backups (config.xml.YYYY-MM-DD_HH-MM-SS.*) beyond PFCTX_BACKUP_KEEP.
# Never removes pfSense native backups (config-<epoch>.xml) or the current backup file (D-09).
# Args: $1 - current backup_xml_file path. Returns: 0.
_sync_prune_old_backups() {
    _spb_cur="${1:-}"
    [ -n "$_spb_cur" ] || return 0
    _spb_keep="${PFCTX_BACKUP_KEEP:-30}"
    case "$_spb_keep" in
        ''|*[!0-9]*) _spb_keep=30 ;;
    esac
    [ "$_spb_keep" -ge 1 ] || return 0
    _spb_dir=$(dirname -- "$_spb_cur")
    [ -d "$_spb_dir" ] && [ ! -L "$_spb_dir" ] || return 0
    _spb_cnt=0
    # Lexicographical reverse order of YYYY-MM-DD_HH-MM-SS matches chronological newest-first.
    _spb_list=$(find "$_spb_dir" -maxdepth 1 -type f -name 'config.xml.[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]_*' 2>/dev/null | sort -r) || return 0
    [ -n "$_spb_list" ] || return 0
    printf '%s\n' "$_spb_list" | while IFS= read -r _spb_f; do
        [ -n "$_spb_f" ] && [ -f "$_spb_f" ] && [ ! -L "$_spb_f" ] || continue
        _spb_cnt=$((_spb_cnt + 1))
        if [ "$_spb_cnt" -gt "$_spb_keep" ] && [ "$_spb_f" != "$_spb_cur" ]; then
            rm -f "$_spb_f" 2>/dev/null || true
        fi
    done
    return 0
}

# iface-remap.sh and pfcontext-golden-image reuse only the commit helpers above (checked by
# script name so that context variables cannot disable the synchronization below).
case "${0##*/}" in
    iface-remap.sh|pfcontext-golden-image) return 0 ;;
esac

if [ "${PASSWORD_SYNC_FAILED:-NO}" = "YES" ]; then
    XML_COMMIT_STATE="NOT_SAVED"
    RC_RELOAD_IFACE="NO"
    RC_RELOAD_ALL="NO"
    RC_RELOAD_DNS="NO"
    export XML_COMMIT_STATE RC_RELOAD_IFACE RC_RELOAD_ALL RC_RELOAD_DNS
    pfctx_log "ERROR" "sync-conf.sh" "SKIPPED" 1 "ERROR: skipping config.xml sync due to password hash sync failure (backup preserved at $backup_xml_file)"
elif [ "${XML_SYNC_FAILED:-NO}" = "YES" ] || [ "${CONTEXT_ERROR:-NO}" = "YES" ]; then
    XML_COMMIT_STATE="NOT_SAVED"
    RC_RELOAD_IFACE="NO"
    RC_RELOAD_ALL="NO"
    RC_RELOAD_DNS="NO"
    export XML_COMMIT_STATE RC_RELOAD_IFACE RC_RELOAD_ALL RC_RELOAD_DNS
    pfctx_log "ERROR" "sync-conf.sh" "SKIPPED" 1 "ERROR: skipping config.xml sync due to XML sync failure (backup preserved at $backup_xml_file)"
elif [ ! -s "$xml_file" ] || [ ! -s "$backup_xml_file" ]; then
    XML_COMMIT_STATE="NOT_SAVED"
    export XML_COMMIT_STATE
    _sync_fail "missing or empty XML file ($xml_file or $backup_xml_file), aborting config.xml sync (STATE=NOT_SAVED, backup preserved at $backup_xml_file)"
else
    _sync_abort=0
    if [ "${XML_BASELINE_TRACKED:-NO}" = "YES" ]; then
        if [ -z "${XML_BASELINE_HASH:-}" ]; then
            XML_COMMIT_STATE="NOT_SAVED"
            export XML_COMMIT_STATE
            _sync_fail "baseline checksum of $xml_file is empty although tracking is enabled, aborting config.xml sync (STATE=NOT_SAVED, backup preserved at $backup_xml_file)"
            _sync_abort=1
        fi
    else
        # Untracked baseline (module used outside ContextOnly): take the current state as the baseline.
        if XML_BASELINE_HASH=$(pfctx_file_hash "$xml_file"); then
            pfctx_log "WARN" "sync-conf.sh" "OK" 0 "WARNING: baseline of $xml_file was not tracked, using its current checksum"
        else
            XML_COMMIT_STATE="NOT_SAVED"
            export XML_COMMIT_STATE
            _sync_fail "failed to compute a baseline checksum of $xml_file, aborting config.xml sync (STATE=NOT_SAVED, backup preserved at $backup_xml_file)"
            _sync_abort=1
        fi
    fi

    if [ "$_sync_abort" -eq 0 ]; then
        _cur_base_hash=""
        _cur_base_hash=$(pfctx_file_hash "$xml_file" || echo "")
        if [ -z "$_cur_base_hash" ] || [ "$_cur_base_hash" != "$XML_BASELINE_HASH" ]; then
            XML_COMMIT_STATE="NOT_SAVED"
            export XML_COMMIT_STATE
            command -v pfctx_set_error_class >/dev/null 2>&1 && pfctx_set_error_class "TRANSIENT" "config_concurrent_modification"
            _sync_fail "concurrent modification of $xml_file detected before sync, aborting config.xml sync (STATE=NOT_SAVED, backup preserved at $backup_xml_file)"
            _sync_abort=1
        fi
    fi

    _sync_cmp_base="$xml_file"
    if [ "$_sync_abort" -eq 0 ] && [ -n "${XML_BASELINE_FILE:-}" ]; then
        _base_file_hash=""
        if [ ! -r "$XML_BASELINE_FILE" ] || ! _base_file_hash=$(pfctx_file_hash "$XML_BASELINE_FILE") || [ "$_base_file_hash" != "$XML_BASELINE_HASH" ]; then
            XML_COMMIT_STATE="NOT_SAVED"
            export XML_COMMIT_STATE
            _sync_fail "immutable baseline snapshot $XML_BASELINE_FILE does not match XML_BASELINE_HASH, aborting config.xml sync (STATE=NOT_SAVED, backup preserved at $backup_xml_file)"
            _sync_abort=1
        else
            _sync_cmp_base="$XML_BASELINE_FILE"
        fi
    fi

    if [ "$_sync_abort" -eq 0 ]; then
        _orig_ak_cnt=$(xml sel -t -v "count(//user[name='admin']/authorizedkeys)" "$_sync_cmp_base" 2>/dev/null || echo "err")
        _bak_ak_cnt_chk=$(xml sel -t -v "count(//user[name='admin']/authorizedkeys)" "$backup_xml_file" 2>/dev/null || echo "err")
        case "$_orig_ak_cnt:$_bak_ak_cnt_chk" in
            [01]:[01]) ;;
            *)
                XML_COMMIT_STATE="NOT_SAVED"
                export XML_COMMIT_STATE
                command -v pfctx_set_error_class >/dev/null 2>&1 && pfctx_set_error_class "PERMANENT" "duplicate_authorizedkeys"
                _sync_fail "duplicate or unreadable <authorizedkeys> elements for admin (orig=${_orig_ak_cnt}, backup=${_bak_ak_cnt_chk}), aborting config.xml sync (STATE=NOT_SAVED)"
                _sync_abort=1
                ;;
        esac
    fi

    if [ "$_sync_abort" -eq 0 ]; then
        _orig_ssh_key=""
        _orig_ssh_rc=0
        _orig_ssh_key=$(xml sel -t -m "//user[name='admin']" -v "authorizedkeys" "$_sync_cmp_base" 2>/dev/null) || _orig_ssh_rc=$?
        if [ "$_orig_ssh_rc" -eq 0 ] && [ -n "$_orig_ssh_key" ]; then
            _bak_ssh_key=$(xml sel -t -m "//user[name='admin']" -v "authorizedkeys" "$backup_xml_file" 2>/dev/null || true)
            if [ -z "$_bak_ssh_key" ]; then
                _bak_ak_cnt=$(xml sel -t -v "count(//user[name='admin']/authorizedkeys)" "$backup_xml_file" 2>/dev/null || echo "0")
                _bak_adm_cnt=$(xml sel -t -v "count(//user[name='admin'])" "$backup_xml_file" 2>/dev/null || echo "0")
                _sync_ak_rc=0
                if [ "$_bak_ak_cnt" -ge 1 ] 2>/dev/null; then
                    xml ed -L -u "//user[name='admin']/authorizedkeys" -v "$_orig_ssh_key" "$backup_xml_file" >/dev/null 2>&1 || _sync_ak_rc=$?
                elif [ "$_bak_adm_cnt" -ge 1 ] 2>/dev/null; then
                    xml ed -L -s "//user[name='admin']" -t elem -n "authorizedkeys" -v "$_orig_ssh_key" "$backup_xml_file" >/dev/null 2>&1 || _sync_ak_rc=$?
                fi
                if [ "$_sync_ak_rc" -ne 0 ]; then
                    _sync_abort=1
                    XML_COMMIT_STATE="NOT_SAVED"
                    export XML_COMMIT_STATE
                    _sync_fail "failed preserving existing SSH authorizedkeys into $backup_xml_file (rc=$_sync_ak_rc), aborting config.xml sync (STATE=NOT_SAVED)"
                fi
            fi
        fi
    fi

    if [ "$_sync_abort" -eq 0 ]; then
        _sync_diff_rc=0
        diff -I '<bcrypt-hash>.*</bcrypt-hash>' -I '<authorizedkeys>.*</authorizedkeys>' -q "$_sync_cmp_base" "$backup_xml_file" >/dev/null 2>&1 || _sync_diff_rc=$?
        case "$_sync_diff_rc" in
            0)
                _cur_post_cmp=$(pfctx_file_hash "$xml_file" || echo "")
                if [ -z "$_cur_post_cmp" ] || [ "$_cur_post_cmp" != "$XML_BASELINE_HASH" ]; then
                    XML_COMMIT_STATE="NOT_SAVED"
                    export XML_COMMIT_STATE
                    command -v pfctx_set_error_class >/dev/null 2>&1 && pfctx_set_error_class "TRANSIENT" "config_concurrent_modification"
                    _sync_fail "concurrent modification of $xml_file detected during comparison, aborting config.xml sync (STATE=NOT_SAVED, backup preserved at $backup_xml_file)"
                else
                    XML_COMMIT_STATE="UNCHANGED"
                    RC_RELOAD_DNS="NO"
                    export XML_COMMIT_STATE RC_RELOAD_DNS
                    rm -f "$backup_xml_file"
                    pfctx_log "INFO" "sync-conf.sh" "UNCHANGED" 0 "No changes in config.xml, backup_xml_file removed"
                fi
                ;;
            1)
                _commit_rc=0
                _ctx_primary_sync=1
                _cfg_commit_file "$backup_xml_file" "$XML_BASELINE_HASH" || _commit_rc=$?
                _ctx_primary_sync=0
                if [ "$_commit_rc" -eq 0 ]; then
                    _sync_prune_old_backups "$backup_xml_file"
                    pfctx_log "INFO" "sync-conf.sh" "CHANGED" 0 "config.xml updated atomically, backup_xml_file saved to $backup_xml_file"
                fi
                ;;
            *)
                XML_COMMIT_STATE="NOT_SAVED"
                export XML_COMMIT_STATE
                _sync_fail "diff failed comparing $_sync_cmp_base and $backup_xml_file (rc=$_sync_diff_rc), aborting config.xml sync (STATE=NOT_SAVED)"
                ;;
        esac
    fi
fi

_PFCTX_COMMIT_BASELINE_HASH="${XML_BASELINE_HASH:-}"
export _PFCTX_COMMIT_BASELINE_HASH
if [ -n "${XML_BASELINE_FILE:-}" ]; then
    rm -f "$XML_BASELINE_FILE" 2>/dev/null || true
fi
unset XML_BASELINE_FILE XML_BASELINE_HASH XML_BASELINE_TRACKED
