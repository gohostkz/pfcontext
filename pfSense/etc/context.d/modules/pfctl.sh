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
#   etc/context.d/modules/lock.sh (pfctx_log), xml (xmlstarlet),
#   md5 (FreeBSD) or md5sum (Linux), tr.
# Modified system files:
#   $backup_xml_file (WAN blockpriv/blockbogons), $LOG.
# Side effects:
#   None on live PF state (handled later by reload-iface.sh).
# FreeBSD / pfSense specifics:
#   Targets only //interfaces/wan (never creates missing wan or touches lan/opt*).
# =============================================================================

if ! command -v pfctx_log >/dev/null 2>&1; then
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
    if ! command -v pfctx_log >/dev/null 2>&1; then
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

# Read WAN, blockpriv, and blockbogons element counts in a single xml sel call.
# Uses count(...) expressions so fault-injection mocks matching count() continue to match.
# Args: $1 - XML file path. Sets: _pfctl_c_wan, _pfctl_c_priv, _pfctl_c_bogon. Returns: 0 on valid integers, 1 otherwise.
_pfctl_read_counts() {
    _prc_file="$1"
    _pfctl_c_wan=""
    _pfctl_c_priv=""
    _pfctl_c_bogon=""
    [ -n "$_prc_file" ] && [ -r "$_prc_file" ] || return 1
    _prc_out=""
    _prc_rc=0
    _prc_out=$(xml sel -t \
        -v "count(//interfaces/$_pfctl_target_if)" -o " " \
        -v "count(//interfaces/$_pfctl_target_if/blockpriv)" -o " " \
        -v "count(//interfaces/$_pfctl_target_if/blockbogons)" \
        "$_prc_file" 2>/dev/null) || _prc_rc=$?
    [ "$_prc_rc" -eq 0 ] || return 1
    # Only digits and blanks are valid: a multi-line or garbled output is rejected before it is split below
    # (read would take just the first line and hide the rest).
    case "$_prc_out" in
        *[!0-9' ']*) return 1 ;;
    esac
    _prc_extra=""
    IFS=' ' read -r _pfctl_c_wan _pfctl_c_priv _pfctl_c_bogon _prc_extra <<EOF
$_prc_out
EOF
    [ -z "$_prc_extra" ] && [ -n "$_pfctl_c_wan" ] && [ -n "$_pfctl_c_priv" ] && [ -n "$_pfctl_c_bogon" ] || return 1
    case "${_pfctl_c_wan}${_pfctl_c_priv}${_pfctl_c_bogon}" in
        *[!0-9]*) return 1 ;;
    esac
    return 0
}

# Load the per-flag state used by _pfctl_reconcile_flags, so one loop serves both flags.
# Args: $1 - flag key (priv or bogon). Uses: _pfctl_priv_val/_pfctl_bogon_val, _pfctl_pre_* (counts before the
# edit, saved by the caller) and _pfctl_c_priv/_pfctl_c_bogon (latest counts read).
# Sets: _pfctl_cur_tag (XML element), _pfctl_cur_name (context variable), _pfctl_cur_val (YES|NO),
# _pfctl_cur_pre and _pfctl_cur_post (count before the edit and the latest count).
_pfctl_flag_load() {
    case "$1" in
        priv)
            _pfctl_cur_tag="blockpriv"; _pfctl_cur_name="BLOCK_PRIVATE_NETWORKS"
            _pfctl_cur_val="$_pfctl_priv_val"; _pfctl_cur_pre="$_pfctl_pre_priv"; _pfctl_cur_post="$_pfctl_c_priv"
            ;;
        *)
            _pfctl_cur_tag="blockbogons"; _pfctl_cur_name="BLOCK_BOGON_NETWORKS"
            _pfctl_cur_val="$_pfctl_bogon_val"; _pfctl_cur_pre="$_pfctl_pre_bogon"; _pfctl_cur_post="$_pfctl_c_bogon"
            ;;
    esac
}

# Plan the edit of one flag element from its wanted value and its current count.
# Args: $1 - wanted value (YES|NO), $2 - current number of elements.
# Sets: _pfctl_fp_act (unchanged|add|dedup|remove) and _pfctl_fp_exp (count that must hold afterwards).
_pfctl_flag_plan() {
    _pfctl_fp_act="unchanged"
    _pfctl_fp_exp=0
    case "$1" in
        YES)
            _pfctl_fp_exp=1
            if [ "$2" -eq 0 ]; then
                _pfctl_fp_act="add"
            elif [ "$2" -gt 1 ]; then
                _pfctl_fp_act="dedup"
            fi
            ;;
        NO)
            if [ "$2" -gt 0 ]; then
                _pfctl_fp_act="remove"
            fi
            ;;
    esac
}

# Reconcile <blockpriv/> and <blockbogons/> on //interfaces/$_pfctl_target_if using at most one
# batched xml ed -L call and one batched post-write xml sel verification pass (both flags in one pass).
# Args: none (uses _pfctl_c_priv, _pfctl_c_bogon, _pfctl_priv_val, _pfctl_bogon_val, _pfctl_target_if).
# Side effects: edits only the working copy $backup_xml_file; logs one line per flag via pfctx_log.
# Returns: 0 on success, 1 on error (xml ed failed or the re-read counts differ from the expected ones).
_pfctl_reconcile_flags() {
    _pfctl_pre_priv="$_pfctl_c_priv"
    _pfctl_pre_bogon="$_pfctl_c_bogon"
    _pfctl_need_ed=0
    _pfctl_ed_tags=""
    set -- -L
    for _pfctl_fk in priv bogon; do
        _pfctl_flag_load "$_pfctl_fk"
        _pfctl_flag_plan "$_pfctl_cur_val" "$_pfctl_cur_pre"
        case "$_pfctl_fp_act" in
            add)
                set -- "$@" -s "//interfaces/$_pfctl_target_if" -t elem -n "$_pfctl_cur_tag" -v ""
                ;;
            dedup)
                set -- "$@" -d "//interfaces/$_pfctl_target_if/$_pfctl_cur_tag" -s "//interfaces/$_pfctl_target_if" -t elem -n "$_pfctl_cur_tag" -v ""
                ;;
            remove)
                set -- "$@" -d "//interfaces/$_pfctl_target_if/$_pfctl_cur_tag"
                ;;
            *)
                continue
                ;;
        esac
        _pfctl_need_ed=1
        _pfctl_ed_tags="${_pfctl_ed_tags:+${_pfctl_ed_tags}, }<${_pfctl_cur_tag}/>"
    done

    if [ "$_pfctl_need_ed" -eq 1 ]; then
        if ! xml ed "$@" "$backup_xml_file" >/dev/null 2>&1; then
            pfctx_log "ERROR" "pfctl.sh" "ERROR" 1 "ERROR: xml ed failed updating ${_pfctl_ed_tags} on $_pfctl_target_if"
            return 1
        fi
        # The batched re-read returns all three counts: every flag must now have the expected count (also the
        # one that was not edited) and the target interface must still be unique.
        _pfctl_post_ok=0
        _pfctl_read_counts "$backup_xml_file" && _pfctl_post_ok=1
        for _pfctl_fk in priv bogon; do
            _pfctl_flag_load "$_pfctl_fk"
            _pfctl_flag_plan "$_pfctl_cur_val" "$_pfctl_cur_pre"
            _pfctl_bad=0
            if [ "$_pfctl_post_ok" -ne 1 ]; then
                [ "$_pfctl_fp_act" = "unchanged" ] || _pfctl_bad=1
            elif [ "$_pfctl_cur_post" -ne "$_pfctl_fp_exp" ]; then
                _pfctl_bad=1
            fi
            if [ "$_pfctl_bad" -eq 1 ]; then
                if [ "$_pfctl_cur_val" = "YES" ]; then _pfctl_vk="write"; else _pfctl_vk="delete"; fi
                pfctx_log "ERROR" "pfctl.sh" "ERROR" 1 "ERROR: post-${_pfctl_vk} verification failed for <${_pfctl_cur_tag}/> on $_pfctl_target_if (count=${_pfctl_cur_post:-err})"
                return 1
            fi
        done
        if [ "${_pfctl_c_wan:-0}" -ne 1 ]; then
            pfctx_log "ERROR" "pfctl.sh" "ERROR" 1 "ERROR: post-write verification failed for target interface $_pfctl_target_if (count=${_pfctl_c_wan:-err})"
            return 1
        fi
    fi

    for _pfctl_fk in priv bogon; do
        _pfctl_flag_load "$_pfctl_fk"
        _pfctl_flag_plan "$_pfctl_cur_val" "$_pfctl_cur_pre"
        if [ "$_pfctl_fp_act" = "unchanged" ]; then
            if [ "$_pfctl_cur_val" = "YES" ]; then
                pfctx_log "INFO" "pfctl.sh" "UNCHANGED" 0 "$_pfctl_cur_name ($_pfctl_cur_val) already configured as single <${_pfctl_cur_tag}/> on $_pfctl_target_if"
            else
                pfctx_log "INFO" "pfctl.sh" "UNCHANGED" 0 "No $_pfctl_cur_name ($_pfctl_cur_val), <${_pfctl_cur_tag}/> already absent on $_pfctl_target_if"
            fi
        elif [ "$_pfctl_cur_val" = "YES" ]; then
            pfctx_log "INFO" "pfctl.sh" "CHANGED" 0 "$_pfctl_cur_name ($_pfctl_cur_val) applied to $_pfctl_target_if (count=$_pfctl_cur_post)"
        else
            pfctx_log "INFO" "pfctl.sh" "CHANGED" 0 "No $_pfctl_cur_name ($_pfctl_cur_val), removed <${_pfctl_cur_tag}/> from $_pfctl_target_if"
        fi
    done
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
    if ! _pfctl_read_counts "$backup_xml_file"; then
        pfctx_log "ERROR" "pfctl.sh" "ERROR" 1 "ERROR: failed to verify target interface $_pfctl_target_if in $backup_xml_file"
        XML_SYNC_FAILED="YES"
        CONTEXT_ERROR="YES"
        export XML_SYNC_FAILED CONTEXT_ERROR
    elif [ "$_pfctl_c_wan" -gt 1 ]; then
        pfctx_log "ERROR" "pfctl.sh" "ERROR" 1 "ERROR: ambiguous target interface $_pfctl_target_if in $backup_xml_file (count=$_pfctl_c_wan)"
        XML_SYNC_FAILED="YES"
        CONTEXT_ERROR="YES"
        export XML_SYNC_FAILED CONTEXT_ERROR
    elif [ "$_pfctl_c_wan" -eq 0 ]; then
        pfctx_log "WARN" "pfctl.sh" "SKIPPED" 0 "WARNING: target interface $_pfctl_target_if not found in $backup_xml_file, skipping blockpriv/blockbogons"
    else
        if ! _pfctl_reconcile_flags; then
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
