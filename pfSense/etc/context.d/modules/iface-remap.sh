#!/bin/sh
# =============================================================================
# Script: modules/iface-remap.sh
# Purpose: Early-boot repair of device names in config.xml (roadmap 1.6). After a
#   NIC is removed, FreeBSD renumbers the remaining devices and pfSense stops at the
#   console interface assignment. Before pfSense reads config.xml, this
#   1. rewrites //interfaces/<role>/if to the device whose hardware MAC equals the
#      role's <spoofmac>;
#   2. removes an optN role of a NIC removed while the VM was off. Required: a physical
#      device, descr "OPTN" (as written by pfcontext), and a <spoofmac> found neither on
#      a NIC nor in the context disk, which must describe at least one present NIC. An optN
#      with an own pfcontext VIP is never removed; if own VIPs cannot be read, no role is
#      removed (a warning is logged in both cases).
#   3. keeps a bridge member role whose NIC is missing (never removed: its bridge would keep a
#      dangling member) and never puts it on a NIC with another MAC: it keeps its old device
#      name while no device has it, otherwise it gets the first free name of the same driver.
#      The other roles (LAN among them) are still repaired; pfSense may then ask at the console
#      to assign interfaces, as for a bridge made by hand. A bridge member without spoofmac (its
#      NIC is unknown) is left as it is, with a warning; when a role moved by MAC takes its device
#      name, it gets a free name of the same driver (none free: nothing is changed). The result
#      is checked: no device is ever assigned to two roles.
#   WAN, LAN and all other settings are not changed. Nothing is changed when the context
#   disk says PF_CONTEXT=NO (logged as INFO), has an invalid PF_CONTEXT or cannot be read (WARN); without a
#   context disk (also an empty drive: no /dev/iso9660/CONTEXT) the repair by MAC (1.) still runs.
# Inputs: /etc/rc.custom_boot_early (no arguments); env overrides PFCTX_CONFIG_XML,
#   PFCTX_BACKUP_DIR, PFCTX_CONTEXT_DEV, PFCTX_CONTEXT_LABEL, PFCTX_CONFIG_LOCK, PFCTX_CONFIG_CACHE,
#   PFCTX_LOG, PFCTX_LOG_DEBUG, PFCTX_LOGLEVEL_FILE.
# Outputs / Exit codes: always 0 - a failure or an ambiguous case leaves config.xml
#   unchanged (logged) and must never interrupt the boot.
# Dependencies: lock.sh (also pfctx_ctx_policy: context.sh via tar, PF_CONTEXT from a run of it in
#   an empty environment, env -i /bin/sh under timeout), net-state.sh,
#   sync-conf.sh, xml (xmlstarlet), ifconfig.
# Modified system files: /cf/conf/config.xml (atomic, under /tmp/config.lock),
#   /cf/conf/backup/config.xml.*, /tmp/config.cache (removed), /var/log/context.log.
#   Own VIPs are read through the shared pfctx_own_vips helper from lock.sh.
# Side effects: no network or service changes.
# =============================================================================

PATH=/sbin:/bin:/usr/sbin:/usr/bin:/usr/local/sbin:/usr/local/bin:/root/bin
# LOG, PFCTX_EVENT_TYPE and PFCTX_VERSION are read by the sourced modules.
# shellcheck disable=SC2034
LOG="${PFCTX_LOG:-/var/log/context.log}"
xml_file="${PFCTX_CONFIG_XML:-/cf/conf/config.xml}"
_ir_backup_dir="${PFCTX_BACKUP_DIR:-/cf/conf/backup}"
# Same device ContextOnly mounts; bsdtar reads the ISO without mounting it.
_ir_ctx_dev="${PFCTX_CONTEXT_DEV:-/dev/cd0}"
# shellcheck disable=SC2034
PFCTX_EVENT_TYPE="early-boot"

for _ir_mod in lock.sh net-state.sh sync-conf.sh; do
    [ -r "$(dirname -- "$0")/${_ir_mod}" ] || exit 0
    # sync-conf.sh only defines its commit helpers when sourced by this script.
    # A module that stops while loading (net-state.sh without its xml sel delimiters) leaves
    # config.xml as it is; the boot goes on.
    # shellcheck source=/dev/null
    if ! . "$(dirname -- "$0")/${_ir_mod}"; then
        command -v pfctx_log >/dev/null 2>&1 \
            && pfctx_log "WARN" "iface-remap" "SKIPPED" 0 "config.xml left unchanged: cannot load ${_ir_mod}"
        exit 0
    fi
done
# shellcheck disable=SC2034
PFCTX_VERSION=$(pfctx_read_version "$(dirname -- "$0")/..")

# Log why config.xml is left as it is and finish successfully.
# Args: $1 - reason, $2 - log level (default WARN). Never returns.
_ir_skip() {
    pfctx_log "${2:-WARN}" "iface-remap" "SKIPPED" 0 "config.xml left unchanged: $1"
    exit 0
}

[ -f "$xml_file" ] || exit 0
# PF_CONTEXT & PF_CONTEXT_LOG_LEVEL: read context.sh once; the same text serves the check of
# removed NICs below. Apply the log level class to this process only (never writes /etc/context.d/loglevel).
# Only a missing context disk (no device, or an empty drive) keeps the repair by MAC as before;
# NO (a deliberate setting: INFO), an invalid value or a disk that cannot be read (WARN) leave config.xml as it is.
if pfctx_ctx_policy iso "$_ir_ctx_dev"; then
    pfctx_loglevel_apply_inproc "$PFCTX_CTX_POLICY" "$PFCTX_CTX_LOG_LEVEL"
else
    pfctx_loglevel_apply_inproc "$PFCTX_CTX_POLICY" "$PFCTX_CTX_LOG_LEVEL"
    case "$PFCTX_CTX_POLICY" in
        absent) ;;
        disabled) _ir_skip "PF_CONTEXT=NO" INFO ;;
        invalid) _ir_skip "PF_CONTEXT has an invalid value" ;;
        *) _ir_skip "cannot read context.sh on $_ir_ctx_dev, so PF_CONTEXT is unknown" ;;
    esac
fi
command -v xml >/dev/null 2>&1 || _ir_skip "xmlstarlet is not available"
_ir_hash=$(pfctx_file_hash "$xml_file") || _ir_skip "cannot read $xml_file"
pfctx_validate_xml "$xml_file" || _ir_skip "$xml_file is not a valid pfSense configuration"
# Own VIPs protect their role from removal. First a cheap xml-only check: with no VIP at all the
# helper is never called, so early boot does not depend on PHP for ordinary VMs. With VIPs a
# helper failure leaves every role deletion disabled (fail closed); other roles are still repaired.
_ir_own_vips_ok=0
_ir_own_vip_roles=""
_ir_vip_count=$(xml sel -t -v 'count(/pfsense/virtualip/vip)' "$xml_file" 2>/dev/null) || _ir_vip_count=""
case "$_ir_vip_count" in
    0)
        _ir_own_vips_ok=1
        ;;
    ''|*[!0-9]*)
        _ir_own_vips_ok=0
        ;;
    *)
        if command -v pfctx_own_vips >/dev/null 2>&1; then
            _ir_own_vips_raw=""
            if _ir_own_vips_raw=$(pfctx_own_vips "$xml_file" 2>/dev/null); then
                _ir_own_vips_ok=1
                _ir_own_vip_roles=$(printf '%s\n' "$_ir_own_vips_raw" | awk -F '\t' 'NF >= 7 && $4 != "" { print $4 }')
            fi
        fi
        ;;
esac

# Inventory "mac device" of physical NICs. "hwaddr" is printed when the current address
# differs from the hardware one, so it takes precedence over "ether".
_ir_nics=""
for _ir_if in $(ifconfig -l 2>/dev/null); do
    pfctx_net_is_virtual_iface "$_ir_if" && continue
    _ir_out=$(ifconfig "$_ir_if" 2>/dev/null) || _ir_skip "cannot query $_ir_if"
    _ir_mac=$(printf '%s\n' "$_ir_out" | awk '$1=="ether"{e=$2} $1=="hwaddr"{h=$2} END{print tolower(h!="" ? h : e)}')
    [ -n "$_ir_mac" ] && _ir_nics="${_ir_nics}${_ir_mac} ${_ir_if}
"
done
[ -n "$_ir_nics" ] || _ir_skip "no physical network interfaces found"

_ir_roles=$(xml sel -t -m '/pfsense/interfaces/*' -v 'local-name()' -n "$xml_file" 2>/dev/null) || _ir_skip "cannot list interface roles"
[ -z "$(printf '%s\n' "$_ir_roles" | awk 'NF && seen[$0]++')" ] || _ir_skip "duplicate interface role"
# Names used outside role assignments: moving them would leave these references behind.
_ir_refs=$(xml sel -t -m '/pfsense/vlans/vlan/if|/pfsense/qinqs/qinqentry/if|/pfsense/laggs/lagg/members|/pfsense/ppps/ppp/ports' \
    -v . -n "$xml_file" 2>/dev/null | tr ',' '\n') || true

# Bridge members are role names (lan, opt2), not devices; a removed role would stay behind as a
# dangling member of the bridge.
_ir_bridge_members=$(xml sel -t -m '/pfsense/bridges/bridged/members' -v . -n "$xml_file" 2>/dev/null \
    | tr -d ' \t' | tr ',' '\n') || true

# Succeed when the context disk proves that MAC $1 is no longer assigned to this VM: it is
# readable, describes at least one present NIC and does not mention $1. Uses the text read for
# PF_CONTEXT above, never executed. Args: $1 - lowercased MAC. Returns: 0 if proven absent, 1 otherwise.
_ir_ctx_loaded=0
_ir_ctx_macs=""
_ir_gone_from_context() {
    if [ "$_ir_ctx_loaded" -eq 0 ]; then
        _ir_ctx_loaded=1
        _ir_found=$(printf '%s\n' "$PFCTX_CTX_TEXT" | tr '[:upper:]' '[:lower:]' \
            | grep -Eo '([0-9a-f]{2}:){5}[0-9a-f]{2}') || _ir_found=""
        for _ir_m in $_ir_found; do
            if printf '%s' "$_ir_nics" | grep -q "^${_ir_m} "; then
                _ir_ctx_macs=" $(printf '%s' "$_ir_found" | tr '\n' ' ') "
                break
            fi
        done
        [ -n "$_ir_ctx_macs" ] \
            || pfctx_log "WARN" "iface-remap" "SKIPPED" 0 "No usable context on $_ir_ctx_dev; assignments of missing NICs are kept"
    fi
    [ -n "$_ir_ctx_macs" ] || return 1
    case "$_ir_ctx_macs" in
        *" $1 "*) return 1 ;;
    esac
    return 0
}

# Succeed for an optN role that still has the description pfcontext gives it (a renamed role
# is treated as user-owned). Args: $1 - role. Returns: 0 if it may be removed, 1 otherwise.
_ir_is_removable_role() {
    case "$1" in
        opt[1-9]|opt[1-9][0-9]|opt[1-9][0-9][0-9]|opt[1-9][0-9][0-9][0-9]) ;;
        *) return 1 ;;
    esac
    _ir_descr=$(xml sel -t -v "/pfsense/interfaces/$1/descr" "$xml_file" 2>/dev/null) || return 1
    [ "$_ir_descr" = "$(printf '%s' "$1" | tr '[:lower:]' '[:upper:]')" ]
}

set --
_ir_targets=""
_ir_msg=""
# Roles placed after all other roles, "role old mac reason" lines: mac is the MAC of a role
# whose NIC is missing, or "-" for a bridge member without spoofmac (its NIC is unknown);
# reason is empty for bridge members, "own_vip" or "read_error" for protected optN roles.
_ir_parked=""
for _ir_role in $_ir_roles; do
    _ir_old=$(xml sel -t -v "/pfsense/interfaces/${_ir_role}/if" "$xml_file" 2>/dev/null) || continue
    [ -n "$_ir_old" ] || continue
    pfctx_net_is_virtual_iface "$_ir_old" && continue
    _ir_mac=$(xml sel -t -v "/pfsense/interfaces/${_ir_role}/spoofmac" "$xml_file" 2>/dev/null | tr '[:upper:]' '[:lower:]') || _ir_mac=""
    _ir_new=""
    # A bridge member without spoofmac cannot be matched to a NIC: it is left as it is and is not
    # counted against the other roles, so a proven move of LAN or another role still happens.
    if [ -z "$_ir_mac" ] && printf '%s\n' "$_ir_bridge_members" | grep -qx "$_ir_role"; then
        _ir_parked="${_ir_parked}${_ir_role} ${_ir_old} -
"
        continue
    fi
    if [ -n "$_ir_mac" ]; then
        _ir_new=$(printf '%s' "$_ir_nics" | awk -v m="$_ir_mac" '$1==m {n++; d=$2} END {if (n>1) print "?"; else if (n==1) print d}')
        [ "$_ir_new" != "?" ] || _ir_skip "several NICs have the hardware MAC of $_ir_role"
    fi
    if [ -n "$_ir_mac" ] && [ -z "$_ir_new" ] && printf '%s\n' "$_ir_bridge_members" | grep -qx "$_ir_role"; then
        _ir_parked="${_ir_parked}${_ir_role} ${_ir_old} ${_ir_mac}
"
        continue
    fi
    if [ -n "$_ir_mac" ] && [ -z "$_ir_new" ] && _ir_is_removable_role "$_ir_role" \
        && _ir_gone_from_context "$_ir_mac"; then
        if [ "$_ir_own_vips_ok" -ne 1 ]; then
            _ir_parked="${_ir_parked}${_ir_role} ${_ir_old} ${_ir_mac} read_error
"
            continue
        elif printf '%s\n' "$_ir_own_vip_roles" | grep -Fxq -- "$_ir_role"; then
            _ir_parked="${_ir_parked}${_ir_role} ${_ir_old} ${_ir_mac} own_vip
"
            continue
        else
            if printf '%s\n' "$_ir_refs" | grep -qx "$_ir_old"; then
                _ir_skip "$_ir_old of $_ir_role is also used by a VLAN, QinQ, LAGG or PPP entry"
            fi
            set -- "$@" -d "/pfsense/interfaces/${_ir_role}"
            _ir_msg="${_ir_msg} removed ${_ir_role} (${_ir_old}, ${_ir_mac});"
            continue
        fi
    fi
    _ir_targets="${_ir_targets}${_ir_new:-$_ir_old}
"
    if [ -n "$_ir_new" ] && [ "$_ir_new" != "$_ir_old" ]; then
        if printf '%s\n' "$_ir_refs" | grep -qx "$_ir_old"; then
            _ir_skip "$_ir_old of $_ir_role is also used by a VLAN, QinQ, LAGG or PPP entry"
        fi
        set -- "$@" -u "/pfsense/interfaces/${_ir_role}/if" -v "$_ir_new"
        _ir_msg="${_ir_msg} ${_ir_role}:${_ir_old}->${_ir_new}"
    fi
done
# Deferred protected roles and bridge members. One whose NIC is missing keeps its device name
# unless a device or a role has it now; one without spoofmac keeps it unless a role moved by MAC
# takes it. Otherwise it gets the first free name of the same driver (no device, no role, no
# VLAN/QinQ/LAGG/PPP entry; units 0..63), so it is never bound to another NIC; without one,
# nothing is changed. Bridge member messages are kept exactly as before.
_ir_all_ifs=""
[ -z "$_ir_parked" ] || _ir_all_ifs=" $(ifconfig -l 2>/dev/null) "
while read -r _ir_role _ir_old _ir_mac _ir_reason; do
    [ -n "$_ir_role" ] || continue
    _ir_reason_txt=""
    case "${_ir_reason:-}" in
        own_vip) _ir_reason_txt="own VIP" ;;
        read_error) _ir_reason_txt="cannot read own VIPs" ;;
    esac
    _ir_to="$_ir_old"
    _ir_move=0
    if printf '%s' "$_ir_targets" | grep -qx "$_ir_old"; then
        _ir_move=1
    elif [ "$_ir_mac" != "-" ]; then
        case "$_ir_all_ifs" in *" $_ir_old "*) _ir_move=1 ;; esac
    fi
    if [ "$_ir_move" -eq 1 ]; then
        _ir_drv="${_ir_old%"${_ir_old##*[!0-9]}"}"
        _ir_to=""
        _ir_k=0
        while [ -n "$_ir_drv" ] && [ "$_ir_k" -le 63 ]; do
            _ir_c="${_ir_drv}${_ir_k}"
            _ir_k=$((_ir_k + 1))
            case "$_ir_all_ifs" in *" $_ir_c "*) continue ;; esac
            [ "$_ir_c" != "$_ir_old" ] || continue
            printf '%s' "$_ir_targets" | grep -qx "$_ir_c" && continue
            printf '%s\n' "$_ir_refs" | grep -qx "$_ir_c" && continue
            _ir_to="$_ir_c"
            break
        done
        if [ -n "$_ir_reason_txt" ]; then
            [ -n "$_ir_to" ] || _ir_skip "no free device name for ${_ir_reason_txt} role ${_ir_role} (its name ${_ir_old} is taken)"
        else
            [ -n "$_ir_to" ] || _ir_skip "no free device name for bridge member ${_ir_role} (its name ${_ir_old} is taken)"
        fi
        if printf '%s\n' "$_ir_refs" | grep -qx "$_ir_old"; then
            _ir_skip "$_ir_old of $_ir_role is also used by a VLAN, QinQ, LAGG or PPP entry"
        fi
        set -- "$@" -u "/pfsense/interfaces/${_ir_role}/if" -v "$_ir_to"
    fi
    _ir_targets="${_ir_targets}${_ir_to}
"
    if [ -n "$_ir_reason_txt" ]; then
        if [ "$_ir_move" -eq 1 ]; then
            _ir_msg="${_ir_msg} ${_ir_role}:${_ir_old}->${_ir_to} (${_ir_reason_txt})"
            pfctx_log "WARN" "iface-remap" "CHANGED" 0 "${_ir_reason_txt}: ${_ir_role} (${_ir_old}, MAC ${_ir_mac}) is not removed; ${_ir_old} is now used by another role or device, so ${_ir_role} is moved to ${_ir_to}, which no NIC has (pfSense may ask to assign interfaces at the console)"
        else
            pfctx_log "WARN" "iface-remap" "SKIPPED" 0 "${_ir_reason_txt}: ${_ir_role} (${_ir_old}, MAC ${_ir_mac}) is not removed; the role is kept on ${_ir_old}, which no NIC has (pfSense may ask to assign interfaces at the console)"
        fi
    elif [ "$_ir_mac" = "-" ]; then
        if [ "$_ir_move" -eq 1 ]; then
            _ir_msg="${_ir_msg} ${_ir_role}:${_ir_old}->${_ir_to} (bridge member without spoofmac)"
            pfctx_log "WARN" "iface-remap" "CHANGED" 0 "Bridge member ${_ir_role} has no spoofmac, so its NIC is unknown; ${_ir_old} now belongs to a role moved by MAC, so ${_ir_role} is moved to ${_ir_to}, which no NIC has (pfSense may ask to assign interfaces at the console)"
        else
            pfctx_log "WARN" "iface-remap" "SKIPPED" 0 "Bridge member ${_ir_role} has no spoofmac, so its NIC is unknown; it is left on ${_ir_old}"
        fi
    else
        [ "$_ir_move" -eq 0 ] || _ir_msg="${_ir_msg} ${_ir_role}:${_ir_old}->${_ir_to} (bridge member, no NIC with ${_ir_mac})"
        pfctx_log "WARN" "iface-remap" "SKIPPED" 0 "Bridge member ${_ir_role}: no NIC with MAC ${_ir_mac}; the role is kept on ${_ir_to}, which no NIC has; its bridge works again after the NIC returns and a reboot (pfSense may ask to assign interfaces at the console)"
    fi
done <<EOF_IR_PARKED
$_ir_parked
EOF_IR_PARKED
[ "$#" -gt 0 ] || exit 0
[ -z "$(printf '%s' "$_ir_targets" | awk 'seen[$0]++')" ] || _ir_skip "two roles would share one device (${_ir_msg# })"

# Keep the previous configuration, then commit an edited copy with the shared atomic writer.
mkdir -p "$_ir_backup_dir" 2>/dev/null || _ir_skip "cannot create $_ir_backup_dir"
_ir_stamp=$(date '+%Y-%m-%d_%H-%M-%S')
cp -p "$xml_file" "${_ir_backup_dir}/config.xml.${_ir_stamp}.$$" 2>/dev/null || _ir_skip "cannot back up $xml_file"
_ir_work=$(mktemp "${_ir_backup_dir}/.iface-remap.XXXXXX") || _ir_skip "cannot create a working copy"
trap 'rm -f "$_ir_work"' EXIT
if ! cp -p "$xml_file" "$_ir_work" || ! xml ed -L "$@" "$_ir_work" >/dev/null 2>&1; then
    _ir_skip "cannot edit the working copy"
fi
# The result never assigns one device to two roles (physical names only).
_ir_final=$(xml sel -t -m '/pfsense/interfaces/*' -v 'normalize-space(if)' -n "$_ir_work" 2>/dev/null) \
    || _ir_skip "cannot read the edited assignments"
_ir_dup=""
for _ir_f in $_ir_final; do
    pfctx_net_is_virtual_iface "$_ir_f" && continue
    _ir_dup="${_ir_dup}${_ir_f}
"
done
_ir_dup=$(printf '%s' "$_ir_dup" | awk 'NF && seen[$0]++ {print; exit}')
[ -z "$_ir_dup" ] || _ir_skip "the result would assign ${_ir_dup} to two roles (${_ir_msg# })"
if _cfg_commit_file "$_ir_work" "$_ir_hash"; then
    pfctx_log "INFO" "iface-remap" "CHANGED" 0 "Interface assignments updated by hardware MAC:${_ir_msg}"
else
    pfctx_log "ERROR" "iface-remap" "ERROR" 1 "Failed writing interface assignments:${_ir_msg}"
fi
rm -f "$_ir_work"
exit 0
