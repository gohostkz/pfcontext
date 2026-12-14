# shellcheck shell=sh
# =============================================================================
# Module: tests/lib_netmock.sh
# Purpose: One copy of the stateful OS mocks (mount, umount, uname, hostname,
#   ifconfig, netstat, route, pfctl), of the config.xml fixture builder and of
#   the sandbox source patching. Used by test_idempotency_reconcile.sh and
#   measure_baseline.sh. Not a test suite: run.sh only picks up test_*.sh.
# Inputs (arguments of the functions, no globals are required to source it):
#   netmock_install <bin_dir>
#   netmock_add_iface <net_dir> <if> <mac> <UP|DOWN> <descr> [ip mask [alias_ip alias_mask]]
#   netmock_fixture_xml <dest> <php> <fixture.xml> <revision descr>
#   netmock_patch_tree <sandbox> <src_dir> <context_only> <mock_bin> <PATH value>
# Environment read by the installed mocks (all optional except the first two):
#   MOCK_NET_DIR, MOCK_ROUTES_FILE, MOCK_HOSTNAME_FILE, MOCK_PFCTL_STATE_FILE,
#   MOCK_MOUNTED_LINE, MOCK_MOUNT_FAIL, MOCK_HOSTNAME_HOOK, HOSTNAME_LOG,
#   IFACE_LOG, ROUTE_LOG, PFCTL_LOG, FORBIDDEN_OPS_LOG (all default to /dev/null),
#   TRACE_PROC_LOG (one line per mock call, used by measure_baseline.sh).
# Outputs: executable mock scripts in <bin_dir>; return 0 on success.
# Modified files: only the paths given as arguments.
# Side effects: none. The mocks reset PATH to /usr/bin:/bin after logging so
#   their own helper commands never show up as counted calls.
# FreeBSD / pfSense specifics: mimic ifconfig/netstat/route/pfctl output the
#   modules parse; `ifconfig <if> down|delete` and `route flush` are refused.
# =============================================================================

netmock_install() {
    _nm_bin="$1"
    cat > "$_nm_bin/mount" <<'EOF'
#!/bin/sh
[ -n "${TRACE_PROC_LOG:-}" ] && printf '%s\n' "mount" >> "$TRACE_PROC_LOG"
if [ "$#" -eq 0 ]; then
    [ -z "${MOCK_MOUNTED_LINE:-}" ] || echo "$MOCK_MOUNTED_LINE"
    exit 0
fi
[ "${MOCK_MOUNT_FAIL:-0}" != "1" ] || exit 1
exit 0
EOF
    cat > "$_nm_bin/umount" <<'EOF'
#!/bin/sh
[ -n "${TRACE_PROC_LOG:-}" ] && printf '%s\n' "umount" >> "$TRACE_PROC_LOG"
exit 0
EOF
    cat > "$_nm_bin/uname" <<'EOF'
#!/bin/sh
[ -n "${TRACE_PROC_LOG:-}" ] && printf '%s\n' "uname" >> "$TRACE_PROC_LOG"
PATH="${T_SYS_PATH:-/usr/bin:/bin}"
if [ "${1:-}" = "-n" ] && [ -n "${MOCK_HOSTNAME_FILE:-}" ] && [ -f "$MOCK_HOSTNAME_FILE" ]; then
    cat "$MOCK_HOSTNAME_FILE"
    exit 0
fi
exec uname "$@"
EOF
    cat > "$_nm_bin/hostname" <<'EOF'
#!/bin/sh
[ -n "${TRACE_PROC_LOG:-}" ] && printf '%s\n' "hostname" >> "$TRACE_PROC_LOG"
_hn_path="$PATH"
PATH="${T_SYS_PATH:-/usr/bin:/bin}"
if [ "$#" -eq 0 ]; then
    cat "${MOCK_HOSTNAME_FILE:-/etc/hostname}"
    exit 0
fi
if [ -n "${MOCK_HOSTNAME_HOOK:-}" ]; then
    PATH="$_hn_path" sh -c "$MOCK_HOSTNAME_HOOK" sh "$1"
fi
printf '%s\n' "$1" > "$MOCK_HOSTNAME_FILE"
echo "$1" >> "${HOSTNAME_LOG:-/dev/null}"
exit 0
EOF
    cat > "$_nm_bin/ifconfig" <<'EOF'
#!/bin/sh
[ -n "${TRACE_PROC_LOG:-}" ] && printf '%s\n' "ifconfig" >> "$TRACE_PROC_LOG"
PATH="${T_SYS_PATH:-/usr/bin:/bin}"
_if_dir="${MOCK_NET_DIR:?}/ifaces"
_if_ord="${MOCK_NET_DIR}/if_order"

if [ "${1:-}" = "-l" ]; then
    if [ -f "$_if_ord" ]; then
        _out=""
        while IFS= read -r _n; do
            [ -f "$_if_dir/$_n" ] && _out="${_out}${_out:+ }${_n}"
        done < "$_if_ord"
        printf '%s\n' "$_out"
    else
        ls "$_if_dir" 2>/dev/null | tr '\n' ' ' | sed 's/ $/\n/'
    fi
    exit 0
fi

_dev="${1:-}"
[ -n "$_dev" ] || exit 1
_f="$_if_dir/$_dev"

if [ "$#" -eq 1 ]; then
    [ -f "$_f" ] || { echo "ifconfig: interface $_dev does not exist" >&2; exit 1; }
    _flags=$(sed -n 's/^FLAGS=//p' "$_f" | head -n 1)
    _mac=$(sed -n 's/^MAC=//p' "$_f" | head -n 1)
    _descr=$(sed -n 's/^DESCR=//p' "$_f" | head -n 1)
    if [ "$_flags" = "DOWN" ]; then
        printf '%s: flags=8802<BROADCAST,SIMPLEX,MULTICAST> metric 0 mtu 1500\n' "$_dev"
    else
        printf '%s: flags=8843<UP,BROADCAST,RUNNING,SIMPLEX,MULTICAST> metric 0 mtu 1500\n' "$_dev"
    fi
    [ -n "$_descr" ] && printf '\tdescription: %s\n' "$_descr"
    [ -n "$_mac" ] && printf '\tether %s\n' "$_mac"
    sed -n 's/^HW=//p' "$_f" | while IFS= read -r _hw; do printf '\thwaddr %s\n' "$_hw"; done
    grep '^IP=' "$_f" | while IFS='=' read -r _k _val; do
        _ip="${_val%%|*}"
        _mask="${_val#*|}"
        printf '\tinet %s netmask %s broadcast 255.255.255.255\n' "$_ip" "$_mask"
    done
    exit 0
fi

shift
[ -f "$_f" ] || { echo "ifconfig: interface $_dev does not exist" >&2; exit 1; }
_cmd="$*"
case "$_cmd" in
    *" down"*|"down"|*" delete"*|"delete")
        echo "FORBIDDEN ifconfig $_dev $_cmd" >> "${FORBIDDEN_OPS_LOG:-/dev/null}"
        echo "ifconfig $_dev $_cmd" >> "${IFACE_LOG:-/dev/null}"
        exit 1
        ;;
esac
echo "ifconfig $_dev $_cmd" >> "${IFACE_LOG:-/dev/null}"

_cur_mac=$(sed -n 's/^MAC=//p' "$_f" | head -n 1)
_cur_flags=$(sed -n 's/^FLAGS=//p' "$_f" | head -n 1)
_cur_descr=$(sed -n 's/^DESCR=//p' "$_f" | head -n 1)

if [ "${1:-}" = "ether" ] && [ "$#" -ge 2 ]; then
    _tmp="${_f}.tmp.$$"
    {
        printf 'MAC=%s\n' "$2"
        printf 'FLAGS=%s\n' "${_cur_flags:-UP}"
        printf 'DESCR=%s\n' "$_cur_descr"
        grep '^IP=' "$_f" || true
    } > "$_tmp" && mv "$_tmp" "$_f"
    exit 0
fi

if [ "${1:-}" = "description" ] && [ "$#" -ge 2 ]; then
    _tmp="${_f}.tmp.$$"
    {
        printf 'MAC=%s\n' "$_cur_mac"
        printf 'FLAGS=%s\n' "${_cur_flags:-UP}"
        printf 'DESCR=%s\n' "$2"
        grep '^IP=' "$_f" || true
    } > "$_tmp" && mv "$_tmp" "$_f"
    exit 0
fi

if [ "${1:-}" = "inet" ] && [ "${3:-}" = "-alias" ]; then
    _del_ip="$2"
    _tmp="${_f}.tmp.$$"
    {
        printf 'MAC=%s\n' "$_cur_mac"
        printf 'FLAGS=%s\n' "${_cur_flags:-UP}"
        printf 'DESCR=%s\n' "$_cur_descr"
        grep '^IP=' "$_f" | grep -Fv "IP=${_del_ip}|" || true
    } > "$_tmp" && mv "$_tmp" "$_f"
    exit 0
fi

if [ "${1:-}" = "inet" ] && [ "${3:-}" = "netmask" ] && [ "$#" -ge 4 ]; then
    _new_ip="$2"
    _new_mask="$4"
    _is_alias=0
    _new_descr="$_cur_descr"
    shift 4
    while [ "$#" -gt 0 ]; do
        case "$1" in
            alias) _is_alias=1 ;;
            description) shift; [ "$#" -gt 0 ] && _new_descr="$1" ;;
        esac
        shift || true
    done
    _tmp="${_f}.tmp.$$"
    {
        printf 'MAC=%s\n' "$_cur_mac"
        printf 'FLAGS=%s\n' "${_cur_flags:-UP}"
        printf 'DESCR=%s\n' "$_new_descr"
        if [ "$_is_alias" -eq 1 ]; then
            grep '^IP=' "$_f" || true
            if ! grep -Fq "IP=${_new_ip}|" "$_f"; then
                printf 'IP=%s|%s\n' "$_new_ip" "$_new_mask"
            fi
        else
            printf 'IP=%s|%s\n' "$_new_ip" "$_new_mask"
            grep '^IP=' "$_f" | sed -n '2,$p' || true
        fi
    } > "$_tmp" && mv "$_tmp" "$_f"
    exit 0
fi
exit 0
EOF
    cat > "$_nm_bin/netstat" <<'EOF'
#!/bin/sh
[ -n "${TRACE_PROC_LOG:-}" ] && printf '%s\n' "netstat" >> "$TRACE_PROC_LOG"
PATH="${T_SYS_PATH:-/usr/bin:/bin}"
echo "Routing tables"
echo "Internet:"
echo "Destination        Gateway            Netif"
if [ -f "${MOCK_ROUTES_FILE:-}" ]; then
    cat "$MOCK_ROUTES_FILE"
fi
exit 0
EOF
    cat > "$_nm_bin/route" <<'EOF'
#!/bin/sh
[ -n "${TRACE_PROC_LOG:-}" ] && printf '%s\n' "route" >> "$TRACE_PROC_LOG"
PATH="${T_SYS_PATH:-/usr/bin:/bin}"
_rf="${MOCK_ROUTES_FILE:?}"
if [ "${1:-}" = "flush" ]; then
    echo "FORBIDDEN route flush" >> "${FORBIDDEN_OPS_LOG:-/dev/null}"
    echo "route $*" >> "${ROUTE_LOG:-/dev/null}"
    exit 1
fi
echo "route $*" >> "${ROUTE_LOG:-/dev/null}"
if [ "${1:-}" = "delete" ] && [ "${2:-}" = "default" ]; then
    _tmp="${_rf}.tmp.$$"
    grep -v '^default[[:space:]]' "$_rf" > "$_tmp" || true
    mv "$_tmp" "$_rf"
    exit 0
fi
if [ "${1:-}" = "add" ] && [ "${2:-}" = "default" ] && [ -n "${3:-}" ]; then
    _gw="$3"
    _tmp="${_rf}.tmp.$$"
    {
        printf 'default\t%s\twan\n' "$_gw"
        grep -v '^default[[:space:]]' "$_rf" || true
    } > "$_tmp" && mv "$_tmp" "$_rf"
    exit 0
fi
exit 0
EOF
    cat > "$_nm_bin/pfctl" <<'EOF'
#!/bin/sh
[ -n "${TRACE_PROC_LOG:-}" ] && printf '%s\n' "pfctl" >> "$TRACE_PROC_LOG"
PATH="${T_SYS_PATH:-/usr/bin:/bin}"
echo "pfctl $*" >> "${PFCTL_LOG:-/dev/null}"
_pfs="${MOCK_PFCTL_STATE_FILE:-}"
if [ "${1:-}" = "-s" ] && [ "${2:-}" = "info" ]; then
    _st="Enabled"
    [ -n "$_pfs" ] && [ -f "$_pfs" ] && _st=$(cat "$_pfs")
    echo "Status: $_st"
    exit 0
fi
if [ "${1:-}" = "-d" ] && [ -n "$_pfs" ]; then
    echo "Disabled" > "$_pfs"
elif [ "${1:-}" = "-e" ] && [ -n "$_pfs" ]; then
    echo "Enabled" > "$_pfs"
fi
exit 0
EOF
    for _nm_c in mount umount uname hostname ifconfig netstat route pfctl; do
        chmod +x "$_nm_bin/$_nm_c" || return 1
    done
    if command -v t_hash_tools_install >/dev/null 2>&1; then
        t_hash_tools_install "$_nm_bin" || return 1
    fi
    return 0
}

# Register a mock interface: appends to <net_dir>/if_order, writes <net_dir>/ifaces/<if>.
netmock_add_iface() {
    printf '%s\n' "$2" >> "$1/if_order"
    {
        printf 'MAC=%s\n' "$3"
        printf 'FLAGS=%s\n' "$4"
        printf 'DESCR=%s\n' "$5"
        [ -n "${6:-}" ] && printf 'IP=%s|%s\n' "$6" "$7"
        [ -n "${8:-}" ] && printf 'IP=%s|%s\n' "$8" "$9"
    } > "$1/ifaces/$2"
}

# config.xml from the fixture: bcrypt hash filled in, a revision tag before </pfsense>.
netmock_fixture_xml() {
    _nm_hash=$("$2" -r 'echo password_hash("initial_password", PASSWORD_BCRYPT);') || return 1
    sed "s|__BCRYPT_HASH__|$_nm_hash|" "$3" \
        | awk -v d="$4" '/<\/pfsense>/{print "  <revision><time>1000</time><description>" d "</description><username>init</username></revision>"} {print}' \
        > "$1"
}

# Copy modules/*.sh, ContextOnly and VERSION into the sandbox with every system path
# rewritten into it. PATH inside the copies is exactly <PATH value>.
netmock_patch_tree() {
    _nm_d="$1"; _nm_src="$2"; _nm_ctx="$3"
    _nm_esc() { printf '%s' "$1" | sed -e 's/\\/\\\\/g' -e 's/&/\\&/g' -e 's/|/\\|/g'; }
    _nm_ed=$(_nm_esc "$_nm_d"); _nm_em=$(_nm_esc "$4"); _nm_ep=$(_nm_esc "$5")
    for _nm_m in "$_nm_src/etc/context.d/modules/"*.sh; do
        [ -f "$_nm_m" ] || continue
        _nm_mb=$(basename "$_nm_m")
        sed -e "s|/etc/context.d/modules/|${_nm_ed}/modules/|g" \
            -e "s|/etc/context.d/ContextOnly|${_nm_ed}/ContextOnly|g" \
            -e "s|/var/run/pfcontext.lock|${_nm_ed}/pfcontext.lock|g" \
            -e "s|/var/run/pfcontext.events|${_nm_ed}/events|g" \
            -e "s|/var/run/pfctlcontext.pid|${_nm_ed}/pfctlcontext.pid|g" \
            -e "s|/var/run/pfcontext.dns.pending|${_nm_ed}/pfcontext.dns.pending|g" \
            -e "s|/etc/rc.reload_all|\"${_nm_em}/rc.reload_all\"|g" \
            -e "s|/var/log/context.log|${_nm_ed}/ctx.log|g" \
            -e "s|/etc/resolv.conf|${_nm_ed}/resolv.conf|g" \
            -e "s|^PATH=.*|PATH=\"${_nm_ep}\"|" \
            "$_nm_m" > "$_nm_d/modules/$_nm_mb"
        chmod +x "$_nm_d/modules/$_nm_mb"
    done
    [ -f "$_nm_src/etc/context.d/VERSION" ] && cp "$_nm_src/etc/context.d/VERSION" "$_nm_d/VERSION"
    sed -e "s|/cf/conf/config.xml|${_nm_ed}/config.xml|g" \
        -e "s|/cf/conf/backup/|${_nm_ed}/backup/|g" \
        -e "s|/var/log/context.log|${_nm_ed}/ctx.log|g" \
        -e "s|/etc/context.d/net.pid|${_nm_ed}/net.pid|g" \
        -e "s|/etc/context.d/firstboot|${_nm_ed}/firstboot|g" \
        -e "s|\. /etc/context\.d/modules/\([A-Za-z0-9_.-]*\)|. \"${_nm_ed}/modules/\1\"|g" \
        -e "s|/etc/context.d/modules/|${_nm_ed}/modules/|g" \
        -e "s|/mnt/context|${_nm_ed}/mnt|g" \
        -e "s|/dev/cd0|${_nm_ed}/cd0|g" \
        -e "s|/etc/resolv.conf|${_nm_ed}/resolv.conf|g" \
        -e "s|^PATH=.*|PATH=\"${_nm_ep}\"|" \
        "$_nm_ctx" > "$_nm_d/ContextOnly"
    chmod +x "$_nm_d/ContextOnly"
    return 0
}
