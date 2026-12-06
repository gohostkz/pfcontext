# shellcheck shell=sh disable=SC2154
# Note: SC2154 disabled because this sourced module reads shared ContextOnly
# runtime variables (xml_file, backup_xml_file) assigned by the caller.
# =============================================================================
# Module: pfctl.sh
# Purpose: Reconcile WAN blockpriv/blockbogons flags in $backup_xml_file and
#   compare normalized //interfaces XML checksums against $xml_file to decide
#   whether RC_RELOAD_IFACE=YES is required.
# Inputs:
#   xml_file, backup_xml_file, LOG, PFCTX_MODULES_DIR,
#   BLOCK_PRIVATE_NETWORKS (default YES), BLOCK_BOGON_NETWORKS (default YES),
#   RC_RELOAD_IFACE, XML_SYNC_FAILED, CONTEXT_ERROR.
# Outputs / Exit codes:
#   Sourced module; sets RC_RELOAD_IFACE=YES when //interfaces differs from
#   $xml_file (preserving prior YES), or resets RC_RELOAD_IFACE=NO and sets
#   XML_SYNC_FAILED=YES / CONTEXT_ERROR=YES on validation or XML errors.
# Dependencies:
#   etc/context.d/modules/lock.sh (pfctx_xml_count, pfctx_log), xml (xmlstarlet),
#   md5 (FreeBSD) or md5sum (Linux), tr.
# Modified system files:
#   $backup_xml_file (WAN blockpriv/blockbogons), $LOG.
# Side effects:
#   None on live PF state (handled later by reload-iface.sh).
# FreeBSD / pfSense specifics:
#   Targets only //interfaces/wan (never creates missing wan or touches lan/opt*).
# =============================================================================

if ! command -v pfctx_xml_count >/dev/null 2>&1 || ! command -v pfctx_log >/dev/null 2>&1; then
    for _pf_lcand in "${PFCTX_MODULES_DIR:-}/lock.sh" \
        "$(dirname -- "${PFCTL_MOD:-/etc/context.d/modules/pfctl.sh}")/lock.sh" \
        "/etc/context.d/modules/lock.sh" \
        "./etc/context.d/modules/lock.sh"; do
        if [ -r "$_pf_lcand" ]; then
            # shellcheck source=/dev/null
            . "$_pf_lcand"
            break
        fi
    done
    if ! command -v pfctx_log >/dev/null 2>&1 || ! command -v pfctx_xml_count >/dev/null 2>&1; then
        printf 'pfcontext: ERROR: unable to load modules/lock.sh for pfctl.sh\n' >&2
        # shellcheck disable=SC2317 # Return when sourced, otherwise exit on a missing lock helper.
        return 1 2>/dev/null || exit 1
    fi
fi

_pfctl_target_if="wan"

# Calculate a whitespace-normalized MD5 digest of the //interfaces section in XML file $1.
# Args: $1 - XML file path. Output: 32-char hex MD5 on stdout. Returns: 0 on success, 1 on failure.
_pfctl_iface_hash() {
    _pfctl_hfile="$1"
    _pfctl_raw=""
    _pfctl_fmt=""
    _pfctl_compact=""
    _pfctl_md5=""
    _pfctl_raw=$(xml sel -t -c "//interfaces" "$_pfctl_hfile" 2>/dev/null) || return 1
    [ -n "$_pfctl_raw" ] || return 1
    _pfctl_fmt=$(printf '%s' "$_pfctl_raw" | xml fo -n 2>/dev/null) || return 1
    [ -n "$_pfctl_fmt" ] || return 1
    _pfctl_compact=$(printf '%s' "$_pfctl_fmt" | tr -d '\n') || return 1
    if command -v md5 >/dev/null 2>&1; then
        _pfctl_md5=$(printf '%s' "$_pfctl_compact" | md5 2>/dev/null) || return 1
    elif command -v md5sum >/dev/null 2>&1; then
        _pfctl_md5=$(printf '%s' "$_pfctl_compact" | md5sum 2>/dev/null) || return 1
        _pfctl_md5=${_pfctl_md5%%[[:space:]]*}
    else
        return 1
    fi
    case "$_pfctl_md5" in
        [0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F])
            ;;
        *)
            return 1
            ;;
    esac
    printf '%s' "$_pfctl_md5"
}

# Reconcile a single boolean XML flag element (<blockpriv/> or <blockbogons/>) on //interfaces/$_pfctl_target_if.
# Args: $1 - element tag name, $2 - desired value (YES|NO), $3 - context variable label. Returns: 0 on success, 1 on error.
_pfctl_reconcile_flag() {
    _pfctl_tag="$1"
    _pfctl_want="$2"
    _pfctl_var="$3"
    _pfctl_xpath="//interfaces/$_pfctl_target_if/$_pfctl_tag"
    _pfctl_cur_cnt=""

    if ! _pfctl_cur_cnt=$(pfctx_xml_count "$_pfctl_xpath" "$backup_xml_file"); then
        pfctx_log "ERROR" "pfctl.sh" "ERROR" 1 "ERROR: failed to read $_pfctl_tag count from $backup_xml_file"
        return 1
    fi

    case "$_pfctl_want" in
        YES)
            if [ "$_pfctl_cur_cnt" -eq 1 ]; then
                pfctx_log "INFO" "pfctl.sh" "UNCHANGED" 0 "$_pfctl_var ($_pfctl_want) already configured as single <$_pfctl_tag/> on $_pfctl_target_if"
                return 0
            elif [ "$_pfctl_cur_cnt" -eq 0 ]; then
                if ! xml ed -L -s "//interfaces/$_pfctl_target_if" -t elem -n "$_pfctl_tag" -v "" "$backup_xml_file" >/dev/null 2>&1; then
                    pfctx_log "ERROR" "pfctl.sh" "ERROR" 1 "ERROR: xml ed failed adding <$_pfctl_tag/> to $_pfctl_target_if"
                    return 1
                fi
            else
                if ! xml ed -L -d "$_pfctl_xpath" -s "//interfaces/$_pfctl_target_if" -t elem -n "$_pfctl_tag" -v "" "$backup_xml_file" >/dev/null 2>&1; then
                    pfctx_log "ERROR" "pfctl.sh" "ERROR" 1 "ERROR: xml ed failed deduplicating <$_pfctl_tag/> on $_pfctl_target_if"
                    return 1
                fi
            fi
            _pfctl_post_cnt=""
            if ! _pfctl_post_cnt=$(pfctx_xml_count "$_pfctl_xpath" "$backup_xml_file") || [ "$_pfctl_post_cnt" -ne 1 ]; then
                pfctx_log "ERROR" "pfctl.sh" "ERROR" 1 "ERROR: post-write verification failed for <$_pfctl_tag/> on $_pfctl_target_if (count=${_pfctl_post_cnt:-err})"
                return 1
            fi
            pfctx_log "INFO" "pfctl.sh" "CHANGED" 0 "$_pfctl_var ($_pfctl_want) applied to $_pfctl_target_if (count=$_pfctl_post_cnt)"
            ;;
        NO)
            if [ "$_pfctl_cur_cnt" -eq 0 ]; then
                pfctx_log "INFO" "pfctl.sh" "UNCHANGED" 0 "No $_pfctl_var ($_pfctl_want), <$_pfctl_tag/> already absent on $_pfctl_target_if"
                return 0
            fi
            if ! xml ed -L -d "$_pfctl_xpath" "$backup_xml_file" >/dev/null 2>&1; then
                pfctx_log "ERROR" "pfctl.sh" "ERROR" 1 "ERROR: xml ed failed removing <$_pfctl_tag/> from $_pfctl_target_if"
                return 1
            fi
            _pfctl_post_cnt=""
            if ! _pfctl_post_cnt=$(pfctx_xml_count "$_pfctl_xpath" "$backup_xml_file") || [ "$_pfctl_post_cnt" -ne 0 ]; then
                pfctx_log "ERROR" "pfctl.sh" "ERROR" 1 "ERROR: post-delete verification failed for <$_pfctl_tag/> on $_pfctl_target_if (count=${_pfctl_post_cnt:-err})"
                return 1
            fi
            pfctx_log "INFO" "pfctl.sh" "CHANGED" 0 "No $_pfctl_var ($_pfctl_want), removed <$_pfctl_tag/> from $_pfctl_target_if"
            ;;
    esac
    return 0
}

_pfctl_priv_val="${BLOCK_PRIVATE_NETWORKS:-}"
[ -n "$_pfctl_priv_val" ] || _pfctl_priv_val="YES"
_pfctl_bogon_val="${BLOCK_BOGON_NETWORKS:-}"
[ -n "$_pfctl_bogon_val" ] || _pfctl_bogon_val="YES"

_pfctl_valid=1
case "$_pfctl_priv_val" in
    YES|NO) ;;
    *)
        pfctx_log "ERROR" "pfctl.sh" "ERROR" 1 "ERROR: invalid BLOCK_PRIVATE_NETWORKS value '$_pfctl_priv_val' (expected YES or NO)"
        _pfctl_valid=0
        ;;
esac
case "$_pfctl_bogon_val" in
    YES|NO) ;;
    *)
        pfctx_log "ERROR" "pfctl.sh" "ERROR" 1 "ERROR: invalid BLOCK_BOGON_NETWORKS value '$_pfctl_bogon_val' (expected YES or NO)"
        _pfctl_valid=0
        ;;
esac

if [ "$_pfctl_valid" -ne 1 ]; then
    XML_SYNC_FAILED="YES"
    CONTEXT_ERROR="YES"
    export XML_SYNC_FAILED CONTEXT_ERROR
else
    _pfctl_wan_cnt=""
    if ! _pfctl_wan_cnt=$(pfctx_xml_count "//interfaces/$_pfctl_target_if" "$backup_xml_file"); then
        pfctx_log "ERROR" "pfctl.sh" "ERROR" 1 "ERROR: failed to verify target interface $_pfctl_target_if in $backup_xml_file"
        XML_SYNC_FAILED="YES"
        CONTEXT_ERROR="YES"
        export XML_SYNC_FAILED CONTEXT_ERROR
    elif [ "$_pfctl_wan_cnt" -gt 1 ]; then
        pfctx_log "ERROR" "pfctl.sh" "ERROR" 1 "ERROR: ambiguous target interface $_pfctl_target_if in $backup_xml_file (count=$_pfctl_wan_cnt)"
        XML_SYNC_FAILED="YES"
        CONTEXT_ERROR="YES"
        export XML_SYNC_FAILED CONTEXT_ERROR
    elif [ "$_pfctl_wan_cnt" -eq 0 ]; then
        pfctx_log "WARN" "pfctl.sh" "SKIPPED" 0 "WARNING: target interface $_pfctl_target_if not found in $backup_xml_file, skipping blockpriv/blockbogons"
    else
        if ! _pfctl_reconcile_flag "blockpriv" "$_pfctl_priv_val" "BLOCK_PRIVATE_NETWORKS"; then
            XML_SYNC_FAILED="YES"
            CONTEXT_ERROR="YES"
            export XML_SYNC_FAILED CONTEXT_ERROR
        elif ! _pfctl_reconcile_flag "blockbogons" "$_pfctl_bogon_val" "BLOCK_BOGON_NETWORKS"; then
            XML_SYNC_FAILED="YES"
            CONTEXT_ERROR="YES"
            export XML_SYNC_FAILED CONTEXT_ERROR
        fi
    fi
fi

# If there are changes in the interfaces section, set the flag to reload interfaces
# RC_RELOAD_IFACE=YES|NO
if [ "${XML_SYNC_FAILED:-NO}" != "YES" ]; then
    hash1=""
    hash2=""
    if ! hash1=$(_pfctl_iface_hash "$xml_file"); then
        pfctx_log "ERROR" "pfctl.sh" "ERROR" 1 "ERROR: failed to calculate interfaces checksum for $xml_file"
        XML_SYNC_FAILED="YES"
        CONTEXT_ERROR="YES"
        RC_RELOAD_IFACE="NO"
        export XML_SYNC_FAILED CONTEXT_ERROR RC_RELOAD_IFACE
    elif ! hash2=$(_pfctl_iface_hash "$backup_xml_file"); then
        pfctx_log "ERROR" "pfctl.sh" "ERROR" 1 "ERROR: failed to calculate interfaces checksum for $backup_xml_file"
        XML_SYNC_FAILED="YES"
        CONTEXT_ERROR="YES"
        RC_RELOAD_IFACE="NO"
        export XML_SYNC_FAILED CONTEXT_ERROR RC_RELOAD_IFACE
    elif [ "$hash1" != "$hash2" ]; then
        export RC_RELOAD_IFACE="YES"
        pfctx_log "INFO" "pfctl.sh" "CHANGED" 0 "Interfaces section changed, need to reload interfaces set RC_RELOAD_IFACE=YES (old_hash=$hash1, new_hash=$hash2)"
    else
        pfctx_log "INFO" "pfctl.sh" "UNCHANGED" 0 "Interfaces section unchanged config hash check (old_hash=$hash1, new_hash=$hash2)"
    fi
else
    RC_RELOAD_IFACE="NO"
    export RC_RELOAD_IFACE
fi
