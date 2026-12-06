# shellcheck shell=sh disable=SC1091,SC2148,SC2154
# =============================================================================
# Module: reload-iface.sh
# Purpose: Reload pfSense services/interfaces and apply pfctl firewall state
#   only when config.xml was saved/unchanged cleanly without prior errors.
# Inputs:
#   PASSWORD_SYNC_FAILED, XML_SYNC_FAILED, CONTEXT_ERROR, XML_COMMIT_STATE,
#   RC_RELOAD_ALL, RC_RELOAD_IFACE, RC_RELOAD_DNS, PFCTL, PID, LOG, xml_file,
#   PFCTX_MODULES_DIR, PFCTX_PF_PID_FILE (default /var/run/pfctlcontext.pid),
#   PFCTX_PFSENSE_INC_DIR (default /etc/inc), PFCTX_DNS_RELOAD_CMD,
#   PFCTX_DNS_PHP_BIN, PFCTX_DNS_PENDING_FILE (default /var/run/pfcontext.dns.pending),
#   PFCTX_RESOLV_CONF (default /etc/resolv.conf), PFCTX_VAR_ETC_DIR (default /var/etc),
#   PFCTX_REQUIRE_DNS_RELOAD (set to 1 to enforce pfSense PHP API availability).
# Outputs / Exit codes:
#   Sourced by ContextOnly; skips all reloads on prior error flags;
#   sets CONTEXT_ERROR=YES (and skips pfctl switch) if rc.reload_all,
#   restartallwan, pfSense DNS service reload, post-reload DNS verification,
#   or pending marker cleanup returns non-zero; sets CONTEXT_ERROR=YES on
#   pfctl status/toggle/PID errors without writing false success messages.
# Dependencies:
#   etc/context.d/modules/lock.sh (pfctx_pf_status, pfctx_pf_set_state,
#   pfctx_pf_pid_ensure, pfctx_pf_pid_remove, pfctx_log),
#   etc/context.d/modules/net-state.sh (pfctx_dns_pending_check,
#   pfctx_dns_pending_clear, pfctx_dns_verify_applied),
#   /etc/rc.reload_all, pfSsh.php (playback restartallwan), php +
#   /etc/inc/{config.inc,interfaces.inc,gwlb.inc,system.inc,services.inc,service-utils.inc}, pfctl.
# Modified system files:
#   /etc/resolv.conf, /etc/resolvconf.conf (via system_resolvconf_generate),
#   /var/run/pfcontext.dns.pending, /var/run/pfctlcontext.pid, $LOG.
# Side effects:
#   Closes fd 9 (9>&-) before launching external service/daemon commands so
#   /var/run/pfcontext.lock is never inherited by background daemons.
# FreeBSD / pfSense specifics:
#   Uses pfSsh.php playback restartallwan, /etc/rc.reload_all start,
#   system_resolvconf_generate(), services_dnsmasq_configure(false),
#   services_unbound_configure(false) (only when forwarding enabled),
#   is_service_running(), and strict PHP === 0 checks, plus pfctl -d/-e/-s info.
# =============================================================================
if ! command -v pfctx_pf_status >/dev/null 2>&1 || ! command -v pfctx_log >/dev/null 2>&1; then
    for _rl_lcand in "${PFCTX_MODULES_DIR:-}/lock.sh" \
        "$(dirname -- "${RELOAD_IFACE:-/etc/context.d/modules/reload-iface.sh}")/lock.sh" \
        "/etc/context.d/modules/lock.sh" \
        "./etc/context.d/modules/lock.sh"; do
        if [ -r "$_rl_lcand" ]; then
            # shellcheck source=/dev/null
            . "$_rl_lcand"
            break
        fi
    done
    if ! command -v pfctx_log >/dev/null 2>&1 || ! command -v pfctx_pf_status >/dev/null 2>&1; then
        printf 'pfcontext: ERROR: unable to load modules/lock.sh for reload-iface.sh\n' >&2
        CONTEXT_ERROR="YES"
        export CONTEXT_ERROR
        # shellcheck disable=SC2317 # Return when sourced, otherwise exit on a missing lock helper.
        return 1 2>/dev/null || exit 1
    fi
fi
if ! command -v pfctx_dns_pending_clear >/dev/null 2>&1; then
    for _rl_ncand in "${PFCTX_MODULES_DIR:-}/net-state.sh" \
        "$(dirname -- "${RELOAD_IFACE:-/etc/context.d/modules/reload-iface.sh}")/net-state.sh" \
        "/etc/context.d/modules/net-state.sh" \
        "./etc/context.d/modules/net-state.sh"; do
        if [ -r "$_rl_ncand" ]; then
            # shellcheck source=/dev/null
            . "$_rl_ncand"
            break
        fi
    done
    if ! command -v pfctx_dns_pending_clear >/dev/null 2>&1; then
        pfctx_log "ERROR" "reload-iface.sh" "ERROR" 1 "ERROR: unable to load modules/net-state.sh"
        CONTEXT_ERROR="YES"
        export CONTEXT_ERROR
    fi
fi
PFCTX_PF_PID_FILE="${PFCTX_PF_PID_FILE:-/var/run/pfctlcontext.pid}"
if [ "${PASSWORD_SYNC_FAILED:-NO}" = "YES" ] || [ "${XML_SYNC_FAILED:-NO}" = "YES" ] || [ "${CONTEXT_ERROR:-NO}" = "YES" ]; then
    case "${XML_COMMIT_STATE:-}" in
        SAVED_UNVERIFIED|UNKNOWN)
            pfctx_log "ERROR" "reload-iface.sh" "SKIPPED" 1 "ERROR: skipping service and interface reload due to unverified/unknown config.xml state (STATE=${XML_COMMIT_STATE}, PASSWORD_SYNC_FAILED=${PASSWORD_SYNC_FAILED:-NO}, XML_SYNC_FAILED=${XML_SYNC_FAILED:-NO}, CONTEXT_ERROR=${CONTEXT_ERROR:-NO})"
            ;;
        *)
            pfctx_log "ERROR" "reload-iface.sh" "SKIPPED" 1 "ERROR: skipping service and interface reload due to unsaved config.xml (PASSWORD_SYNC_FAILED=${PASSWORD_SYNC_FAILED:-NO}, XML_SYNC_FAILED=${XML_SYNC_FAILED:-NO}, CONTEXT_ERROR=${CONTEXT_ERROR:-NO})"
            ;;
    esac
else
# Clear stale config.cache older than config.xml before pfSense service/interface reload (CE 2.8.1 safety, D-07).
_rl_cfg_cache="${PFCTX_CONFIG_CACHE:-/tmp/config.cache}"
if [ -n "${PFCTX_APPLY_PENDING_FILE:-}" ] && [ -f "$PFCTX_APPLY_PENDING_FILE" ] && [ ! -L "$PFCTX_APPLY_PENDING_FILE" ] \
    && { [ -e "$_rl_cfg_cache" ] || [ -L "$_rl_cfg_cache" ]; }; then
    # mtime is insufficient after a staged rename: cache can be newer than
    # staging while still containing the previous XML generation.
    if [ -L "$_rl_cfg_cache" ] || [ ! -f "$_rl_cfg_cache" ] \
        || ! rm -f "$_rl_cfg_cache" 2>/dev/null || [ -e "$_rl_cfg_cache" ] || [ -L "$_rl_cfg_cache" ]; then
        CONTEXT_ERROR="YES"; export CONTEXT_ERROR
        pfctx_log "ERROR" "reload-iface.sh" "ERROR" 1 "Cannot invalidate config cache for pending apply; refusing reload"
    fi
elif [ -f "$_rl_cfg_cache" ] && [ ! -L "$_rl_cfg_cache" ] && [ -n "${xml_file:-}" ] && [ -f "$xml_file" ] && [ "$xml_file" -nt "$_rl_cfg_cache" ]; then
    rm -f "$_rl_cfg_cache" >/dev/null 2>&1 || true
fi
# Record the current generation for retries even when XML was UNCHANGED or an
# earlier pending generation was superseded by a WebGUI edit.
_rl_ap="${PFCTX_APPLY_PENDING_FILE:-}"
if [ -n "$_rl_ap" ] && { [ -f "$_rl_ap" ] || [ "${RC_RELOAD_ALL:-NO}" = "YES" ] || [ "${RC_RELOAD_IFACE:-NO}" = "YES" ]; }; then
    _rl_ap_h=$(pfctx_file_hash "${xml_file:-/cf/conf/config.xml}" 2>/dev/null || echo "")
    if [ -n "${_ctx_ssh_key_hash:-}" ] && [ "$_rl_ap_h" != "${_ctx_reload_config_hash:-}" ]; then
        pfctx_log "ERROR" "reload-iface.sh" "ERROR" 1 "Config generation changed before completing pending SSH apply"
        pfctx_set_error_class "TRANSIENT" "ssh_apply_input_changed"
        CONTEXT_ERROR="YES"
        export CONTEXT_ERROR
    elif ! pfctx_apply_pending_write "$_rl_ap" "$_rl_ap_h" "${RC_RELOAD_ALL:-NO}" "${RC_RELOAD_IFACE:-NO}" \
        "${_ctx_ssh_key_hash:-}" "$_rl_ap_h"; then
        pfctx_log "ERROR" "reload-iface.sh" "ERROR" 1 "ERROR: failed persisting service apply intent $_rl_ap"
        CONTEXT_ERROR="YES"
        export CONTEXT_ERROR
    fi
fi
# Reload pfSense services (if specified in the context)
if [ "${CONTEXT_ERROR:-NO}" != "YES" ] && [ "${RC_RELOAD_ALL}" = "YES" ]; then
    # Перезагружаем службы pfSense
    _rl_all_rc=0
    _rl_all_out=$(/etc/rc.reload_all start 9>&- 2>&1) || _rl_all_rc=$?
    if [ "$_rl_all_rc" -ne 0 ]; then
        pfctx_log "ERROR" "reload-iface.sh" "ERROR" "$_rl_all_rc" "ERROR: rc.reload_all failed (rc=$_rl_all_rc)${_rl_all_out:+: $_rl_all_out}"
        command -v pfctx_set_error_class >/dev/null 2>&1 && pfctx_set_error_class "TRANSIENT" "service_reload_failed"
        CONTEXT_ERROR="YES"
        export CONTEXT_ERROR
    else
        [ -n "${_rl_all_out:-}" ] && pfctx_log "DEBUG" "reload-iface.sh" "OK" 0 "rc.reload_all: $_rl_all_out"
        pfctx_log "INFO" "reload-iface.sh" "CHANGED" 0 "pfSense services reloaded"
        _rl_wan1_rc=0
        _rl_wan1_out=$(pfSsh.php playback restartallwan 9>&- 2>&1) || _rl_wan1_rc=$?
        if [ "$_rl_wan1_rc" -ne 0 ]; then
            pfctx_log "ERROR" "reload-iface.sh" "ERROR" "$_rl_wan1_rc" "ERROR: restartallwan failed during RC_RELOAD_ALL (rc=$_rl_wan1_rc)${_rl_wan1_out:+: $_rl_wan1_out}"
            command -v pfctx_set_error_class >/dev/null 2>&1 && pfctx_set_error_class "TRANSIENT" "service_reload_failed"
            CONTEXT_ERROR="YES"
            export CONTEXT_ERROR
        else
            [ -n "${_rl_wan1_out:-}" ] && pfctx_log "DEBUG" "reload-iface.sh" "OK" 0 "restartallwan: $_rl_wan1_out"
            pfctx_log "INFO" "reload-iface.sh" "CHANGED" 0 "pfSense services restarted"
            _rl_dp="${PFCTX_DNS_PENDING_FILE:-/var/run/pfcontext.dns.pending}"
            _rl_dp_st=0
            pfctx_dns_pending_check "$_rl_dp" || _rl_dp_st=$?
            if [ "$_rl_dp_st" -eq 1 ]; then
                pfctx_log "ERROR" "reload-iface.sh" "ERROR" 1 "ERROR: invalid DNS pending marker $_rl_dp after RC_RELOAD_ALL"
                command -v pfctx_set_error_class >/dev/null 2>&1 && pfctx_set_error_class "PERMANENT" "invalid_dns_pending_file"
                CONTEXT_ERROR="YES"
                export CONTEXT_ERROR
            elif [ "${RC_RELOAD_DNS:-NO}" = "YES" ] || [ "$_rl_dp_st" -eq 0 ]; then
                if ! pfctx_dns_verify_applied "${xml_file:-/cf/conf/config.xml}" "${PFCTX_RESOLV_CONF:-/etc/resolv.conf}" "${PFCTX_VAR_ETC_DIR:-/var/etc}"; then
                    pfctx_log "ERROR" "reload-iface.sh" "ERROR" 1 "ERROR: post-RC_RELOAD_ALL DNS verification failed; retaining pending marker $_rl_dp"
                    command -v pfctx_set_error_class >/dev/null 2>&1 && pfctx_set_error_class "TRANSIENT" "dns_verify_failed"
                    CONTEXT_ERROR="YES"
                    export CONTEXT_ERROR
                elif [ "$_rl_dp_st" -eq 0 ]; then
                    if ! pfctx_dns_pending_clear "$_rl_dp"; then
                        pfctx_log "ERROR" "reload-iface.sh" "ERROR" 1 "ERROR: failed removing DNS pending marker $_rl_dp after RC_RELOAD_ALL"
                        command -v pfctx_set_error_class >/dev/null 2>&1 && pfctx_set_error_class "TRANSIENT" "dns_pending_clear_failed"
                        CONTEXT_ERROR="YES"
                        export CONTEXT_ERROR
                    fi
                fi
            fi
        fi
    fi
fi
pfctx_log "INFO" "reload-iface.sh" "OK" 0 "RC_RELOAD_IFACE=${RC_RELOAD_IFACE}"

# Reload pfSense interfaces (if specified in the context and not already restarted by RC_RELOAD_ALL)
if [ "${CONTEXT_ERROR:-NO}" != "YES" ] && [ "${RC_RELOAD_IFACE}" = "YES" ] && [ "${RC_RELOAD_ALL:-NO}" != "YES" ]; then
    pfctx_log "INFO" "reload-iface.sh" "OK" 0 "RC_RELOAD_IFACE=${RC_RELOAD_IFACE} (PID=${PID})"

    # Reload pfSense interfaces
    _rl_wan_rc=0
    _rl_wan_out=$(pfSsh.php playback restartallwan 9>&- 2>&1) || _rl_wan_rc=$?
    if [ "$_rl_wan_rc" -ne 0 ]; then
        pfctx_log "ERROR" "reload-iface.sh" "ERROR" "$_rl_wan_rc" "ERROR: restartallwan failed (rc=$_rl_wan_rc)${_rl_wan_out:+: $_rl_wan_out}"
        command -v pfctx_set_error_class >/dev/null 2>&1 && pfctx_set_error_class "TRANSIENT" "service_reload_failed"
        CONTEXT_ERROR="YES"
        export CONTEXT_ERROR
    else
        [ -n "${_rl_wan_out:-}" ] && pfctx_log "DEBUG" "reload-iface.sh" "OK" 0 "restartallwan: $_rl_wan_out"
        pfctx_log "INFO" "reload-iface.sh" "CHANGED" 0 "pfSense services restarted"
    fi
fi

# Clear apply-pending marker once service/interface reloads succeeded cleanly (D-07).
if [ "${CONTEXT_ERROR:-NO}" != "YES" ] && [ -n "$_rl_ap" ] && [ -f "$_rl_ap" ] && [ ! -L "$_rl_ap" ]; then
    _rl_ap_current=$(pfctx_file_hash "${xml_file:-/cf/conf/config.xml}" 2>/dev/null || echo "")
    if [ -z "$_rl_ap_current" ] || [ "$_rl_ap_current" != "$_rl_ap_h" ]; then
        CONTEXT_ERROR="YES"
        export CONTEXT_ERROR
        pfctx_log "ERROR" "reload-iface.sh" "ERROR" 1 "Configuration changed during reload; retaining apply intent $_rl_ap"
    elif [ -n "${_ctx_ssh_key_hash:-}" ]; then
        _ctx_ssh_ready_hash="$_rl_ap_h"
    elif ! rm -f "$_rl_ap" 2>/dev/null || [ -e "$_rl_ap" ]; then
        pfctx_log "ERROR" "reload-iface.sh" "ERROR" 1 "ERROR: failed removing apply pending marker $_rl_ap"
        command -v pfctx_set_error_class >/dev/null 2>&1 && pfctx_set_error_class "TRANSIENT" "apply_pending_clear_failed"
        CONTEXT_ERROR="YES"
        export CONTEXT_ERROR
    fi
fi

_rl_resolve_exec() {
    _rre_bin="${1:-}"
    [ -n "$_rre_bin" ] || return 1
    case "$_rre_bin" in
        */*)
            [ -x "$_rre_bin" ] && { printf '%s' "$_rre_bin"; return 0; }
            ;;
        *)
            _rre_res=$(command -v "$_rre_bin" 2>/dev/null) || return 1
            [ -n "$_rre_res" ] && [ -x "$_rre_res" ] && { printf '%s' "$_rre_res"; return 0; }
            ;;
    esac
    return 1
}

# Synchronize pfSense DNS services / resolv.conf ONLY when config.xml <dnsserver> changed or retry is pending (and RC_RELOAD_ALL did not already run)
if [ "${CONTEXT_ERROR:-NO}" != "YES" ] && [ "${RC_RELOAD_DNS:-NO}" = "YES" ] && [ "${RC_RELOAD_ALL:-NO}" != "YES" ]; then
    _rl_dns_rc=0
    _rl_dns_reason="dns_reload_failed"
    _rl_dns_executed=0
    _rl_inc="${PFCTX_PFSENSE_INC_DIR:-/etc/inc}"
    _rl_dp="${PFCTX_DNS_PENDING_FILE:-/var/run/pfcontext.dns.pending}"
    _rl_dp_st=0
    pfctx_dns_pending_check "$_rl_dp" || _rl_dp_st=$?
    if [ "$_rl_dp_st" -eq 1 ]; then
        pfctx_log "ERROR" "reload-iface.sh" "ERROR" 1 "ERROR: invalid DNS pending marker $_rl_dp before DNS reload"
        command -v pfctx_set_error_class >/dev/null 2>&1 && pfctx_set_error_class "PERMANENT" "invalid_dns_pending_file"
        CONTEXT_ERROR="YES"
        export CONTEXT_ERROR
    elif [ -n "${PFCTX_DNS_RELOAD_CMD:-}" ]; then
        if ! _rl_cmd_resolved=$(_rl_resolve_exec "$PFCTX_DNS_RELOAD_CMD"); then
            pfctx_log "ERROR" "reload-iface.sh" "ERROR" 1 "ERROR: PFCTX_DNS_RELOAD_CMD is not executable ($PFCTX_DNS_RELOAD_CMD)"
            _rl_dns_rc=1
        else
            _rl_dns_executed=1
            _rl_dns_out=$("$_rl_cmd_resolved" "${xml_file:-/cf/conf/config.xml}" 9>&- 2>&1) || _rl_dns_rc=$?
            [ -n "${_rl_dns_out:-}" ] && pfctx_log "DEBUG" "reload-iface.sh" "OK" "$_rl_dns_rc" "DNS reload command: $_rl_dns_out"
        fi
    else
        _rl_strict_pfsense=0
        if [ "$_rl_inc" != "/etc/inc" ] || [ -e "$_rl_inc" ] || [ -e /etc/version ] \
            || [ "$(uname -s 2>/dev/null || echo "")" = "FreeBSD" ] \
            || [ "${PFCTX_REQUIRE_DNS_RELOAD:-0}" = "1" ]; then
            _rl_strict_pfsense=1
        fi
        if [ "$_rl_strict_pfsense" -eq 1 ]; then
            _rl_missing_inc=""
            if [ ! -d "$_rl_inc" ] || [ ! -r "$_rl_inc" ]; then
                _rl_missing_inc="inc_dir_missing"
            else
                for _rl_mod in config.inc interfaces.inc gwlb.inc system.inc services.inc service-utils.inc; do
                    if [ ! -r "${_rl_inc}/${_rl_mod}" ]; then
                        _rl_missing_inc="${_rl_missing_inc}${_rl_missing_inc:+ }${_rl_mod}"
                    fi
                done
            fi
            if [ -n "$_rl_missing_inc" ]; then
                pfctx_log "ERROR" "reload-iface.sh" "ERROR" 1 "ERROR: missing required pfSense PHP include(s) in ${_rl_inc}: ${_rl_missing_inc}"
                _rl_dns_rc=1
            else
                _rl_php=""
                if [ -n "${PFCTX_DNS_PHP_BIN:-}" ]; then
                    _rl_php=$(_rl_resolve_exec "$PFCTX_DNS_PHP_BIN") || _rl_php=""
                else
                    _rl_php=$(_rl_resolve_exec /usr/local/bin/php || _rl_resolve_exec php) || _rl_php=""
                fi
                if [ -n "$_rl_php" ]; then
                    _rl_dns_executed=1
                    # shellcheck disable=SC2016 # PHP expands its own variables.
                    _rl_dns_out=$("$_rl_php" -r '
                        $inc = rtrim($argv[1], "/");
                        set_include_path($inc . PATH_SEPARATOR . get_include_path());
                        foreach (["config.inc", "interfaces.inc", "gwlb.inc", "system.inc", "services.inc", "service-utils.inc"] as $mod) {
                            require_once($mod);
                        }
                        foreach (["config_path_enabled", "system_resolvconf_generate", "services_dnsmasq_configure", "services_unbound_configure", "is_service_running"] as $fn) {
                            if (!function_exists($fn)) {
                                fwrite(STDERR, "pfcontext: missing required pfSense DNS API function: $fn\n");
                                exit(2);
                            }
                        }
                        $failed = false;
                        $r_res = system_resolvconf_generate();
                        if ($r_res !== 0) {
                            fwrite(STDERR, "pfcontext: system_resolvconf_generate() returned non-zero/invalid status: " . var_export($r_res, true) . "\n");
                            $failed = true;
                        } elseif (config_path_enabled("dnsmasq") && !config_path_enabled("dnsmasq", "no_system_dns")) {
                            $r_dm = services_dnsmasq_configure(false);
                            if ($r_dm !== 0) {
                                fwrite(STDERR, "pfcontext: services_dnsmasq_configure(false) returned non-zero/invalid status: " . var_export($r_dm, true) . "\n");
                                $failed = true;
                            } else {
                                $dm_up = false;
                                for ($i = 0; $i < 3; $i++) {
                                    if (is_service_running("dnsmasq") === true) {
                                        $dm_up = true;
                                        break;
                                    }
                                    usleep(100000);
                                }
                                if (!$dm_up) {
                                    fwrite(STDERR, "pfcontext: dnsmasq service failed to stay running after services_dnsmasq_configure(false)\n");
                                    $failed = true;
                                }
                            }
                        } elseif (config_path_enabled("unbound") && config_path_enabled("unbound", "forwarding")) {
                            $r_ub = services_unbound_configure(false);
                            if ($r_ub !== 0) {
                                fwrite(STDERR, "pfcontext: services_unbound_configure(false) returned non-zero/invalid status: " . var_export($r_ub, true) . "\n");
                                $failed = true;
                            } elseif (is_service_running("unbound") !== true) {
                                fwrite(STDERR, "pfcontext: unbound service is not running after services_unbound_configure(false)\n");
                                $failed = true;
                            }
                        }
                        exit($failed ? 1 : 0);
                    ' "$_rl_inc" 9>&- 2>&1) || _rl_dns_rc=$?
                    if [ "$_rl_dns_rc" -ne 0 ] && [ -n "${_rl_dns_out:-}" ]; then
                        pfctx_log "ERROR" "reload-iface.sh" "ERROR" "$_rl_dns_rc" "$_rl_dns_out"
                    elif [ -n "${_rl_dns_out:-}" ]; then
                        pfctx_log "DEBUG" "reload-iface.sh" "OK" 0 "$_rl_dns_out"
                    fi
                else
                    pfctx_log "ERROR" "reload-iface.sh" "ERROR" 1 "ERROR: PHP binary not found or not executable for pfSense DNS reload"
                    _rl_dns_rc=1
                fi
            fi
        else
            pfctx_log "WARN" "reload-iface.sh" "SKIPPED" 0 "WARN: pfSense DNS service reload unavailable in non-pfSense environment (${_rl_inc} absent)"
        fi
    fi
    if [ "${CONTEXT_ERROR:-NO}" != "YES" ]; then
        if [ "$_rl_dns_rc" -eq 0 ]; then
            if ! pfctx_dns_verify_applied "${xml_file:-/cf/conf/config.xml}" "${PFCTX_RESOLV_CONF:-/etc/resolv.conf}" "${PFCTX_VAR_ETC_DIR:-/var/etc}"; then
                _rl_dns_rc=1
                _rl_dns_reason="dns_verify_failed"
            fi
        fi
        if [ "$_rl_dns_rc" -ne 0 ]; then
            pfctx_log "ERROR" "reload-iface.sh" "ERROR" "$_rl_dns_rc" "ERROR: pfSense DNS service reload failed (reason=$_rl_dns_reason, rc=$_rl_dns_rc)"
            command -v pfctx_set_error_class >/dev/null 2>&1 && pfctx_set_error_class "TRANSIENT" "$_rl_dns_reason"
            CONTEXT_ERROR="YES"
            export CONTEXT_ERROR
        else
            if ! pfctx_dns_pending_clear "$_rl_dp"; then
                pfctx_log "ERROR" "reload-iface.sh" "ERROR" 1 "ERROR: failed removing DNS pending marker $_rl_dp"
                command -v pfctx_set_error_class >/dev/null 2>&1 && pfctx_set_error_class "TRANSIENT" "dns_pending_clear_failed"
                CONTEXT_ERROR="YES"
                export CONTEXT_ERROR
            elif [ "$_rl_dns_executed" -eq 1 ]; then
                pfctx_log "INFO" "reload-iface.sh" "CHANGED" 0 "pfSense DNS services synchronized"
            fi
        fi
    fi
fi

# disable/enable the pfSense firewall (pfctl) — NEVER toggle PF if service/WAN reload failed
pfctx_log "INFO" "reload-iface.sh" "OK" 0 "pfSense firewall switch = ${PFCTL:-}"
if [ "${CONTEXT_ERROR:-NO}" != "YES" ] && [ -n "${PFCTL:-}" ]; then
    _lc_pfctl=$(printf '%s' "${PFCTL}" | tr '[:upper:]' '[:lower:]')
    case "$_lc_pfctl" in
        no|0)
            _rl_pf_cur=""
            if ! _rl_pf_cur=$(pfctx_pf_status); then
                pfctx_log "ERROR" "reload-iface.sh" "ERROR" 1 "ERROR: failed to query pf firewall status via pfctl -s info"
                command -v pfctx_set_error_class >/dev/null 2>&1 && pfctx_set_error_class "TRANSIENT" "pfctl_status_failed"
                CONTEXT_ERROR="YES"
                export CONTEXT_ERROR
            elif [ -L "$PFCTX_PF_PID_FILE" ] || { [ -e "$PFCTX_PF_PID_FILE" ] && [ ! -f "$PFCTX_PF_PID_FILE" ]; }; then
                # Refuse unsafe marker path BEFORE mutating kernel PF state (D-06).
                pfctx_log "ERROR" "reload-iface.sh" "ERROR" 1 "ERROR: refusing symlink or non-regular pid file $PFCTX_PF_PID_FILE before disabling pf"
                command -v pfctx_set_error_class >/dev/null 2>&1 && pfctx_set_error_class "TRANSIENT" "pfctl_pid_write_failed"
                CONTEXT_ERROR="YES"
                export CONTEXT_ERROR
            else
                # Write-ahead DISABLE intent closes crash window between pfctl -d and creating pfctlcontext.pid (D-06).
                _rl_pf_intent="${PFCTX_PF_PID_FILE}.intent"
                _rl_pf_intent_written=0
                if [ ! -e "$PFCTX_PF_PID_FILE" ] && [ ! -L "$_rl_pf_intent" ] && [ ! -d "$_rl_pf_intent" ]; then
                    if printf 'DISABLE\n' > "$_rl_pf_intent" 2>/dev/null; then
                        _rl_pf_intent_written=1
                    fi
                fi
                _rl_pf_toggled=0
                if [ "$_rl_pf_cur" = "ENABLED" ]; then
                    if pfctx_pf_set_state "DISABLED"; then
                        _rl_pf_toggled=1
                    else
                        [ "$_rl_pf_intent_written" -eq 1 ] && rm -f "$_rl_pf_intent" 2>/dev/null || true
                        pfctx_log "ERROR" "reload-iface.sh" "ERROR" "${_pfctx_pf_last_rc:-1}" "ERROR: failed disabling pf firewall (rc=${_pfctx_pf_last_rc:-1}, actual=${_pfctx_pf_last_state:-UNKNOWN})"
                        command -v pfctx_set_error_class >/dev/null 2>&1 && pfctx_set_error_class "TRANSIENT" "pfctl_disable_failed"
                        CONTEXT_ERROR="YES"
                        export CONTEXT_ERROR
                    fi
                else
                    pfctx_log "INFO" "reload-iface.sh" "UNCHANGED" 0 "pfSense firewall already disabled (pf not enabled)"
                fi
                if [ "${CONTEXT_ERROR:-NO}" != "YES" ]; then
                    _rl_pid_rc=0
                    pfctx_pf_pid_ensure "$PFCTX_PF_PID_FILE" || _rl_pid_rc=$?
                    if [ "$_rl_pid_rc" -eq 0 ]; then
                        [ -f "$_rl_pf_intent" ] && [ ! -L "$_rl_pf_intent" ] && rm -f "$_rl_pf_intent" 2>/dev/null || true
                        [ "$_rl_pf_toggled" -eq 1 ] && pfctx_log "INFO" "reload-iface.sh" "CHANGED" 0 "pfSense firewall disabled"
                        pfctx_log "INFO" "reload-iface.sh" "CHANGED" 0 "Created pid file: $PFCTX_PF_PID_FILE"
                    elif [ "$_rl_pid_rc" -eq 2 ]; then
                        [ -f "$_rl_pf_intent" ] && [ ! -L "$_rl_pf_intent" ] && rm -f "$_rl_pf_intent" 2>/dev/null || true
                        [ "$_rl_pf_toggled" -eq 1 ] && pfctx_log "INFO" "reload-iface.sh" "CHANGED" 0 "pfSense firewall disabled"
                    else
                        # Roll back kernel PF to ENABLED if we just disabled it and cannot persist watchdog marker (D-06).
                        if [ "$_rl_pf_toggled" -eq 1 ]; then
                            if pfctx_pf_set_state "ENABLED"; then
                                [ "$_rl_pf_intent_written" -eq 1 ] && rm -f "$_rl_pf_intent" 2>/dev/null || true
                                pfctx_log "WARN" "reload-iface.sh" "RECOVERED" 0 "Rolled back pf firewall to ENABLED after pid file write failure"
                            else
                                pfctx_log "ERROR" "reload-iface.sh" "ERROR" "${_pfctx_pf_last_rc:-1}" "ERROR: failed rolling back pf firewall to ENABLED after pid file write failure"
                            fi
                        else
                            [ "$_rl_pf_intent_written" -eq 1 ] && rm -f "$_rl_pf_intent" 2>/dev/null || true
                        fi
                        pfctx_log "ERROR" "reload-iface.sh" "ERROR" 1 "ERROR: failed creating pid file $PFCTX_PF_PID_FILE (symlink or write error)"
                        command -v pfctx_set_error_class >/dev/null 2>&1 && pfctx_set_error_class "TRANSIENT" "pfctl_pid_write_failed"
                        CONTEXT_ERROR="YES"
                        export CONTEXT_ERROR
                    fi
                fi
            fi
            ;;
        yes|1)
            _rl_pf_cur=""
            if ! _rl_pf_cur=$(pfctx_pf_status); then
                pfctx_log "ERROR" "reload-iface.sh" "ERROR" 1 "ERROR: failed to query pf firewall status via pfctl -s info"
                command -v pfctx_set_error_class >/dev/null 2>&1 && pfctx_set_error_class "TRANSIENT" "pfctl_status_failed"
                CONTEXT_ERROR="YES"
                export CONTEXT_ERROR
            elif [ -d "$PFCTX_PF_PID_FILE" ] && [ ! -L "$PFCTX_PF_PID_FILE" ]; then
                # Refuse directory at marker path BEFORE mutating kernel PF state (D-06).
                pfctx_log "ERROR" "reload-iface.sh" "ERROR" 1 "ERROR: refusing directory at pid file $PFCTX_PF_PID_FILE before enabling pf"
                command -v pfctx_set_error_class >/dev/null 2>&1 && pfctx_set_error_class "TRANSIENT" "pfctl_pid_remove_failed"
                CONTEXT_ERROR="YES"
                export CONTEXT_ERROR
            else
                # Write-ahead ENABLE intent closes crash window between pfctl -e and rm pfctlcontext.pid (D-06).
                _rl_pf_intent="${PFCTX_PF_PID_FILE}.intent"
                _rl_pf_intent_written=0
                if [ -e "$PFCTX_PF_PID_FILE" ] && [ ! -L "$_rl_pf_intent" ] && [ ! -d "$_rl_pf_intent" ]; then
                    if printf 'ENABLE\n' > "$_rl_pf_intent" 2>/dev/null; then
                        _rl_pf_intent_written=1
                    fi
                fi
                # Enable kernel PF FIRST (under PFCTX_RUN_LOCK); remove watchdog marker ONLY after confirmed ENABLED (D-06).
                if [ "$_rl_pf_cur" = "DISABLED" ]; then
                    pfctx_log "INFO" "reload-iface.sh" "OK" 0 "pfSense firewall was disabled, enabling now '${PFCTL}'"
                    if pfctx_pf_set_state "ENABLED"; then
                        pfctx_log "INFO" "reload-iface.sh" "CHANGED" 0 "pfSense firewall enabled"
                    else
                        [ "$_rl_pf_intent_written" -eq 1 ] && rm -f "$_rl_pf_intent" 2>/dev/null || true
                        pfctx_log "ERROR" "reload-iface.sh" "ERROR" "${_pfctx_pf_last_rc:-1}" "ERROR: failed enabling pf firewall (rc=${_pfctx_pf_last_rc:-1}, actual=${_pfctx_pf_last_state:-UNKNOWN})"
                        command -v pfctx_set_error_class >/dev/null 2>&1 && pfctx_set_error_class "TRANSIENT" "pfctl_enable_failed"
                        CONTEXT_ERROR="YES"
                        export CONTEXT_ERROR
                    fi
                fi
                if [ "${CONTEXT_ERROR:-NO}" != "YES" ]; then
                    _rl_rm_rc=0
                    pfctx_pf_pid_remove "$PFCTX_PF_PID_FILE" || _rl_rm_rc=$?
                    if [ "$_rl_rm_rc" -eq 0 ]; then
                        rm -f "$_rl_pf_intent" 2>/dev/null || true
                        if [ "$_rl_pf_cur" = "DISABLED" ]; then
                            pfctx_log "INFO" "reload-iface.sh" "CHANGED" 0 "Removed pid file: $PFCTX_PF_PID_FILE"
                        else
                            pfctx_log "INFO" "reload-iface.sh" "CHANGED" 0 "Removed stale pid file: $PFCTX_PF_PID_FILE (pf already enabled)"
                        fi
                    elif [ "$_rl_rm_rc" -eq 2 ]; then
                        rm -f "$_rl_pf_intent" 2>/dev/null || true
                    elif [ "$_rl_rm_rc" -eq 1 ]; then
                        pfctx_log "ERROR" "reload-iface.sh" "ERROR" 1 "ERROR: failed removing pid file $PFCTX_PF_PID_FILE"
                        command -v pfctx_set_error_class >/dev/null 2>&1 && pfctx_set_error_class "TRANSIENT" "pfctl_pid_remove_failed"
                        CONTEXT_ERROR="YES"
                        export CONTEXT_ERROR
                    fi
                fi
            fi
            ;;
        *)
            pfctx_log "INFO" "reload-iface.sh" "UNCHANGED" 0 "pfSense firewall state unchanged (PFCTL=$_lc_pfctl)"
            ;;
    esac
fi
fi
