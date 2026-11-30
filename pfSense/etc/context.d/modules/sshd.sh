# shellcheck shell=sh disable=SC2154
# SC2154: xml_file and the status flags are set by the sourcing ContextOnly.
# =============================================================================
# Module: sshd.sh
# Purpose: Apply the context variable SSH_ENABLE (YES/1 or NO/0, case-insensitive) to
#   Secure Shell through the pfSense playback script pfctxSshd. Unset or empty: SSH is
#   not touched. Nothing is done when the configuration and the listener already match.
# Inputs: SSH_ENABLE, xml_file, PFCTX_SSHD_PID (default /var/run/sshd.pid).
# Outputs / Exit codes: sourced module; sets CONTEXT_ERROR=YES on failure (retried).
# Dependencies: lock.sh (pfctx_log, pfctx_xml_count, pfctx_set_error_class), pfSsh.php.
# Modified system files: /cf/conf/config.xml (by pfSense write_config).
# Side effects: starts or stops sshd and reloads the packet filter.
# =============================================================================
_sd_want=$(printf '%s' "${SSH_ENABLE:-}" | tr -d "\"'[:space:]" | tr '[:upper:]' '[:lower:]')
case "$_sd_want" in
    '') ;;
    yes|1) _sd_want="enable" ;;
    no|0) _sd_want="disable" ;;
    *)
        pfctx_log "WARN" "sshd.sh" "SKIPPED" 0 "Unrecognized SSH_ENABLE value '$SSH_ENABLE'; Secure Shell is not changed"
        _sd_want=""
        ;;
esac

if [ -n "$_sd_want" ]; then
    if [ "${PASSWORD_SYNC_FAILED:-NO}" = "YES" ] || [ "${XML_SYNC_FAILED:-NO}" = "YES" ] || [ "${CONTEXT_ERROR:-NO}" = "YES" ]; then
        pfctx_log "ERROR" "sshd.sh" "SKIPPED" 1 "Skipping Secure Shell change due to previous errors"
    else
        _sd_pidf="${PFCTX_SSHD_PID:-/var/run/sshd.pid}"
        _sd_running=0
        if [ -f "$_sd_pidf" ]; then
            _sd_pid=$(tr -cd '0-9' < "$_sd_pidf" 2>/dev/null || echo "")
            [ -n "$_sd_pid" ] && kill -0 "$_sd_pid" 2>/dev/null && _sd_running=1
        fi
        _sd_have="unknown"
        if _sd_cnt=$(pfctx_xml_count "//system/ssh/enable" "$xml_file"); then
            _sd_have="disable"
            [ "$_sd_cnt" -gt 0 ] && _sd_have="enable"
        fi
        if { [ "$_sd_want" = "enable" ] && [ "$_sd_have" = "enable" ] && [ "$_sd_running" -eq 1 ]; } \
            || { [ "$_sd_want" = "disable" ] && [ "$_sd_have" = "disable" ] && [ "$_sd_running" -eq 0 ]; }; then
            pfctx_log "INFO" "sshd.sh" "UNCHANGED" 0 "Secure Shell already matches SSH_ENABLE (${_sd_want})"
        else
            _sd_rc=0
            _sd_out=$(PFCTX_SSHD_WANT="$_sd_want" PFCTX_SSHD_PID="$_sd_pidf" pfSsh.php playback pfctxSshd 9>&- 2>&1) || _sd_rc=$?
            case "$_sd_out" in
                *PFCTX_SSHD:ok*)
                    pfctx_log "INFO" "sshd.sh" "CHANGED" 0 "Secure Shell set to ${_sd_want} (SSH_ENABLE)"
                    ;;
                *)
                    CONTEXT_ERROR="YES"; export CONTEXT_ERROR
                    pfctx_set_error_class "TRANSIENT" "sshd_apply_failed"
                    pfctx_log "ERROR" "sshd.sh" "ERROR" "$_sd_rc" "Failed to ${_sd_want} SSH through pfSsh.php playback pfctxSshd"
                    ;;
            esac
        fi
    fi
fi
