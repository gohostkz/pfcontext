#!/bin/sh
# =============================================================================
# Script: test_bridge_live.sh
# Purpose: Isolated regression tests for BRIDGEn bridges part 2 (live creation
#   of absent own bridges on a running VM via pfctxBridgeCreate, never recreating
#   existing live bridges, generation/MAC/foreign-bridge/deferred-reload guards,
#   failure handling without XML rollback, PHP playback unit checks, packaging;
#   stage 7: live removal via pfctxBridgeDestroy, filtering revert, and the in-place
#   change of an own running bridge (RSTP, one-card swap with transit) via ifconfig).
# Inputs:
#   PFCTX_SRC_DIR (optional, defaults to repo root), PHP_BINARY, XMLSTARLET_BINARY,
#   PFCTX_CASE_JOBS (default 4).
# Outputs / Exit codes:
#   PASS/FAIL/SKIP per scenario and SUMMARY line; exits 0 when FAIL=0.
# Dependencies: tests/lib_common.sh, tests/lib_netmock.sh, php, xmlstarlet, md5sum, lockf or flock.
# Modified files: only its own mktemp directory (removed on exit).
# Side effects: none outside sandbox; all OS mutators are mocks.
# FreeBSD / pfSense specifics: mocks emulate FreeBSD ifconfig bridge output (member/STP)
#   and pfSense pfSsh.php playback pfctxBridgeCreate / restartallwan.
# =============================================================================
set -u

SCRIPT_DIR=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
# shellcheck source=tests/lib_common.sh
. "$SCRIPT_DIR/lib_common.sh"
# shellcheck source=tests/lib_netmock.sh
. "$SCRIPT_DIR/lib_netmock.sh"
REPO_DIR=$(CDPATH='' cd -- "$SCRIPT_DIR/.." && pwd)
SRC_DIR="${PFCTX_SRC_DIR:-$REPO_DIR}"

CONTEXT_ONLY="$SRC_DIR/etc/context.d/ContextOnly"
BRIDGE_PHP="$SRC_DIR/etc/phpshellsessions/pfctxBridgeCreate"
DESTROY_PHP="$SRC_DIR/etc/phpshellsessions/pfctxBridgeDestroy"
BUILD_PKG="$SRC_DIR/build-package.sh"
TEST_PKG="$SRC_DIR/tests/test_packaging.sh"

PASS_COUNT=0
FAIL_COUNT=0
SKIP_COUNT=0

PHP_REAL=$(first_executable "${PHP_BINARY:-php}" php php8.3 /opt/pf/php-tools/extracted/usr/bin/php8.3 || true)
REAL_XMLSTARLET=$(first_executable "${XMLSTARLET_BINARY:-xmlstarlet}" xmlstarlet xml /opt/pf/php-tools/extracted/usr/bin/xmlstarlet || true)
REAL_MD5SUM=$(first_executable md5sum || true)
if [ -z "$PHP_REAL" ] || [ -z "$REAL_XMLSTARLET" ] || [ -z "$REAL_MD5SUM" ] || [ -z "$T_LOCK_BIN" ]; then
    report_case "0" "Dependencies (php, xmlstarlet, md5sum, lockf|flock)" "SKIP" "dependency_missing"
    echo "SUMMARY: PASS=$PASS_COUNT FAIL=$FAIL_COUNT SKIP=$SKIP_COUNT"
    exit 0
fi

PFCTX_CASE_JOBS="${PFCTX_CASE_JOBS:-4}"
TMPDIR_ROOT=$(umask 077 && mktemp -d "${TMPDIR:-/tmp}/pfctx_brlive.XXXXXX")
trap 'rm -rf "$TMPDIR_ROOT"' EXIT
MOCK_BIN="$TMPDIR_ROOT/bin"
mkdir -p "$MOCK_BIN"

# Host guard (L2): pfSense files of the host that this suite must never create, remove or modify.
# The listing, the size/mtime/ctime of every path and the entries newer than the suite start are
# compared at the end; a difference is reported as a FAIL instead of a silent host leak. A pure read
# cannot be seen this way, so every PHP run and the DNS reload are pinned to the sandbox below.
# /tmp/config.cache is deliberately NOT guarded: pfSense itself rewrites it (an open web GUI on a public
# WAN is enough - scanners), so it would fail every run without a test involved.
HOST_GUARD_PATHS="/etc/inc /etc/version /etc/resolv.conf /etc/context.d /etc/ssh /cf/conf /var/etc
/tmp/config.lock /tmp/dhcpd.sh /tmp/rules.debug /usr/local/sbin/pfSsh.php
/usr/local/etc/rc.d/pfcontext.sh /var/log/context.log"
# Print the fingerprint of the guarded host paths; $1 - stamp file, entries newer than it are listed.
host_guard_fp() {
    for _hgf in $HOST_GUARD_PATHS; do
        if [ -e "$_hgf" ] || [ -L "$_hgf" ]; then
            printf '%s %s\n' "$_hgf" "$(stat -c '%s.%Y.%Z' "$_hgf" 2>/dev/null || stat -f '%z.%m.%c' "$_hgf" 2>/dev/null || echo '?')"
            [ -d "$_hgf" ] || continue
            find "$_hgf" -newer "$1" -print 2>/dev/null | head -n 20
        else
            printf '%s absent\n' "$_hgf"
        fi
    done
}
: > "$TMPDIR_ROOT/host.guard.start"
host_guard_fp "$TMPDIR_ROOT/host.guard.start" > "$TMPDIR_ROOT/host.guard.before"

netmock_install "$MOCK_BIN"

# Extend ifconfig mock:
# - supports MEMBER=dev|flags lines and IP6=... lines on read;
# - supports `ifconfig <dev> up` (updates FLAGS=UP and records order in CALL_ORDER_LOG);
# - rejects `ifconfig <dev> destroy` as forbidden.
mv "$MOCK_BIN/ifconfig" "$MOCK_BIN/ifconfig.base"
cat > "$MOCK_BIN/ifconfig" <<EOF
#!/bin/sh
# Invariant after every mutating command (stage 7, review): no bridge has more than two UP members
# unless every UP member has STP (a DOWN member does not count); a breach goes to MEMBER_STP_LOG.
_chk() {
    for _bf in "\$MOCK_NET_DIR"/ifaces/bridge*; do
        [ -f "\$_bf" ] || continue
        _up=0; _ns=0
        for _ml in \$(sed -n 's/^MEMBER=//p' "\$_bf"); do
            _md="\${_ml%%|*}"
            grep -q '^FLAGS=UP' "\$MOCK_NET_DIR/ifaces/\$_md" 2>/dev/null || continue
            _up=\$((_up + 1))
            case "\$_ml" in *'|'*STP*) ;; *) _ns=\$((_ns + 1)) ;; esac
        done
        if [ "\$_up" -gt 2 ] && [ "\$_ns" -gt 0 ]; then
            echo "VIOLATION \${_bf##*/} after ifconfig \$*: up=\$_up nostp=\$_ns" >> "\${MEMBER_STP_LOG:-/dev/null}"
        fi
    done
}
# MOCK_IFC_HOOK (a file): the first read of bridge0 once config.xml has no bridge0 any more (after
# a removal was committed) appends to config.xml once, a change of its generation.
if [ "\$#" -eq 1 ] && [ "\$1" = "bridge0" ] && [ -n "\${MOCK_IFC_HOOK:-}" ] && [ -f "\$MOCK_IFC_HOOK" ] \\
    && ! grep -q '<bridgeif>bridge0</bridgeif>' "\${MOCK_XML_FILE:-/dev/null}" 2>/dev/null; then
    rm -f "\$MOCK_IFC_HOOK"
    printf '\n<!-- WebGUI edit before destroy -->\n' >> "\$MOCK_XML_FILE"
fi
if [ "\$#" -eq 1 ] && [ "\$1" != "-l" ] && [ -n "\${MOCK_NET_DIR:-}" ] && [ -f "\$MOCK_NET_DIR/ifaces/\$1" ]; then
    "$MOCK_BIN/ifconfig.base" "\$1" || exit \$?
    _f="\$MOCK_NET_DIR/ifaces/\$1"
    sed -n 's/^IP6=//p' "\$_f" | while IFS= read -r _ip6; do
        printf '\tinet6 %s prefixlen 64\n' "\$_ip6"
    done
    sed -n 's/^MEMBER=//p' "\$_f" | while IFS='|' read -r _mem _mflags; do
        [ -n "\$_mflags" ] || _mflags="143<LEARNING,DISCOVER,AUTOEDGE,AUTOPTP>"
        printf '\tmember: %s flags=%s\n' "\$_mem" "\$_mflags"
    done
    exit 0
fi
# Bridge member and STP commands on an existing bridge (stage 7, in-place change): logged to
# IFACE_LOG and CALL_ORDER_LOG; MOCK_IFC_FAIL="addm stp ..." fails the named verbs (also "up");
# the member count after every addm/deletem goes to MEMBER_COUNT_LOG; MOCK_IFC_GEN_AFTER=<verb>
# with the file MOCK_IFC_GEN_TRIG changes config.xml once right after that verb succeeded;
# MOCK_IFC_MAC_AFTER=<verb> changes the MAC of MOCK_IFC_MAC_DEV right after that verb;
# MOCK_IFC_NOOP="stp ..." makes the named verbs succeed without any effect.
if [ "\$#" -eq 3 ] && [ -n "\${MOCK_NET_DIR:-}" ] && [ -f "\$MOCK_NET_DIR/ifaces/\$1" ]; then
    case "\$2" in
        addm|deletem|stp|-stp|proto)
            echo "ifconfig \$*" >> "\${IFACE_LOG:-/dev/null}"
            echo "ifconfig \$*" >> "\${CALL_ORDER_LOG:-/dev/null}"
            case " \${MOCK_IFC_FAIL:-} " in *" \$2 "*) echo "ifconfig: \$2 \$3: Operation not permitted" >&2; exit 1 ;; esac
            _f="\$MOCK_NET_DIR/ifaces/\$1"
            _tmp="\${_f}.tmp.\$\$"
            _v="\$2"
            case " \${MOCK_IFC_NOOP:-} " in *" \$2 "*) _v=noop ;; esac
            case "\$_v" in
                noop) : ;;
                addm) printf 'MEMBER=%s|%s\n' "\$3" "143<LEARNING,DISCOVER,AUTOEDGE,AUTOPTP>" >> "\$_f" ;;
                deletem) awk -v m="\$3" '!(\$0 == "MEMBER=" m || index(\$0, "MEMBER=" m "|") == 1)' "\$_f" > "\$_tmp" && mv "\$_tmp" "\$_f" ;;
                stp|-stp)
                    _fl="1c7<LEARNING,DISCOVER,STP,AUTOEDGE,PTP,AUTOPTP>"
                    [ "\$2" = "stp" ] || _fl="143<LEARNING,DISCOVER,AUTOEDGE,AUTOPTP>"
                    awk -v m="\$3" -v fl="\$_fl" '{ if (\$0 == "MEMBER=" m || index(\$0, "MEMBER=" m "|") == 1) print "MEMBER=" m "|" fl; else print }' "\$_f" > "\$_tmp" && mv "\$_tmp" "\$_f" ;;
                proto) : ;;
            esac
            case "\$2" in addm|deletem) grep -c '^MEMBER=' "\$_f" >> "\${MEMBER_COUNT_LOG:-/dev/null}" ;; esac
            if [ "\${MOCK_IFC_GEN_AFTER:-}" = "\$2" ] && [ -n "\${MOCK_IFC_GEN_TRIG:-}" ] && [ -f "\$MOCK_IFC_GEN_TRIG" ]; then
                rm -f "\$MOCK_IFC_GEN_TRIG"
                printf '\n<!-- WebGUI edit during live change -->\n' >> "\$MOCK_XML_FILE"
            fi
            if [ "\${MOCK_IFC_MAC_AFTER:-}" = "\$2" ] && [ -n "\${MOCK_IFC_MAC_DEV:-}" ]; then
                _mf="\$MOCK_NET_DIR/ifaces/\$MOCK_IFC_MAC_DEV"
                sed 's/^MAC=.*/MAC=02:00:00:00:ee:ee/' "\$_mf" > "\$_mf.t" && mv "\$_mf.t" "\$_mf"
            fi
            _chk "\$@"
            exit 0
            ;;
    esac
fi
if [ "\$#" -eq 2 ] && [ "\$2" = "destroy" ]; then
    echo "FORBIDDEN ifconfig \$1 destroy" >> "\${FORBIDDEN_OPS_LOG:-/dev/null}"
    echo "ifconfig \$1 destroy" >> "\${IFACE_LOG:-/dev/null}"
    exit 1
fi
if [ "\$#" -eq 2 ] && { [ "\$2" = "up" ] || [ "\$2" = "down" ]; } && [ -n "\${MOCK_NET_DIR:-}" ] && [ -f "\$MOCK_NET_DIR/ifaces/\$1" ]; then
    echo "ifconfig \$1 \$2" >> "\${IFACE_LOG:-/dev/null}"
    echo "ifconfig \$1 \$2" >> "\${CALL_ORDER_LOG:-/dev/null}"
    case " \${MOCK_IFC_FAIL:-} " in *" \$2 "*) echo "ifconfig: \$2 \$1: Operation not permitted" >&2; exit 1 ;; esac
    if [ "\${MOCK_IFC_GEN_AFTER:-}" = "\$2" ] && [ -n "\${MOCK_IFC_GEN_TRIG:-}" ] && [ -f "\$MOCK_IFC_GEN_TRIG" ]; then
        rm -f "\$MOCK_IFC_GEN_TRIG"
        printf '\n<!-- WebGUI edit during live change -->\n' >> "\$MOCK_XML_FILE"
    fi
    if [ "\${MOCK_IFC_MAC_AFTER:-}" = "\$2" ] && [ -n "\${MOCK_IFC_MAC_DEV:-}" ]; then
        _mf="\$MOCK_NET_DIR/ifaces/\$MOCK_IFC_MAC_DEV"
        sed 's/^MAC=.*/MAC=02:00:00:00:ee:ee/' "\$_mf" > "\$_mf.t" && mv "\$_mf.t" "\$_mf"
    fi
    _f="\$MOCK_NET_DIR/ifaces/\$1"
    _tmp="\${_f}.tmp.\$\$"
    _st=UP; [ "\$2" = "up" ] || _st=DOWN
    sed "s/^FLAGS=.*/FLAGS=\$_st/" "\$_f" > "\$_tmp" && mv "\$_tmp" "\$_f"
    _chk "\$@"
    exit 0
fi
exec "$MOCK_BIN/ifconfig.base" "\$@"
EOF
chmod +x "$MOCK_BIN/ifconfig"

cat > "$MOCK_BIN/xml" <<EOF
#!/bin/sh
[ "\${1:-}" != "ed" ] || echo "xml \$*" >> "\${XML_ED_LOG:-/dev/null}"
exec "$REAL_XMLSTARLET" "\$@"
EOF
cat > "$MOCK_BIN/php" <<EOF
#!/bin/sh
# -n: no php.ini of the host, so no auto_prepend_file (pfSense's config.inc on /tmp/config.cache), no
# include_path entry /etc/inc and no pfSense PHP extension. Production php calls (hash, bcrypt) need
# no extension, and the sandbox sessions get their stubs from their own include path.
exec "$PHP_REAL" -n -d auto_prepend_file= -d auto_append_file= "\$@"
EOF
cat > "$MOCK_BIN/$T_LOCK_TOOL" <<EOF
#!/bin/sh
exec "$T_LOCK_BIN" "\$@"
EOF

# pfSsh.php mock supporting playback pfctxBridgeCreate and restartallwan fault injection.
cat > "$MOCK_BIN/pfSsh.php" <<EOF
#!/bin/sh
echo "pfSsh.php \$*" >> "\${PFSSH_LOG:-/dev/null}"
echo "pfSsh.php \$*" >> "\${CALL_ORDER_LOG:-/dev/null}"
if [ "\${1:-}" = "playback" ] && [ "\${2:-}" = "restartallwan" ]; then
    [ "\${MOCK_RELOAD_FAIL:-0}" != "1" ] || exit 1
    exit 0
fi
if [ "\${1:-}" = "playback" ] && [ "\${2:-}" = "pfctxBridgeCreate" ]; then
    echo "BRIDGE_CREATE if=\${PFCTX_BRIDGE_IF:-} n=\${PFCTX_BRIDGE_N:-} id=\${PFCTX_BRIDGE_ID:-}" >> "\${BR_CREATE_LOG:-/dev/null}"
    [ "\${MOCK_BR_CREATE_FAIL:-0}" != "1" ] || { echo "PFCTX_BRIDGE:configure_failed"; exit 1; }
    _bif="\${PFCTX_BRIDGE_IF:-}"
    [ -n "\$_bif" ] || { echo "PFCTX_BRIDGE:bad_request"; exit 1; }
    # Resolve member devices & STP from committed config.xml to emulate interface_bridge_configure().
    _mroles=\$("$REAL_XMLSTARLET" sel -t -v "//bridges/bridged[bridgeif='\${_bif}'][1]/members" "\${MOCK_XML_FILE:-}" 2>/dev/null || true)
    _enst=\$("$REAL_XMLSTARLET" sel -t -v "count(//bridges/bridged[bridgeif='\${_bif}'][1]/enablestp)" "\${MOCK_XML_FILE:-}" 2>/dev/null || echo 0)
    _mflags="143<LEARNING,DISCOVER,AUTOEDGE,AUTOPTP>"
    [ "\$_enst" = "1" ] && _mflags="1c7<LEARNING,DISCOVER,STP,AUTOEDGE,PTP,AUTOPTP>"
    _bf="\${MOCK_NET_DIR:?}/ifaces/\${_bif}"
    {
        printf 'MAC=58:9c:fc:10:00:01\n'
        printf 'FLAGS=UP\n'
        printf 'DESCR=\n'
    } > "\$_bf"
    grep -qx "\$_bif" "\${MOCK_NET_DIR}/if_order" 2>/dev/null || printf '%s\n' "\$_bif" >> "\${MOCK_NET_DIR}/if_order"
    _cnt=0
    _oifs=\$IFS; IFS=','
    for _r in \$_mroles; do
        IFS=\$_oifs
        _dev=\$("$REAL_XMLSTARLET" sel -t -v "//interfaces/\${_r}/if[1]" "\${MOCK_XML_FILE:-}" 2>/dev/null || true)
        [ -n "\$_dev" ] || { IFS=','; continue; }
        _cnt=\$((_cnt + 1))
        if [ "\${MOCK_BR_CREATE_PARTIAL:-0}" = "1" ] && [ "\$_cnt" -gt 1 ]; then
            IFS=','; continue
        fi
        printf 'MEMBER=%s|%s\n' "\$_dev" "\$_mflags" >> "\$_bf"
        IFS=','
    done
    IFS=\$_oifs
    echo "PFCTX_BRIDGE:ok"
    exit 0
fi
# Live bridge destroy (stage 7): logs the request; MOCK_BR_DESTROY_FAIL=1 fails, MOCK_BR_DESTROY_KEEP=1
# reports ok but leaves the device; otherwise the device disappears and its members stay as they are.
if [ "\${1:-}" = "playback" ] && [ "\${2:-}" = "pfctxBridgeDestroy" ]; then
    echo "BRIDGE_DESTROY if=\${PFCTX_BRIDGE_IF:-} n=\${PFCTX_BRIDGE_N:-} id=\${PFCTX_BRIDGE_ID:-} members=\${PFCTX_BRIDGE_MEMBERS:-}" >> "\${BR_DESTROY_LOG:-/dev/null}"
    [ "\${MOCK_BR_DESTROY_FAIL:-0}" != "1" ] || { echo "PFCTX_BRIDGE:destroy_failed"; exit 1; }
    [ "\${MOCK_BR_DESTROY_KEEP:-0}" = "1" ] || rm -f "\${MOCK_NET_DIR:?}/ifaces/\${PFCTX_BRIDGE_IF:?}"
    echo "PFCTX_BRIDGE:ok"
    exit 0
fi
exit 0
EOF

cat > "$MOCK_BIN/rc.reload_all" <<'EOF'
#!/bin/sh
echo "rc.reload_all $*" >> "${PFSSH_LOG:-/dev/null}"
[ "${MOCK_RELOAD_FAIL:-0}" != "1" ] || exit 1
exit 0
EOF
cat > "$MOCK_BIN/dns-reload" <<'EOF'
#!/bin/sh
exit 0
EOF
# Tripwire for the pfSense DNS reload through /etc/inc: if PFCTX_DNS_RELOAD_CMD is ever missing, the
# reload must not reach the host's PHP API; it fails loudly and records the call.
cat > "$MOCK_BIN/dns-php-tripwire" <<'EOF'
#!/bin/sh
printf '%s\n' "FORBIDDEN dns php tripwire $*" >> "${FORBIDDEN_OPS_LOG:-/dev/null}"
exit 1
EOF
cat > "$MOCK_BIN/sysctl" <<'EOF'
#!/bin/sh
# Bridge filtering tunables are stateful (MOCK_SYSCTL_DIR, defaults pfil_bridge=0, pfil_member=1):
# reads are not logged, writes are logged to SYSCTL_LOG; MOCK_SYSCTL_FAIL="pfil_bridge pfil_member"
# fails the named writes. Any other sysctl call is forbidden.
case "$*" in
    "-n net.link.bridge.pfil_bridge"|"-n net.link.bridge.pfil_member")
        _k="${2##*.}"
        if [ -n "${MOCK_SYSCTL_DIR:-}" ] && [ -f "$MOCK_SYSCTL_DIR/$_k" ]; then
            cat "$MOCK_SYSCTL_DIR/$_k"
        elif [ "$_k" = pfil_bridge ]; then
            echo 0
        else
            echo 1
        fi
        exit 0
        ;;
    net.link.bridge.pfil_bridge=[01]|net.link.bridge.pfil_member=[01])
        echo "sysctl $*" >> "${SYSCTL_LOG:-/dev/null}"
        _k="${1%%=*}"; _k="${_k##*.}"
        case " ${MOCK_SYSCTL_FAIL:-} " in *" $_k "*) echo "sysctl: $_k: Operation not permitted" >&2; exit 1 ;; esac
        [ -z "${MOCK_SYSCTL_DIR:-}" ] || printf '%s\n' "${1#*=}" > "$MOCK_SYSCTL_DIR/$_k"
        exit 0
        ;;
esac
echo "sysctl $*" >> "${SYSCTL_LOG:-/dev/null}"
echo "FORBIDDEN sysctl $*" >> "${FORBIDDEN_OPS_LOG:-/dev/null}"
exit 0
EOF

# Hookable netstat mock (can inject post-commit XML edit, NIC MAC change, foreign live bridge
# (bridge7 with MOCK_FOREIGN_DEV, default vtnet1),
# or leftover apply.pending right after reload-iface.sh when after_reload checkpoint runs).
# The countdown runs while config.xml has bridge0 (or LANGW); with MOCK_POST_RELOAD_NOBR=1 while it
# has no bridge0 (after a removal was committed); with MOCK_POST_RELOAD_MATCH=<grep pattern> while
# config.xml matches it (e.g. the new members after a committed swap).
cat > "$MOCK_BIN/netstat" <<'EOF'
#!/bin/sh
PATH="${T_SYS_PATH:-/usr/bin:/bin}"
if [ -n "${MOCK_POST_RELOAD_HOOK:-}" ] && [ -f "$MOCK_POST_RELOAD_HOOK" ] \
    && [ -n "${MOCK_XML_FILE:-}" ] && [ -f "$MOCK_XML_FILE" ] \
    && if [ -n "${MOCK_POST_RELOAD_MATCH:-}" ]; then grep -q "$MOCK_POST_RELOAD_MATCH" "$MOCK_XML_FILE"; \
       elif [ "${MOCK_POST_RELOAD_NOBR:-0}" = "1" ]; then ! grep -q '<bridgeif>bridge0</bridgeif>' "$MOCK_XML_FILE"; \
       else grep -q '<name>LANGW</name>\|<bridgeif>bridge0</bridgeif>' "$MOCK_XML_FILE" 2>/dev/null; fi; then
    _rem=$(cat "$MOCK_POST_RELOAD_HOOK" 2>/dev/null || echo 1)
    case "$_rem" in ''|*[!0-9]*) _rem=1 ;; esac
    _rem=$((_rem - 1))
    if [ "$_rem" -le 0 ]; then
        rm -f "$MOCK_POST_RELOAD_HOOK"
        case "${MOCK_POST_RELOAD_ACTION:-}" in
            edit_xml)
                printf '\n<!-- post-commit WebGUI edit -->\n' >> "$MOCK_XML_FILE"
                ;;
            swap_mac)
                _tmp="${MOCK_NET_DIR}/ifaces/vtnet1.tmp.$$"
                sed 's/^MAC=.*/MAC=02:00:00:00:ff:ff/' "${MOCK_NET_DIR}/ifaces/vtnet1" > "$_tmp" && mv "$_tmp" "${MOCK_NET_DIR}/ifaces/vtnet1"
                ;;
            foreign_live_br)
                {
                    printf 'MAC=58:9c:fc:10:00:09\nFLAGS=UP\nDESCR=\n'
                    printf 'MEMBER=%s|143<LEARNING,DISCOVER,AUTOEDGE,AUTOPTP>\n' "${MOCK_FOREIGN_DEV:-vtnet1}"
                } > "${MOCK_NET_DIR}/ifaces/bridge7"
                grep -qx 'bridge7' "${MOCK_NET_DIR}/if_order" 2>/dev/null || printf 'bridge7\n' >> "${MOCK_NET_DIR}/if_order"
                ;;
            bridge_ip)
                printf 'IP6=2001:db8::1\n' >> "${MOCK_NET_DIR}/ifaces/bridge0"
                ;;
            stale_pending)
                printf 'pending=1\nreload_all=NO\nreload_iface=YES\n' > "${PFCTX_APPLY_PENDING_FILE}"
                ;;
        esac
    else
        printf '%s\n' "$_rem" > "$MOCK_POST_RELOAD_HOOK"
    fi
fi
echo "Routing tables"
echo "Internet:"
echo "Destination        Gateway            Netif"
if [ -f "${MOCK_ROUTES_FILE:-}" ]; then
    cat "$MOCK_ROUTES_FILE"
fi
exit 0
EOF
chmod +x "$MOCK_BIN/xml" "$MOCK_BIN/php" "$MOCK_BIN/$T_LOCK_TOOL" \
    "$MOCK_BIN/pfSsh.php" "$MOCK_BIN/rc.reload_all" "$MOCK_BIN/dns-reload" \
    "$MOCK_BIN/sysctl" "$MOCK_BIN/netstat"

xsel() { "$REAL_XMLSTARLET" sel -t -v "$1" "$2" 2>/dev/null || true; }
file_md5() { "$REAL_MD5SUM" "$1" | awk '{print $1}'; }
count_lines() { [ -f "$1" ] || { echo 0; return; }; wc -l < "$1" | tr -d '[:space:]'; }

write_xml() {
    _wx_out="$1"; _wx_if="${2:-}"; _wx_extra="${3:-}"
    {
        printf '<?xml version="1.0" encoding="utf-8"?>\n<pfsense>\n'
        printf '  <system>\n    <hostname>pfsense-brlive</hostname>\n    <domain>localdomain</domain>\n'
        printf '    <dnsserver>1.1.1.1</dnsserver>\n    <dnsallowoverride></dnsallowoverride>\n'
        # shellcheck disable=SC2016 # Literal bcrypt hash string in XML fixture.
        printf '    <user><name>admin</name><scope>system</scope><groupname>admins</groupname><bcrypt-hash>$2y$10$abcdefghijklmnopqrstuuABCDEFGHIJKLMNOPQRSTUVWXYZ01234</bcrypt-hash><uid>0</uid></user>\n'
        printf '  </system>\n'
        if [ -n "$_wx_if" ]; then
            printf '  <interfaces>\n%s\n  </interfaces>\n' "$_wx_if"
        else
            printf '  <interfaces/>\n'
        fi
        [ -n "$_wx_extra" ] && printf '%s\n' "$_wx_extra"
        printf '</pfsense>\n'
    } > "$_wx_out"
}

add_nic() {
    netmock_add_iface "$1" "$2" "$3" "${4:-UP}" "" "${5:-}" "${6:-}"
}

add_live_bridge() {
    _alb_dir="$1"; _alb_name="$2"; _alb_flags="$3"; shift 3
    netmock_add_iface "$_alb_dir" "$_alb_name" "58:9c:fc:10:00:01" "$_alb_flags" "" "" ""
    for _alb_m in "$@"; do
        printf 'MEMBER=%s\n' "$_alb_m" >> "$_alb_dir/ifaces/$_alb_name"
    done
}

sandbox() {
    d="$TMPDIR_ROOT/$1"
    mkdir -p "$d/backup" "$d/tmp" "$d/mnt" "$d/modules" "$d/events" "$d/net/ifaces" "$d/var_etc" "$d/ssh"
    for _v in PFCTX_EVENT_TYPE PFCTX_RERUN_COUNT PFCTX_LOCK_INHERITED _pfctx_rl_dir _pfctx_rl_pid \
              PFCTX_CLAIMED_EVENTS PFCTX_ERROR_CLASS PFCTX_ERROR_REASON PF_CONTEXT PF_CONTEXT_LOG_LEVEL \
              NETWORK WAN_GATEWAY WAN_IF LAN_IF RC_RELOAD_ALL RC_RELOAD_IFACE \
              MOCK_RELOAD_FAIL MOCK_BR_CREATE_FAIL MOCK_BR_CREATE_PARTIAL \
              MOCK_POST_RELOAD_HOOK MOCK_POST_RELOAD_ACTION MOCK_POST_RELOAD_NOBR \
              MOCK_BR_DESTROY_FAIL MOCK_BR_DESTROY_KEEP MOCK_IFC_HOOK MOCK_IFC_FAIL MOCK_IFC_GEN_AFTER MOCK_IFC_GEN_TRIG \
              MOCK_IFC_MAC_AFTER MOCK_IFC_MAC_DEV MOCK_IFC_NOOP MOCK_FOREIGN_DEV MOCK_POST_RELOAD_MATCH; do
        unset "$_v" 2>/dev/null || true
    done
    xml_file="$d/config.xml"
    BRIDGES_FILE="$d/bridges"
    LOG="$d/ctx.log"
    _def_ifaces='    <lan>
      <descr>LAN</descr>
      <enable/>
      <if>vtnet0</if>
      <spoofmac>02:00:00:00:00:11</spoofmac>
      <ipaddr>192.168.1.10</ipaddr>
      <subnet>24</subnet>
    </lan>'
    write_xml "$xml_file" "${2-$_def_ifaces}" "${3:-}" || return 1
    : > "$LOG"
    : > "$d/firstboot"
    : > "$d/cd0"
    : > "$d/net/if_order"
    printf 'nameserver 1.1.1.1\n' > "$d/resolv.conf"
    printf 'pfsense-brlive\n' > "$d/net/hostname"
    printf '192.168.1.0/24\tlink#1\tvtnet0\n' > "$d/net/routes"
    echo "Enabled" > "$d/pfctl.state"
    netmock_add_iface "$d/net" vtnet0 "02:00:00:00:00:11" UP "LAN" "192.168.1.10" "255.255.255.0"
    add_nic "$d/net" vtnet1 "02:00:00:00:00:22" DOWN
    add_nic "$d/net" vtnet2 "02:00:00:00:00:33" DOWN
    # shellcheck disable=SC2031
    export TMPDIR="$d/tmp" PFCTX_LOG="$LOG" PFCTX_LOGLEVEL_FILE="$d/loglevel" \
        PFCTX_BRIDGES_FILE="$BRIDGES_FILE" \
        PFCTX_CONFIG_LOCK="$d/config.lock" PFCTX_CONFIG_CACHE="$d/config.cache" \
        PFCTX_RUN_LOCK="$d/pfcontext.lock" PFCTX_EVENT_DIR="$d/events" PFCTX_LOCK_TIMEOUT=5 \
        PFCTX_MODULES_DIR="$d/modules" PFCTX_CONTEXT_BIN="$d/ContextOnly" \
        PFCTX_FIRSTBOOT_FLAG="$d/firstboot" PFCTX_RESIZE_LOCK="$d/resize.lock" PFCTX_PKG_BUSY_FILE="$d/pkg.busy" \
        PFCTX_BOOTING_FILE="$d/booting" PFCTX_VAR_ETC_DIR="$d/var_etc" PFCTX_RESOLV_CONF="$d/resolv.conf" \
        PFCTX_DNS_PENDING_FILE="$d/pfcontext.dns.pending" PFCTX_APPLY_PENDING_FILE="$d/pfcontext.apply.pending" \
        PFCTX_DNS_RELOAD_CMD="$MOCK_BIN/dns-reload" PFCTX_PF_PID_FILE="$d/pfctlcontext.pid" \
        PFCTX_PFSENSE_INC_DIR="$d/pfsense_inc_absent" PFCTX_DNS_PHP_BIN="$MOCK_BIN/dns-php-tripwire" \
        AUTHORIZED_KEYS_FILE="$d/authorized_keys" MOCK_XML_FILE="$xml_file" MOCK_NET_DIR="$d/net" \
        MOCK_HOSTNAME_FILE="$d/net/hostname" MOCK_ROUTES_FILE="$d/net/routes" MOCK_PFCTL_STATE_FILE="$d/pfctl.state" \
        IFACE_LOG="$d/iface.log" ROUTE_LOG="$d/route.log" SYSCTL_LOG="$d/sysctl.log" \
        CALL_ORDER_LOG="$d/order.log" BR_CREATE_LOG="$d/br_create.log" BR_DESTROY_LOG="$d/br_destroy.log" \
        MEMBER_COUNT_LOG="$d/members.log" MEMBER_STP_LOG="$d/members_stp.log" \
        HOSTNAME_LOG="$d/hostname.log" PFCTL_LOG="$d/pfctl.log" \
        XML_ED_LOG="$d/xmled.log" PFSSH_LOG="$d/pfssh.log" FORBIDDEN_OPS_LOG="$d/forbidden.log"
    mkdir -p "$d/sysctl"
    unset MOCK_SYSCTL_FAIL 2>/dev/null || true
    export MOCK_SYSCTL_DIR="$d/sysctl"
    netmock_patch_tree "$d" "$SRC_DIR" "$CONTEXT_ONLY" "$MOCK_BIN" "$MOCK_BIN:$T_SYS_PATH" || return 1
}

write_ctx() { printf '%s\n' "$1" > "$d/mnt/context.sh"; }
run_ctx() { sh "$d/ContextOnly" "$@"; }

# ---------------------------------------------------------------- 1
# Live creation of absent own bridge (RSTP=YES & RSTP=NO):
# exact order (members up -> pfctxBridgeCreate), topology verified,
# repeat run is strict UNCHANGED no-op, zero reload/sysctl/route mutations.
t01() {
    sandbox t01a || return 1
    write_ctx "NETWORK='YES'
ETH0_MAC='02:00:00:00:00:11'
ETH0_IP='192.168.1.10'
ETH0_MASK='255.255.255.0'
ETH0_TYPE='lan'
ETH1_MAC='02:00:00:00:00:22'
ETH2_MAC='02:00:00:00:00:33'
BRIDGE0='ETH1,ETH2'"
    run_ctx || return 1

    # Verify exact call sequence: members up BEFORE pfctxBridgeCreate.
    _want_ord="ifconfig vtnet1 up
ifconfig vtnet2 up
pfSsh.php playback pfctxBridgeCreate"
    if [ "$(cat "$CALL_ORDER_LOG" 2>/dev/null)" != "$_want_ord" ] \
        || [ "$(count_lines "$BR_CREATE_LOG")" -ne 1 ] \
        || ! grep -q '^BRIDGE_CREATE if=bridge0 n=0 id=[0-9a-f]\{8\}$' "$BR_CREATE_LOG" \
        || [ ! -f "$d/net/ifaces/bridge0" ] \
        || grep -qE 'restartallwan|rc\.reload_all' "$PFSSH_LOG" 2>/dev/null \
        || [ "$(cat "$SYSCTL_LOG" 2>/dev/null)" != "$BRF_WRITES" ] \
        || [ "$(count_lines "$ROUTE_LOG")" -ne 0 ] \
        || ! grep -q '\[INFO\].*Created live bridge BRIDGE0' "$LOG"; then
        echo "t01a live create failed"; return 1
    fi

    # Repeat run: bridge0 already exists and matches -> 0 ifconfig, 0 pfSsh, UNCHANGED!
    : > "$CALL_ORDER_LOG"
    : > "$BR_CREATE_LOG"
    : > "$XML_ED_LOG"
    run_ctx || return 1
    if [ "$(count_lines "$CALL_ORDER_LOG")" -ne 0 ] \
        || [ "$(count_lines "$BR_CREATE_LOG")" -ne 0 ] \
        || [ "$(count_lines "$XML_ED_LOG")" -ne 0 ]; then
        echo "t01a repeat run touched live bridge"; return 1
    fi

    # (b) RSTP=NO creates live bridge without STP flags and passes topology verification.
    sandbox t01b || return 1
    write_ctx "NETWORK='YES'
ETH0_MAC='02:00:00:00:00:11'
ETH0_IP='192.168.1.10'
ETH0_MASK='255.255.255.0'
ETH0_TYPE='lan'
ETH1_MAC='02:00:00:00:00:22'
ETH2_MAC='02:00:00:00:00:33'
BRIDGE0='ETH1,ETH2'
BRIDGE0_RSTP='NO'"
    run_ctx || return 1
    if [ "$(count_lines "$BR_CREATE_LOG")" -ne 1 ] \
        || grep -q 'STP' "$d/net/ifaces/bridge0" \
        || ! grep -q '\[INFO\].*Created live bridge BRIDGE0' "$LOG"; then
        echo "t01b RSTP=NO live create failed"; return 1
    fi
}

# ---------------------------------------------------------------- 2
# Live creation after --early (XML_COMMIT_STATE=UNCHANGED):
# --early writes XML only (0 live calls), then normal run creates absent bridge0 live.
t02() {
    sandbox t02 || return 1
    write_ctx "NETWORK='YES'
ETH0_MAC='02:00:00:00:00:11'
ETH0_IP='192.168.1.10'
ETH0_MASK='255.255.255.0'
ETH0_TYPE='lan'
ETH1_MAC='02:00:00:00:00:22'
ETH2_MAC='02:00:00:00:00:33'
BRIDGE0='ETH1,ETH2'"
    run_ctx --early || return 1
    if [ "$(count_lines "$BR_CREATE_LOG")" -ne 0 ] || [ -f "$d/net/ifaces/bridge0" ]; then
        echo "t02 early touched live bridge"; return 1
    fi
    : > "$XML_ED_LOG"
    run_ctx || return 1
    if [ "$(count_lines "$XML_ED_LOG")" -ne 0 ] \
        || [ "$(count_lines "$BR_CREATE_LOG")" -ne 1 ] \
        || [ ! -f "$d/net/ifaces/bridge0" ]; then
        echo "t02 normal run after early did not create bridge on UNCHANGED"; return 1
    fi
}

# ---------------------------------------------------------------- 3
# Existing live bridgeN differs from config.xml (an incomplete member set, or a member DOWN):
# NEVER destroy or recreate; log WARN "after reboot"; exit 0. (Stage 7: an STP difference alone is
# changed in place, case 14.)
t03() {
    _if='    <lan><descr>LAN</descr><enable/><if>vtnet0</if><spoofmac>02:00:00:00:00:11</spoofmac><ipaddr>192.168.1.10</ipaddr><subnet>24</subnet></lan>
    <opt1><descr>OPT1</descr><enable/><if>vtnet1</if><spoofmac>02:00:00:00:00:22</spoofmac></opt1>
    <opt2><descr>OPT2</descr><enable/><if>vtnet2</if><spoofmac>02:00:00:00:00:33</spoofmac></opt2>
    <opt3><descr>BRIDGE0</descr><enable/><if>bridge0</if></opt3>'
    _ex='  <bridges><bridged><members>opt1,opt2</members><descr>pfcontext BRIDGE0 #a1b2c3d4</descr><bridgeif>bridge0</bridgeif><enablestp/><proto>rstp</proto><stp>opt1,opt2</stp></bridged></bridges>'
    _ctx="NETWORK='YES'
ETH0_MAC='02:00:00:00:00:11'
ETH0_IP='192.168.1.10'
ETH0_MASK='255.255.255.0'
ETH0_TYPE='lan'
ETH1_MAC='02:00:00:00:00:22'
ETH2_MAC='02:00:00:00:00:33'
BRIDGE0='ETH1,ETH2'"

    for _k in diff_members member_down; do
        sandbox "t03_$_k" "$_if" "$_ex" || return 1
        printf 'confirmed|0|a1b2c3d4|bridge0|02:00:00:00:00:22|02:00:00:00:00:33\n' > "$BRIDGES_FILE"
        sed 's/^FLAGS=.*/FLAGS=UP/' "$d/net/ifaces/vtnet1" > "$d/net/ifaces/vtnet1.t" && mv "$d/net/ifaces/vtnet1.t" "$d/net/ifaces/vtnet1"
        sed 's/^FLAGS=.*/FLAGS=UP/' "$d/net/ifaces/vtnet2" > "$d/net/ifaces/vtnet2.t" && mv "$d/net/ifaces/vtnet2.t" "$d/net/ifaces/vtnet2"
        case "$_k" in
            diff_members)
                add_live_bridge "$d/net" bridge0 UP "vtnet1|1c7<LEARNING,DISCOVER,STP,AUTOEDGE,PTP,AUTOPTP>" ;;
            member_down)
                sed 's/^FLAGS=.*/FLAGS=DOWN/' "$d/net/ifaces/vtnet2" > "$d/net/ifaces/vtnet2.t" && mv "$d/net/ifaces/vtnet2.t" "$d/net/ifaces/vtnet2"
                add_live_bridge "$d/net" bridge0 UP \
                    "vtnet1|1c7<LEARNING,DISCOVER,STP,AUTOEDGE,PTP,AUTOPTP>" \
                    "vtnet2|1c7<LEARNING,DISCOVER,STP,AUTOEDGE,PTP,AUTOPTP>" ;;
        esac
        write_ctx "$_ctx"
        run_ctx || { echo "t03_$_k rc!=0"; return 1; }
        if [ "$(count_lines "$BR_CREATE_LOG")" -ne 0 ] \
            || [ "$(count_lines "$IFACE_LOG")" -ne 0 ] \
            || [ "$(count_lines "$FORBIDDEN_OPS_LOG")" -ne 0 ] \
            || ! grep -q '\[WARN\].*BRIDGE0.*reboot' "$LOG"; then
            echo "t03_$_k recreated or missed WARN"; return 1
        fi
    done
}

# ---------------------------------------------------------------- 4
# External config.xml generation change after commit -> live bridge creation REFUSED!
t04() {
    sandbox t04 || return 1
    printf '2\n' > "$d/hook.trig"
    write_ctx "NETWORK='YES'
ETH0_MAC='02:00:00:00:00:11'
ETH0_IP='192.168.1.10'
ETH0_MASK='255.255.255.0'
ETH0_TYPE='lan'
ETH1_MAC='02:00:00:00:00:22'
ETH2_MAC='02:00:00:00:00:33'
BRIDGE0='ETH1,ETH2'"
    export PFCTX_MAX_RERUNS=0 MOCK_POST_RELOAD_HOOK="$d/hook.trig" MOCK_POST_RELOAD_ACTION="edit_xml"
    run_ctx || { unset PFCTX_MAX_RERUNS MOCK_POST_RELOAD_HOOK MOCK_POST_RELOAD_ACTION; return 1; }
    unset PFCTX_MAX_RERUNS MOCK_POST_RELOAD_HOOK MOCK_POST_RELOAD_ACTION
    if [ "$(count_lines "$BR_CREATE_LOG")" -ne 0 ] \
        || [ "$(count_lines "$IFACE_LOG")" -ne 0 ] \
        || ! grep -q '\[WARN\].*generation' "$LOG"; then
        echo "t04 created bridge after XML generation changed"; return 1
    fi
}

# ---------------------------------------------------------------- 5
# Live member MAC changed OR member joined a foreign live bridge before live apply -> REFUSED!
t05() {
    # (a) Member NIC MAC swapped after commit.
    sandbox t05a || return 1
    printf '2\n' > "$d/hook.trig"
    write_ctx "NETWORK='YES'
ETH0_MAC='02:00:00:00:00:11'
ETH0_IP='192.168.1.10'
ETH0_MASK='255.255.255.0'
ETH0_TYPE='lan'
ETH1_MAC='02:00:00:00:00:22'
ETH2_MAC='02:00:00:00:00:33'
BRIDGE0='ETH1,ETH2'"
    export PFCTX_MAX_RERUNS=0 MOCK_POST_RELOAD_HOOK="$d/hook.trig" MOCK_POST_RELOAD_ACTION="swap_mac"
    run_ctx || { unset PFCTX_MAX_RERUNS MOCK_POST_RELOAD_HOOK MOCK_POST_RELOAD_ACTION; return 1; }
    unset PFCTX_MAX_RERUNS MOCK_POST_RELOAD_HOOK MOCK_POST_RELOAD_ACTION
    if [ "$(count_lines "$BR_CREATE_LOG")" -ne 0 ] \
        || [ "$(count_lines "$IFACE_LOG")" -ne 0 ] \
        || ! grep -q '\[WARN\].*BRIDGE0' "$LOG"; then
        echo "t05a created bridge after member MAC changed"; return 1
    fi

    # (b) Member NIC joined foreign live bridge7 after commit.
    sandbox t05b || return 1
    printf '2\n' > "$d/hook.trig"
    write_ctx "NETWORK='YES'
ETH0_MAC='02:00:00:00:00:11'
ETH0_IP='192.168.1.10'
ETH0_MASK='255.255.255.0'
ETH0_TYPE='lan'
ETH1_MAC='02:00:00:00:00:22'
ETH2_MAC='02:00:00:00:00:33'
BRIDGE0='ETH1,ETH2'"
    export PFCTX_MAX_RERUNS=0 MOCK_POST_RELOAD_HOOK="$d/hook.trig" MOCK_POST_RELOAD_ACTION="foreign_live_br"
    run_ctx || { unset PFCTX_MAX_RERUNS MOCK_POST_RELOAD_HOOK MOCK_POST_RELOAD_ACTION; return 1; }
    unset PFCTX_MAX_RERUNS MOCK_POST_RELOAD_HOOK MOCK_POST_RELOAD_ACTION
    if [ "$(count_lines "$BR_CREATE_LOG")" -ne 0 ] \
        || [ "$(count_lines "$IFACE_LOG")" -ne 0 ] \
        || ! grep -q '\[WARN\].*bridge7' "$LOG"; then
        echo "t05b created bridge while member in foreign live bridge7"; return 1
    fi
}

# ---------------------------------------------------------------- 6
# Deferred / failed reload blocks live bridge creation (both failed restartallwan
# and leftover PFCTX_APPLY_PENDING_FILE after reload).
t06() {
    # (a) Explicit RC_RELOAD_IFACE=YES fails -> CONTEXT_ERROR=YES -> bridge NOT created live.
    sandbox t06a || return 1
    write_ctx "NETWORK='YES'
ETH0_MAC='02:00:00:00:00:11'
ETH0_IP='192.168.1.10'
ETH0_MASK='255.255.255.0'
ETH0_TYPE='lan'
ETH1_MAC='02:00:00:00:00:22'
ETH2_MAC='02:00:00:00:00:33'
BRIDGE0='ETH1,ETH2'
RC_RELOAD_IFACE='YES'"
    _rc=0
    export MOCK_RELOAD_FAIL=1
    run_ctx || _rc=$?
    unset MOCK_RELOAD_FAIL
    if [ "$_rc" -eq 0 ] || [ "$(count_lines "$BR_CREATE_LOG")" -ne 0 ]; then
        echo "t06a created bridge despite failed reload (rc=$_rc)"; return 1
    fi

    # (b) Leftover PFCTX_APPLY_PENDING_FILE present before live bridge apply -> refused with WARN.
    sandbox t06b || return 1
    printf '2\n' > "$d/hook.trig"
    write_ctx "NETWORK='YES'
ETH0_MAC='02:00:00:00:00:11'
ETH0_IP='192.168.1.10'
ETH0_MASK='255.255.255.0'
ETH0_TYPE='lan'
ETH1_MAC='02:00:00:00:00:22'
ETH2_MAC='02:00:00:00:00:33'
BRIDGE0='ETH1,ETH2'"
    export PFCTX_MAX_RERUNS=0 MOCK_POST_RELOAD_HOOK="$d/hook.trig" MOCK_POST_RELOAD_ACTION="stale_pending"
    run_ctx || { unset PFCTX_MAX_RERUNS MOCK_POST_RELOAD_HOOK MOCK_POST_RELOAD_ACTION; return 1; }
    unset PFCTX_MAX_RERUNS MOCK_POST_RELOAD_HOOK MOCK_POST_RELOAD_ACTION
    if [ "$(count_lines "$BR_CREATE_LOG")" -ne 0 ] \
        || ! grep -q '\[WARN\].*pending' "$LOG"; then
        echo "t06b created bridge despite pending reload marker"; return 1
    fi
}

# ---------------------------------------------------------------- 7
# Creation failure: ERROR + TRANSIENT (bridge_create_failed) + rc=1 + NO XML rollback;
# if device appeared incomplete -> WARN "reboot required", and next run does NOT recreate it.
t07() {
    # (a) pfctxBridgeCreate fails cleanly (no bridge0 created).
    sandbox t07a || return 1
    write_ctx "NETWORK='YES'
ETH0_MAC='02:00:00:00:00:11'
ETH0_IP='192.168.1.10'
ETH0_MASK='255.255.255.0'
ETH0_TYPE='lan'
ETH1_MAC='02:00:00:00:00:22'
ETH2_MAC='02:00:00:00:00:33'
BRIDGE0='ETH1,ETH2'"
    _rc=0
    export MOCK_BR_CREATE_FAIL=1
    run_ctx || _rc=$?
    unset MOCK_BR_CREATE_FAIL
    if [ "$_rc" -eq 0 ] \
        || [ "$(xsel '//bridges/bridged[1]/bridgeif' "$xml_file")" != "bridge0" ] \
        || ! grep -q '^confirmed|0|' "$BRIDGES_FILE" \
        || ! grep -q '\[ERROR\].*BRIDGE0' "$LOG"; then
        echo "t07a failure rolled back XML or missed ERROR (rc=$_rc)"; return 1
    fi

    # (b) pfctxBridgeCreate leaves incomplete bridge0 (only 1 member) -> WARN reboot + ERROR + rc=1;
    #     next run sees bridge0 already exists & differs -> does NOT recreate, WARN reboot, rc=0!
    sandbox t07b || return 1
    write_ctx "NETWORK='YES'
ETH0_MAC='02:00:00:00:00:11'
ETH0_IP='192.168.1.10'
ETH0_MASK='255.255.255.0'
ETH0_TYPE='lan'
ETH1_MAC='02:00:00:00:00:22'
ETH2_MAC='02:00:00:00:00:33'
BRIDGE0='ETH1,ETH2'"
    _rc=0
    export MOCK_BR_CREATE_PARTIAL=1
    run_ctx || _rc=$?
    unset MOCK_BR_CREATE_PARTIAL
    if [ "$_rc" -eq 0 ] \
        || [ "$(xsel '//bridges/bridged[1]/bridgeif' "$xml_file")" != "bridge0" ] \
        || ! grep -q '\[WARN\].*BRIDGE0.*reboot' "$LOG" \
        || ! grep -q '\[ERROR\].*BRIDGE0' "$LOG"; then
        echo "t07b partial bridge handling failed (rc=$_rc)"; return 1
    fi
    : > "$BR_CREATE_LOG"
    : > "$LOG"
    run_ctx || return 1
    if [ "$(count_lines "$BR_CREATE_LOG")" -ne 0 ] \
        || ! grep -q '\[WARN\].*BRIDGE0.*reboot' "$LOG"; then
        echo "t07b retry attempted to recreate incomplete bridge0"; return 1
    fi
}

# ---------------------------------------------------------------- 8
# Direct PHP playback unit test of etc/phpshellsessions/pfctxBridgeCreate with pfSense stubs:
# interface_bridge_configure() is VOID (returns null, matching pfSense); verifies:
# - void-return + bridge created with both members -> PFCTX_BRIDGE:ok (exact call order);
# - void-return + bridge NOT created -> PFCTX_BRIDGE:configure_failed (no filter_configure);
# - void-return + missing member -> PFCTX_BRIDGE:configure_failed (no filter_configure);
# - already_exists / not_found / bad_request refusals.
t08() {
    [ -f "$BRIDGE_PHP" ] || { echo "t08 missing $BRIDGE_PHP"; return 1; }
    _d="$TMPDIR_ROOT/t08"
    mkdir -p "$_d/inc"
    cat > "$_d/ifconfig" <<'EOF'
#!/bin/sh
if [ "$#" -eq 1 ]; then
    [ -f "${STUB_STATE_DIR}/created" ] || exit 1
    printf '%s: flags=8843<UP,BROADCAST,RUNNING,SIMPLEX,MULTICAST> metric 0 mtu 1500\n' "$1"
    printf '\tmember: vtnet1 flags=1c7<LEARNING,DISCOVER,STP,AUTOEDGE,PTP,AUTOPTP>\n'
    if [ "${STUB_ONE_MEMBER:-0}" != "1" ]; then
        printf '\tmember: vtnet2 flags=1c7<LEARNING,DISCOVER,STP,AUTOEDGE,PTP,AUTOPTP>\n'
    fi
    exit 0
fi
exit 0
EOF
    chmod +x "$_d/ifconfig"
    cat > "$_d/inc/config.inc" <<'EOF'
<?php
$GLOBALS['__calls'] = [];
function config_read_file($force = false) { $GLOBALS['__calls'][] = 'config_read_file'; }
function config_get_path($path, $default = null) {
    if ($path === 'bridges/bridged') {
        return [
            ['bridgeif' => 'bridge0', 'members' => 'opt1,opt2', 'descr' => 'pfcontext BRIDGE0 #a1b2c3d4', 'enablestp' => '', 'proto' => 'rstp', 'stp' => 'opt1,opt2']
        ];
    }
    if ($path === 'interfaces/opt1/if') return 'vtnet1';
    if ($path === 'interfaces/opt2/if') return 'vtnet2';
    return $default;
}
EOF
    cat > "$_d/inc/functions.inc" <<'EOF'
<?php
function mwexec($cmd) { $GLOBALS['__calls'][] = "mwexec:$cmd"; return 0; }
EOF
    cat > "$_d/inc/interfaces.inc" <<'EOF'
<?php
function does_interface_exist($if) {
    if (getenv('STUB_EXISTS') === '1') return true;
    return file_exists(getenv('STUB_STATE_DIR') . '/created');
}
function interface_bridge_configure($br) {
    $GLOBALS['__calls'][] = 'interface_bridge_configure:' . $br['bridgeif'];
    if (getenv('STUB_CREATE_FAIL') !== '1') {
        file_put_contents(getenv('STUB_STATE_DIR') . '/created', "1\n");
    }
    /* void return (null), matching pfSense interfaces.inc */
}
EOF
    cat > "$_d/inc/filter.inc" <<'EOF'
<?php
function filter_configure() { $GLOBALS['__calls'][] = 'filter_configure'; return 0; }
EOF
    # shellcheck disable=SC2016 # Literal PHP variable name inside single-quoted printf.
    { printf '<?php\nset_include_path(%s . PATH_SEPARATOR . get_include_path());\nif (function_exists("config_read_file") || function_exists("config_get_path") || function_exists("mwexec") || function_exists("does_interface_exist") || function_exists("interface_bridge_configure") || function_exists("filter_configure")) { echo "STUB_CONFLICT\\n"; exit(2); }\n' "'$_d/inc'"; cat "$BRIDGE_PHP"; printf '\necho "CALLS=" . implode(",", $GLOBALS["__calls"]) . "\\n";\n'; } > "$_d/run.php"

    # (a) void-return, bridge created with both members -> PFCTX_BRIDGE:ok
    mkdir -p "$_d/s1"
    _out=$(STUB_STATE_DIR="$_d/s1" PFCTX_IFCONFIG_BIN="$_d/ifconfig" PFCTX_BRIDGE_IF=bridge0 PFCTX_BRIDGE_N=0 PFCTX_BRIDGE_ID=a1b2c3d4 "$PHP_REAL" -n "$_d/run.php" 2>&1) || return 1
    if ! printf '%s\n' "$_out" | grep -qx 'PFCTX_BRIDGE:ok' \
        || ! printf '%s\n' "$_out" | grep -q 'CALLS=config_read_file,interface_bridge_configure:bridge0,mwexec:.*ifconfig.*bridge0.* up,filter_configure'; then
        echo "t08a void-return happy path mismatch: $_out"; return 1
    fi

    # (b) void-return, bridge NOT created -> PFCTX_BRIDGE:configure_failed (no filter_configure)
    mkdir -p "$_d/s2"
    _out_f=$(STUB_STATE_DIR="$_d/s2" STUB_CREATE_FAIL=1 PFCTX_IFCONFIG_BIN="$_d/ifconfig" PFCTX_BRIDGE_IF=bridge0 PFCTX_BRIDGE_N=0 PFCTX_BRIDGE_ID=a1b2c3d4 "$PHP_REAL" -n "$_d/run.php" 2>&1) || return 1
    if ! printf '%s\n' "$_out_f" | grep -qx 'PFCTX_BRIDGE:configure_failed' \
        || printf '%s\n' "$_out_f" | grep -q 'filter_configure'; then
        echo "t08b void-return missing bridge mismatch: $_out_f"; return 1
    fi

    # (c) void-return, bridge created with only 1 member -> PFCTX_BRIDGE:configure_failed
    mkdir -p "$_d/s3"
    _out_m=$(STUB_STATE_DIR="$_d/s3" STUB_ONE_MEMBER=1 PFCTX_IFCONFIG_BIN="$_d/ifconfig" PFCTX_BRIDGE_IF=bridge0 PFCTX_BRIDGE_N=0 PFCTX_BRIDGE_ID=a1b2c3d4 "$PHP_REAL" -n "$_d/run.php" 2>&1) || return 1
    if ! printf '%s\n' "$_out_m" | grep -qx 'PFCTX_BRIDGE:configure_failed' \
        || printf '%s\n' "$_out_m" | grep -q 'filter_configure'; then
        echo "t08c void-return incomplete members mismatch: $_out_m"; return 1
    fi

    mkdir -p "$_d/s4"
    _out2=$(STUB_STATE_DIR="$_d/s4" STUB_EXISTS=1 PFCTX_IFCONFIG_BIN="$_d/ifconfig" PFCTX_BRIDGE_IF=bridge0 PFCTX_BRIDGE_N=0 PFCTX_BRIDGE_ID=a1b2c3d4 "$PHP_REAL" -n "$_d/run.php" 2>&1) || return 1
    if ! printf '%s\n' "$_out2" | grep -qx 'PFCTX_BRIDGE:already_exists' \
        || printf '%s\n' "$_out2" | grep -q 'interface_bridge_configure'; then
        echo "t08 already_exists still called configure: $_out2"; return 1
    fi

    _out3=$(STUB_STATE_DIR="$_d/s4" PFCTX_IFCONFIG_BIN="$_d/ifconfig" PFCTX_BRIDGE_IF=bridge0 PFCTX_BRIDGE_N=0 PFCTX_BRIDGE_ID=deadbeef "$PHP_REAL" -n "$_d/run.php" 2>&1) || return 1
    if ! printf '%s\n' "$_out3" | grep -qx 'PFCTX_BRIDGE:not_found' \
        || printf '%s\n' "$_out3" | grep -q 'interface_bridge_configure'; then
        echo "t08 wrong id still called configure: $_out3"; return 1
    fi

    _out4=$(STUB_STATE_DIR="$_d/s4" PFCTX_IFCONFIG_BIN="$_d/ifconfig" PFCTX_BRIDGE_IF='bad;if' PFCTX_BRIDGE_N=0 PFCTX_BRIDGE_ID=a1b2c3d4 "$PHP_REAL" -n "$_d/run.php" 2>&1) || return 1
    if ! printf '%s\n' "$_out4" | grep -qx 'PFCTX_BRIDGE:bad_request' \
        || printf '%s\n' "$_out4" | grep -q 'interface_bridge_configure'; then
        echo "t08 bad_request still called configure: $_out4"; return 1
    fi
}

# ---------------------------------------------------------------- 9
# LAN, live routes and restartallwan/rc.reload_all are completely untouched; the only sysctl
# writes are the own bridge filtering ones during live bridge creation.
t09() {
    sandbox t09 || return 1
    printf 'default\t192.168.1.1\tvtnet0\n192.168.1.0/24\tlink#1\tvtnet0\n' > "$d/net/routes"
    _rmd5=$(file_md5 "$d/net/routes")
    write_ctx "NETWORK='YES'
ETH0_MAC='02:00:00:00:00:11'
ETH0_IP='192.168.1.10'
ETH0_MASK='255.255.255.0'
ETH0_TYPE='lan'
ETH1_MAC='02:00:00:00:00:22'
ETH2_MAC='02:00:00:00:00:33'
BRIDGE0='ETH1,ETH2'"
    run_ctx || return 1
    if [ "$(count_lines "$BR_CREATE_LOG")" -ne 1 ] \
        || [ "$(file_md5 "$d/net/routes")" != "$_rmd5" ] \
        || [ "$(count_lines "$ROUTE_LOG")" -ne 0 ] \
        || [ "$(cat "$SYSCTL_LOG" 2>/dev/null)" != "$BRF_WRITES" ] \
        || [ "$(count_lines "$FORBIDDEN_OPS_LOG")" -ne 0 ] \
        || grep -qE 'restartallwan|rc\.reload_all' "$PFSSH_LOG" 2>/dev/null \
        || [ "$(xsel '//interfaces/lan/ipaddr' "$xml_file")" != "192.168.1.10" ]; then
        echo "t09 LAN/routes/sysctl/reload touched"; return 1
    fi
}

# ---------------------------------------------------------------- 10
# Packaging contract: pfctxBridgeCreate exists, passes php -l, and is registered in
# build-package.sh and tests/test_packaging.sh.
t10() {
    [ -f "$BRIDGE_PHP" ] || { echo "t10 missing $BRIDGE_PHP"; return 1; }
    { printf '<?php\n'; cat "$BRIDGE_PHP"; } > "$TMPDIR_ROOT/t10.php"
    "$PHP_REAL" -n -l "$TMPDIR_ROOT/t10.php" >/dev/null 2>&1 || { echo "t10 php -l failed"; return 1; }
    grep -q 'etc/phpshellsessions/pfctxBridgeCreate' "$BUILD_PKG" || { echo "t10 missing in build-package.sh"; return 1; }
    grep -q '/etc/phpshellsessions/pfctxBridgeCreate' "$TEST_PKG" || { echo "t10 missing in test_packaging.sh"; return 1; }
    [ -f "$DESTROY_PHP" ] || { echo "t10 missing $DESTROY_PHP"; return 1; }
    { printf '<?php\n'; cat "$DESTROY_PHP"; } > "$TMPDIR_ROOT/t10d.php"
    "$PHP_REAL" -n -l "$TMPDIR_ROOT/t10d.php" >/dev/null 2>&1 || { echo "t10 php -l pfctxBridgeDestroy failed"; return 1; }
    grep -q 'etc/phpshellsessions/pfctxBridgeDestroy' "$BUILD_PKG" || { echo "t10 pfctxBridgeDestroy missing in build-package.sh"; return 1; }
    grep -q '/etc/phpshellsessions/pfctxBridgeDestroy' "$TEST_PKG" || { echo "t10 pfctxBridgeDestroy missing in test_packaging.sh"; return 1; }
}

# ---------------------------------------------------------------- bridge filtering (contract v1)
BRF_D='pfcontext bridge filtering'
BRF_OWN_ITEMS="net.link.bridge.pfil_bridge=1|$BRF_D
net.link.bridge.pfil_member=0|$BRF_D"
BRF_WRITES='sysctl net.link.bridge.pfil_bridge=1
sysctl net.link.bridge.pfil_member=0'
# Items of /pfsense/sysctl in document order as "tunable=value|descr". Args: $1 - XML file.
brf_items() { "$REAL_XMLSTARLET" sel -t -m '/pfsense/sysctl/item' -v 'tunable' -o '=' -v 'value' -o '|' -v 'descr' -n "$1" 2>/dev/null || true; }
BRF_CTX="NETWORK='YES'
ETH0_MAC='02:00:00:00:00:11'
ETH0_IP='192.168.1.10'
ETH0_MASK='255.255.255.0'
ETH0_TYPE='lan'
ETH1_MAC='02:00:00:00:00:22'
ETH2_MAC='02:00:00:00:00:33'
BRIDGE0='ETH1,ETH2'"
BRF_LAN='    <lan><descr>LAN</descr><enable/><if>vtnet0</if><spoofmac>02:00:00:00:00:11</spoofmac><ipaddr>192.168.1.10</ipaddr><subnet>24</subnet></lan>'
# A log line matching $1 (grep -E) exists and appears at most once per pass ([RUN:id]; a
# re-run inside the same invocation is a pass of its own). Args: $1 - pattern, $2 - log. Returns: 0/1.
brf_once_per_pass() {
    _bop=$(grep -E "$1" "$2" 2>/dev/null | sed -n 's/.*\[RUN:\([^]]*\)\].*/\1/p')
    [ -n "$_bop" ] && [ -z "$(printf '%s\n' "$_bop" | sort | uniq -d)" ]
}
# sysctl section with the given items ("tunable|value|descr" args). Output: XML text.
brf_section() {
    printf '  <sysctl>\n'
    for _bs in "$@"; do
        printf '    <item><tunable>%s</tunable><value>%s</value><descr>%s</descr></item>\n' "${_bs%%|*}" "$(printf '%s' "${_bs#*|}" | cut -d'|' -f1)" "${_bs##*|}"
    done
    printf '  </sysctl>'
}

# ---------------------------------------------------------------- 11
# Bridge filtering live (contract v1): normal run after commit sets only differing values,
# pfil_bridge=1 before pfil_member=0 (never both 0); a sysctl failure is one WARN, config.xml is
# kept and the next run retries; --early, a foreign bridge and an admin item leave live untouched.
t11() {
    sandbox t11a || return 1
    write_ctx "$BRF_CTX"
    run_ctx || return 1
    if [ "$(cat "$SYSCTL_LOG" 2>/dev/null)" != "$BRF_WRITES" ] || [ "$(cat "$d/sysctl/pfil_bridge") $(cat "$d/sysctl/pfil_member")" != "1 0" ] \
        || ! grep -q '\[INFO\].*CHANGED.*Bridge filtering switched to the bridge interface live (net.link.bridge.pfil_bridge=1, net.link.bridge.pfil_member=0)' "$LOG" \
        || [ "$(count_lines "$FORBIDDEN_OPS_LOG")" -ne 0 ]; then
        echo "t11a live set"; return 1
    fi
    : > "$SYSCTL_LOG"; : > "$LOG"
    run_ctx || return 1
    if [ "$(count_lines "$SYSCTL_LOG")" -ne 0 ] || grep -q 'switched to the bridge interface live' "$LOG"; then
        echo "t11a repeat wrote sysctl"; return 1
    fi
    # Only the differing value is written.
    sandbox t11b || return 1
    printf '1\n' > "$d/sysctl/pfil_bridge"
    write_ctx "$BRF_CTX"
    run_ctx || return 1
    [ "$(cat "$SYSCTL_LOG" 2>/dev/null)" = "sysctl net.link.bridge.pfil_member=0" ] || { echo "t11b only member"; return 1; }
    # pfil_bridge fails: pfil_member is not set to 0 (never both 0); one WARN; XML kept; retry works.
    sandbox t11c || return 1
    write_ctx "$BRF_CTX"
    MOCK_SYSCTL_FAIL="pfil_bridge"; export MOCK_SYSCTL_FAIL
    run_ctx || { echo "t11c rc"; return 1; }
    unset MOCK_SYSCTL_FAIL
    if [ "$(sort -u "$SYSCTL_LOG" 2>/dev/null)" != "sysctl net.link.bridge.pfil_bridge=1" ] \
        || [ -f "$d/sysctl/pfil_member" ] \
        || ! brf_once_per_pass '\[WARN\].*Bridge filtering: failed setting net.link.bridge.pfil_bridge=1 live' "$LOG" \
        || [ "$(brf_items "$xml_file")" != "$BRF_OWN_ITEMS" ]; then
        echo "t11c bridge failure"; grep -i "filtering" "$LOG"; cat "$SYSCTL_LOG" 2>/dev/null; ls "$d/sysctl"; return 1
    fi
    : > "$SYSCTL_LOG"
    run_ctx || return 1
    [ "$(cat "$SYSCTL_LOG" 2>/dev/null)" = "$BRF_WRITES" ] || { echo "t11c retry"; return 1; }
    # pfil_member fails: pfil_bridge stays 1, pfil_member stays 1.
    sandbox t11d || return 1
    write_ctx "$BRF_CTX"
    MOCK_SYSCTL_FAIL="pfil_member"; export MOCK_SYSCTL_FAIL
    run_ctx || { echo "t11d rc"; return 1; }
    unset MOCK_SYSCTL_FAIL
    # First pass: pfil_bridge=1 then the failing pfil_member=0; a re-run pass retries only pfil_member.
    if [ "$(head -n 2 "$SYSCTL_LOG" 2>/dev/null)" != "$BRF_WRITES" ] \
        || [ "$(tail -n +3 "$SYSCTL_LOG" | sort -u)" != "$(tail -n +3 "$SYSCTL_LOG" | grep -x 'sysctl net.link.bridge.pfil_member=0' | sort -u)" ] \
        || [ "$(cat "$d/sysctl/pfil_bridge")" != "1" ] \
        || [ -f "$d/sysctl/pfil_member" ] || ! brf_once_per_pass '\[WARN\].*failed setting net.link.bridge.pfil_member=0 live' "$LOG"; then
        echo "t11d member failure"; return 1
    fi
}

t17() {
    # --early: XML only; the following normal run (UNCHANGED) sets live.
    sandbox t11e || return 1
    write_ctx "$BRF_CTX"
    run_ctx --early || return 1
    [ "$(count_lines "$SYSCTL_LOG")" -eq 0 ] && [ "$(brf_items "$xml_file")" = "$BRF_OWN_ITEMS" ] || { echo "t11e early"; return 1; }
    run_ctx || return 1
    [ "$(cat "$SYSCTL_LOG" 2>/dev/null)" = "$BRF_WRITES" ] || { echo "t11e normal after early"; return 1; }
    # Admin item (case 3) and foreign bridge (case 2): live untouched.
    sandbox t11f "" "$(brf_section "net.link.bridge.pfil_bridge|0|admin")" || return 1
    write_ctx "$BRF_CTX"
    run_ctx || return 1
    [ "$(count_lines "$SYSCTL_LOG")" -eq 0 ] || { echo "t11f admin item: live touched"; return 1; }
    sandbox t11g "$BRF_LAN
    <opt8><descr>OPT8</descr><enable/><if>vtnet8</if><spoofmac>02:00:00:00:00:88</spoofmac></opt8>
    <opt9><descr>OPT9</descr><enable/><if>vtnet9</if><spoofmac>02:00:00:00:00:99</spoofmac></opt9>" \
        '  <bridges><bridged><members>opt8,opt9</members><descr>Admin Bridge</descr><bridgeif>bridge0</bridgeif></bridged></bridges>' || return 1
    add_nic "$d/net" vtnet8 "02:00:00:00:00:88"
    add_nic "$d/net" vtnet9 "02:00:00:00:00:99"
    write_ctx "$BRF_CTX"
    run_ctx || return 1
    if [ "$(count_lines "$SYSCTL_LOG")" -ne 0 ] || ! grep -q 'foreign bridge bridge0 present' "$LOG"; then
        echo "t11g foreign: live touched"; return 1
    fi
    # NETWORK!=YES: own items in config.xml, live values back to the defaults -> live untouched.
    sandbox t11h || return 1
    write_ctx "$BRF_CTX"
    run_ctx || return 1
    printf '0\n' > "$d/sysctl/pfil_bridge"; printf '1\n' > "$d/sysctl/pfil_member"
    : > "$SYSCTL_LOG"
    write_ctx "$(printf '%s\n' "$BRF_CTX" | sed "s/^NETWORK=.*/NETWORK='NO'/")"
    run_ctx || return 1
    if [ "$(brf_items "$xml_file")" != "$BRF_OWN_ITEMS" ] || [ "$(count_lines "$SYSCTL_LOG")" -ne 0 ]; then
        echo "t11h NETWORK=NO: live touched"; return 1
    fi
}

# ---------------------------------------------------------------- removal (stage 7, contract v5)
RM_REC='confirmed|0|a1b2c3d4|bridge0|02:00:00:00:00:22|02:00:00:00:00:33'
RM_REMOVING='removing|0|a1b2c3d4|bridge0|02:00:00:00:00:22|02:00:00:00:00:33'
RM_MEMBERS="$BRF_LAN
    <opt1><descr>OPT1</descr><enable/><if>vtnet1</if><spoofmac>02:00:00:00:00:22</spoofmac></opt1>
    <opt2><descr>OPT2</descr><enable/><if>vtnet2</if><spoofmac>02:00:00:00:00:33</spoofmac></opt2>"
RM_IF="$RM_MEMBERS
    <opt3><descr>BRIDGE0</descr><enable/><if>bridge0</if></opt3>"
RM_BR='  <bridges><bridged><members>opt1,opt2</members><descr>pfcontext BRIDGE0 #a1b2c3d4</descr><bridgeif>bridge0</bridgeif><enablestp/><proto>rstp</proto><stp>opt1,opt2</stp></bridged></bridges>'
RM_CTX="NETWORK='YES'
ETH0_MAC='02:00:00:00:00:11'
ETH0_IP='192.168.1.10'
ETH0_MASK='255.255.255.0'
ETH0_TYPE='lan'
ETH1_MAC='02:00:00:00:00:22'
ETH2_MAC='02:00:00:00:00:33'"
RM_STP='1c7<LEARNING,DISCOVER,STP,AUTOEDGE,PTP,AUTOPTP>'
RM_REVERT='sysctl net.link.bridge.pfil_member=1
sysctl net.link.bridge.pfil_bridge=0'
# Sandbox with the own bridge BRIDGE0 in config.xml and live (members vtnet1, vtnet2 UP with STP),
# the own filtering items and live values switched to the bridge interface.
# Args: $1 - case, $2 - optional extra XML, $3 - optional interfaces XML, $4 - optional bridges XML.
rm_live_sandbox() {
    sandbox "$1" "${3:-$RM_IF}" "${4-$RM_BR}
$(brf_section "net.link.bridge.pfil_bridge|1|$BRF_D" "net.link.bridge.pfil_member|0|$BRF_D")${2:+
$2}" || return 1
    printf '%s\n' "$RM_REC" > "$BRIDGES_FILE"
    for _rl in vtnet1 vtnet2; do
        sed 's/^FLAGS=.*/FLAGS=UP/' "$d/net/ifaces/$_rl" > "$d/net/ifaces/$_rl.t" && mv "$d/net/ifaces/$_rl.t" "$d/net/ifaces/$_rl"
    done
    add_live_bridge "$d/net" bridge0 UP "vtnet1|$RM_STP" "vtnet2|$RM_STP"
    printf '1\n' > "$d/sysctl/pfil_bridge"; printf '0\n' > "$d/sysctl/pfil_member"
}

# ---------------------------------------------------------------- 12
# Live removal (contract v5 sections 1-2): normal run after SAVED destroys the own live bridge via
# pfctxBridgeDestroy only when it is exactly ours (recorded pair, description BRIDGE0 or empty, no
# address), then drops the removing line and returns the filtering to the pfSense defaults
# (pfil_member=1 before pfil_bridge=0); otherwise WARN "stays until reboot" with the line kept;
# a destroy failure is WARN + TRANSIENT without XML rollback and is retried; a crash after SAVED
# is finished by the next run; early and a generation change touch nothing live; an admin item
# blocks the revert, a foreign bridge does not; a revert failure is retried.
t12() {
    rm_live_sandbox t12a || return 1
    write_ctx "$RM_CTX"
    run_ctx || { echo "t12a rc"; grep -E 'WARN|ERROR' "$LOG"; return 1; }
    if [ "$(cat "$BR_DESTROY_LOG" 2>/dev/null)" != "BRIDGE_DESTROY if=bridge0 n=0 id=a1b2c3d4 members=vtnet1,vtnet2" ] \
        || [ -f "$d/net/ifaces/bridge0" ] || [ -e "$BRIDGES_FILE" ] \
        || [ "$(xsel 'count(//bridges/bridged) + count(//interfaces/opt3)' "$xml_file")" != "0" ] \
        || [ "$(brf_items "$xml_file")" != "" ] \
        || [ "$(cat "$SYSCTL_LOG" 2>/dev/null)" != "$RM_REVERT" ] \
        || [ "$(cat "$d/sysctl/pfil_bridge") $(cat "$d/sysctl/pfil_member")" != "0 1" ] \
        || ! grep -q '^FLAGS=UP' "$d/net/ifaces/vtnet1" || ! grep -q '^FLAGS=UP' "$d/net/ifaces/vtnet2" \
        || ! grep -q '\[INFO\].*CHANGED.*Removed live bridge BRIDGE0 (bridge0)' "$LOG" \
        || ! grep -q '\[INFO\].*CHANGED.*Removed bridge BRIDGE0 (bridge0) from config.xml' "$LOG" \
        || [ "$(count_lines "$FORBIDDEN_OPS_LOG")" -ne 0 ] \
        || grep -qE 'restartallwan|rc\.reload_all' "$PFSSH_LOG" 2>/dev/null; then
        echo "t12a live destroy"; cat "$BR_DESTROY_LOG" 2>/dev/null; cat "$SYSCTL_LOG" 2>/dev/null; cat "$BRIDGES_FILE" 2>/dev/null; return 1
    fi
    : > "$BR_DESTROY_LOG"; : > "$SYSCTL_LOG"; : > "$LOG"
    run_ctx || return 1
    if [ "$(count_lines "$BR_DESTROY_LOG")" -ne 0 ] || [ "$(count_lines "$SYSCTL_LOG")" -ne 0 ] || grep -q 'Removed' "$LOG"; then
        echo "t12a repeat"; return 1
    fi
    # Description BRIDGE0 is ours too; another description, a foreign member or another pair is not:
    # WARN, the line stays removing (also on a repeat) until the device is gone (reboot). The
    # filtering revert follows config.xml (no own bridge left there), not the live device.
    for _k in descr_own descr_other extra other_pair; do
        rm_live_sandbox "t12b_$_k" || return 1
        add_nic "$d/net" vtnet8 "02:00:00:00:00:88" UP
        case "$_k" in
            descr_own) sed 's/^DESCR=.*/DESCR=BRIDGE0/' "$d/net/ifaces/bridge0" > "$d/b0" && mv "$d/b0" "$d/net/ifaces/bridge0" ;;
            descr_other) sed 's/^DESCR=.*/DESCR=MYBRIDGE/' "$d/net/ifaces/bridge0" > "$d/b0" && mv "$d/b0" "$d/net/ifaces/bridge0" ;;
            extra) printf 'MEMBER=vtnet8|%s\n' "$RM_STP" >> "$d/net/ifaces/bridge0" ;;
            other_pair) sed 's/^MEMBER=vtnet2|/MEMBER=vtnet8|/' "$d/net/ifaces/bridge0" > "$d/b0" && mv "$d/b0" "$d/net/ifaces/bridge0" ;;
        esac
        write_ctx "$RM_CTX"
        run_ctx || { echo "t12b_$_k rc"; return 1; }
        if [ "$_k" = descr_own ]; then
            [ ! -f "$d/net/ifaces/bridge0" ] && [ ! -e "$BRIDGES_FILE" ] || { echo "t12b_$_k not destroyed"; return 1; }
            continue
        fi
        if [ "$(count_lines "$BR_DESTROY_LOG")" -ne 0 ] || [ ! -f "$d/net/ifaces/bridge0" ] \
            || [ "$(cat "$BRIDGES_FILE")" != "$RM_REMOVING" ] \
            || [ "$(xsel 'count(//bridges/bridged)' "$xml_file")" != "0" ] \
            || ! brf_once_per_pass '\[WARN\].*BRIDGE0 \(bridge0\).*removed from config.xml; the live bridge stays until reboot' "$LOG" \
            || [ "$(cat "$SYSCTL_LOG" 2>/dev/null)" != "$RM_REVERT" ]; then
            echo "t12b_$_k foreign live state touched"; cat "$BRIDGES_FILE"; grep WARN "$LOG"; return 1
        fi
        : > "$LOG"
        run_ctx || return 1
        [ "$(count_lines "$BR_DESTROY_LOG")" -eq 0 ] && grep -q 'stays until reboot' "$LOG" && [ "$(cat "$BRIDGES_FILE")" = "$RM_REMOVING" ] || { echo "t12b_$_k repeat"; return 1; }
        rm -f "$d/net/ifaces/bridge0"
        : > "$LOG"
        run_ctx || return 1
        if [ -e "$BRIDGES_FILE" ] || grep -q 'stays until reboot' "$LOG"; then
            echo "t12b_$_k after reboot"; return 1
        fi
    done
}

t18() {
    # Destroy fails (session error, or ok with the device left): WARN + TRANSIENT (rc 1), config.xml
    # not rolled back, removing kept; the next run destroys and drops the line.
    for _k in fail keep; do
        rm_live_sandbox "t12c_$_k" || return 1
        write_ctx "$RM_CTX"
        _rc=0
        case "$_k" in
            fail) export MOCK_BR_DESTROY_FAIL=1 PFCTX_MAX_RERUNS=0; run_ctx || _rc=$?; unset MOCK_BR_DESTROY_FAIL PFCTX_MAX_RERUNS ;;
            keep) export MOCK_BR_DESTROY_KEEP=1 PFCTX_MAX_RERUNS=0; run_ctx || _rc=$?; unset MOCK_BR_DESTROY_KEEP PFCTX_MAX_RERUNS ;;
        esac
        if [ "$_rc" -eq 0 ] || [ ! -f "$d/net/ifaces/bridge0" ] \
            || [ "$(xsel 'count(//bridges/bridged)' "$xml_file")" != "0" ] \
            || [ "$(cat "$BRIDGES_FILE")" != "$RM_REMOVING" ] \
            || ! grep -q '\[WARN\].*BRIDGE0 (bridge0).*destroy' "$LOG" \
            || ! grep -q 'bridge_destroy_failed' "$LOG"; then
            echo "t12c_$_k failure (rc=$_rc)"; grep -E 'WARN|ERROR' "$LOG"; return 1
        fi
        : > "$BR_DESTROY_LOG"
        run_ctx || return 1
        [ "$(count_lines "$BR_DESTROY_LOG")" -eq 1 ] && [ ! -f "$d/net/ifaces/bridge0" ] && [ ! -e "$BRIDGES_FILE" ] || { echo "t12c_$_k retry"; return 1; }
    done
    # Crash after SAVED: removing line, no bridge in config.xml, live bridge0 exact -> destroyed.
    rm_live_sandbox t12d "" "$RM_MEMBERS" "" || return 1
    printf '%s\n' "$RM_REMOVING" > "$BRIDGES_FILE"
    write_ctx "$RM_CTX"
    run_ctx || return 1
    [ "$(count_lines "$BR_DESTROY_LOG")" -eq 1 ] && [ ! -f "$d/net/ifaces/bridge0" ] && [ ! -e "$BRIDGES_FILE" ] || { echo "t12d crash after SAVED"; return 1; }
    # Early with a removing line and a live bridge: nothing live, the line stays.
    rm_live_sandbox t12e "" "$RM_MEMBERS" "" || return 1
    printf '%s\n' "$RM_REMOVING" > "$BRIDGES_FILE"
    write_ctx "$RM_CTX"
    run_ctx --early || return 1
    [ "$(count_lines "$BR_DESTROY_LOG")" -eq 0 ] && [ -f "$d/net/ifaces/bridge0" ] && [ "$(cat "$BRIDGES_FILE")" = "$RM_REMOVING" ] \
        && [ "$(count_lines "$SYSCTL_LOG")" -eq 0 ] || { echo "t12e early"; return 1; }
    # config.xml generation changes after the commit: no destroy, the line stays.
    rm_live_sandbox t12f || return 1
    printf '2\n' > "$d/hook.trig"
    write_ctx "$RM_CTX"
    export PFCTX_MAX_RERUNS=0 MOCK_POST_RELOAD_NOBR=1 MOCK_POST_RELOAD_HOOK="$d/hook.trig" MOCK_POST_RELOAD_ACTION="edit_xml"
    run_ctx || true
    unset PFCTX_MAX_RERUNS MOCK_POST_RELOAD_NOBR MOCK_POST_RELOAD_HOOK MOCK_POST_RELOAD_ACTION
    if [ "$(count_lines "$BR_DESTROY_LOG")" -ne 0 ] || [ ! -f "$d/net/ifaces/bridge0" ] || [ "$(cat "$BRIDGES_FILE")" != "$RM_REMOVING" ] \
        || ! grep -q '\[WARN\].*config.xml generation changed after commit; skipping live bridge removal' "$LOG" \
        || grep -q 'right before removing live bridge' "$LOG"; then
        echo "t12f generation"; return 1
    fi
    # The generation changes between the first check and the destroy (read of bridge0): no destroy.
    rm_live_sandbox t12n || return 1
    : > "$d/ifc.trig"
    write_ctx "$RM_CTX"
    export PFCTX_MAX_RERUNS=0 MOCK_IFC_HOOK="$d/ifc.trig"
    run_ctx || true
    unset PFCTX_MAX_RERUNS MOCK_IFC_HOOK
    if [ "$(count_lines "$BR_DESTROY_LOG")" -ne 0 ] || [ ! -f "$d/net/ifaces/bridge0" ] || [ -e "$d/ifc.trig" ] \
        || [ "$(cat "$BRIDGES_FILE")" != "$RM_REMOVING" ] \
        || ! grep -q '\[WARN\].*config.xml generation changed right before removing live bridge BRIDGE0 (bridge0)' "$LOG"; then
        echo "t12n generation before destroy"; grep WARN "$LOG"; return 1
    fi
}

t19() {
    # An admin item for pfil_bridge blocks the live revert (own items removed, admin item kept).
    rm_live_sandbox t12g "" "" "$RM_BR
$(brf_section "net.link.bridge.pfil_bridge|1|admin")" || return 1
    "$REAL_XMLSTARLET" ed -L -m '/pfsense/sysctl[2]/item' '/pfsense/sysctl[1]' -d '/pfsense/sysctl[2]' "$xml_file" || return 1
    write_ctx "$RM_CTX"
    run_ctx || return 1
    if [ "$(brf_items "$xml_file")" != "net.link.bridge.pfil_bridge=1|admin" ] || [ "$(count_lines "$SYSCTL_LOG")" -ne 0 ] \
        || [ -f "$d/net/ifaces/bridge0" ]; then
        echo "t12g admin item"; brf_items "$xml_file"; cat "$SYSCTL_LOG"; return 1
    fi
    # A foreign bridge does not block the revert.
    rm_live_sandbox t12h "" "$RM_IF
    <opt8><descr>OPT8</descr><enable/><if>vtnet8</if><spoofmac>02:00:00:00:00:88</spoofmac></opt8>
    <opt9><descr>OPT9</descr><enable/><if>vtnet9</if><spoofmac>02:00:00:00:00:99</spoofmac></opt9>" \
        '  <bridges><bridged><members>opt1,opt2</members><descr>pfcontext BRIDGE0 #a1b2c3d4</descr><bridgeif>bridge0</bridgeif><enablestp/><proto>rstp</proto><stp>opt1,opt2</stp></bridged><bridged><members>opt8,opt9</members><descr>Admin Bridge</descr><bridgeif>bridge5</bridgeif></bridged></bridges>' || return 1
    add_nic "$d/net" vtnet8 "02:00:00:00:00:88" UP
    add_nic "$d/net" vtnet9 "02:00:00:00:00:99" UP
    write_ctx "$RM_CTX"
    run_ctx || return 1
    [ "$(cat "$SYSCTL_LOG" 2>/dev/null)" = "$RM_REVERT" ] && [ "$(xsel 'count(//bridges/bridged)' "$xml_file")" = "1" ] || { echo "t12h foreign bridge"; cat "$SYSCTL_LOG"; return 1; }
    # Revert failure (pfil_member): one WARN, pfil_bridge not touched (never both 0); the next run retries.
    rm_live_sandbox t12i || return 1
    write_ctx "$RM_CTX"
    MOCK_SYSCTL_FAIL="pfil_member"; export MOCK_SYSCTL_FAIL
    run_ctx || true
    unset MOCK_SYSCTL_FAIL
    if [ "$(sort -u "$SYSCTL_LOG")" != "sysctl net.link.bridge.pfil_member=1" ] || [ "$(cat "$d/sysctl/pfil_bridge")" != "1" ] \
        || ! brf_once_per_pass '\[WARN\].*Bridge filtering: failed setting net.link.bridge.pfil_member=1 live' "$LOG"; then
        echo "t12i revert failure"; cat "$SYSCTL_LOG"; return 1
    fi
    : > "$SYSCTL_LOG"
    run_ctx || return 1
    [ "$(cat "$SYSCTL_LOG")" = "$RM_REVERT" ] || { echo "t12i retry"; cat "$SYSCTL_LOG"; return 1; }
    # NETWORK!=YES: no revert; values already default: nothing, no log.
    sandbox t12j || return 1
    printf '1\n' > "$d/sysctl/pfil_bridge"; printf '0\n' > "$d/sysctl/pfil_member"
    write_ctx "$(printf '%s\n' "$RM_CTX" | sed "s/^NETWORK=.*/NETWORK='NO'/")"
    run_ctx || return 1
    [ "$(count_lines "$SYSCTL_LOG")" -eq 0 ] || { echo "t12j NETWORK=NO reverted"; return 1; }
    # Decision 3 narrowed: without own/admin items and pfcontext bridges the live values are touched
    # only when pfcontext left them: 1/0 (pfil_bridge/pfil_member) is returned fully (checked above),
    # 1/1 (a revert stopped half-way) gets pfil_bridge=0; the defaults 0/1, values set by hand 0/0
    # and a value that cannot be read are left alone without a log.
    for _k in '0|1|' '0|0|' '1||' '1|1|sysctl net.link.bridge.pfil_bridge=0'; do
        _vb="${_k%%|*}"; _r2="${_k#*|}"; _vm="${_r2%%|*}"; _want="${_r2#*|}"
        sandbox "t12k_${_vb}_${_vm:-x}" || return 1
        printf '%s\n' "$_vb" > "$d/sysctl/pfil_bridge"
        if [ -n "$_vm" ]; then printf '%s\n' "$_vm" > "$d/sysctl/pfil_member"; else : > "$d/sysctl/pfil_member"; fi
        write_ctx "$RM_CTX"
        run_ctx || return 1
        if [ "$(cat "$SYSCTL_LOG" 2>/dev/null)" != "$_want" ]; then
            echo "t12k $_vb/$_vm: $(cat "$SYSCTL_LOG" 2>/dev/null)"; return 1
        fi
        if [ -z "$_want" ] && grep -qi 'bridge filtering' "$LOG"; then
            echo "t12k $_vb/$_vm logged"; return 1
        fi
    done
    # A pfil_bridge failure after pfil_member=1 leaves 1/1: the next run sets pfil_bridge=0 only.
    rm_live_sandbox t12l || return 1
    write_ctx "$RM_CTX"
    MOCK_SYSCTL_FAIL="pfil_bridge"; export MOCK_SYSCTL_FAIL
    run_ctx || true
    unset MOCK_SYSCTL_FAIL
    if [ "$(cat "$d/sysctl/pfil_bridge") $(cat "$d/sysctl/pfil_member")" != "1 1" ] \
        || ! brf_once_per_pass '\[WARN\].*Bridge filtering: failed setting net.link.bridge.pfil_bridge=0 live' "$LOG"; then
        echo "t12l half-way"; cat "$SYSCTL_LOG"; return 1
    fi
    : > "$SYSCTL_LOG"
    run_ctx || return 1
    [ "$(cat "$SYSCTL_LOG")" = "sysctl net.link.bridge.pfil_bridge=0" ] && [ "$(cat "$d/sysctl/pfil_bridge")" = "0" ] || { echo "t12l finish"; cat "$SYSCTL_LOG"; return 1; }
    # An own bridge stays in config.xml (created next to a foreign bridge, so without own items):
    # no revert of the live values.
    sandbox t12m "$BRF_LAN
    <opt8><descr>OPT8</descr><enable/><if>vtnet8</if><spoofmac>02:00:00:00:00:88</spoofmac></opt8>
    <opt9><descr>OPT9</descr><enable/><if>vtnet9</if><spoofmac>02:00:00:00:00:99</spoofmac></opt9>" \
        '  <bridges><bridged><members>opt8,opt9</members><descr>Admin Bridge</descr><bridgeif>bridge0</bridgeif></bridged></bridges>' || return 1
    add_nic "$d/net" vtnet8 "02:00:00:00:00:88"
    add_nic "$d/net" vtnet9 "02:00:00:00:00:99"
    printf '1\n' > "$d/sysctl/pfil_bridge"; printf '0\n' > "$d/sysctl/pfil_member"
    write_ctx "$BRF_CTX"
    run_ctx || return 1
    if [ "$(xsel "count(//bridges/bridged[starts-with(descr, 'pfcontext BRIDGE0')])" "$xml_file")" != "1" ] \
        || [ "$(count_lines "$SYSCTL_LOG")" -ne 0 ]; then
        echo "t12m own bridge kept: live reverted"; return 1
    fi
}

# ---------------------------------------------------------------- 13
# Direct PHP playback unit test of etc/phpshellsessions/pfctxBridgeDestroy with pfSense stubs:
# ok only after pfSense_interface_destroy() and a check that the device is gone, then
# filter_configure(); refusals: bad_request, missing_api (no pfSense_interface_destroy or
# filter_configure), still_configured (bridgeif still in config.xml), not_found (no device),
# members_mismatch (live members differ from PFCTX_BRIDGE_MEMBERS), destroy_failed (device left).
t13() {
    [ -f "$DESTROY_PHP" ] || { echo "t13 missing $DESTROY_PHP"; return 1; }
    _d="$TMPDIR_ROOT/t13"
    mkdir -p "$_d/inc"
    cat > "$_d/ifconfig" <<'EOF'
#!/bin/sh
[ "$#" -eq 1 ] || exit 0
[ ! -f "${STUB_STATE_DIR}/destroyed" ] && [ "${STUB_NO_DEVICE:-0}" != "1" ] || { echo "ifconfig: interface $1 does not exist" >&2; exit 1; }
printf '%s: flags=8843<UP,BROADCAST,RUNNING,SIMPLEX,MULTICAST> metric 0 mtu 1500\n' "$1"
for _m in ${STUB_MEMBERS:-vtnet1 vtnet2}; do
    printf '\tmember: %s flags=1c7<LEARNING,DISCOVER,STP,AUTOEDGE,PTP,AUTOPTP>\n' "$_m"
done
EOF
    chmod +x "$_d/ifconfig"
    cat > "$_d/inc/config.inc" <<'EOF'
<?php
$GLOBALS['__calls'] = [];
function config_read_file($force = false) { $GLOBALS['__calls'][] = 'config_read_file'; }
function config_get_path($path, $default = null) {
    if ($path === 'bridges/bridged') {
        $b = [['bridgeif' => 'bridge5', 'members' => 'opt8,opt9', 'descr' => 'Admin Bridge']];
        if (getenv('STUB_CONFIGURED') === '1') {
            $b[] = ['bridgeif' => 'bridge0', 'members' => 'opt1,opt2', 'descr' => 'pfcontext BRIDGE0 #a1b2c3d4'];
        }
        return $b;
    }
    return $default;
}
EOF
    cat > "$_d/inc/functions.inc" <<'EOF'
<?php
if (getenv('STUB_NO_API') !== '1') {
    function pfSense_interface_destroy($if) {
        $GLOBALS['__calls'][] = "pfSense_interface_destroy:$if";
        if (getenv('STUB_DESTROY_FAIL') !== '1') {
            file_put_contents(getenv('STUB_STATE_DIR') . '/destroyed', "1\n");
        }
    }
}
EOF
    : > "$_d/inc/interfaces.inc"
    cat > "$_d/inc/filter.inc" <<'EOF'
<?php
if (getenv('STUB_NO_FILTER') !== '1') {
    function filter_configure() { $GLOBALS['__calls'][] = 'filter_configure'; return 0; }
}
EOF
    # shellcheck disable=SC2016 # Literal PHP variable name inside single-quoted printf.
    { printf '<?php\nset_include_path(%s . PATH_SEPARATOR . get_include_path());\nif (function_exists("config_read_file") || function_exists("config_get_path") || function_exists("pfSense_interface_destroy") || function_exists("filter_configure")) { echo "STUB_CONFLICT\\n"; exit(2); }\n' "'$_d/inc'"; cat "$DESTROY_PHP"; printf '\necho "CALLS=" . implode(",", $GLOBALS["__calls"]) . "\\n";\n'; } > "$_d/run.php"
    # Run the session. Args: $1 - state dir, then VAR=value stub settings. Output: session output.
    # php -n skips the pfSense ini/extension, so the stubbed pfSense functions below are the only
    # definitions (no redeclaration fatal against the real pfSense PHP module); the run.php guard
    # exits with STUB_CONFLICT instead if a stub name is already taken.
    t13_run() {
        _t13s="$_d/$1"; shift
        rm -rf "$_t13s"; mkdir -p "$_t13s"
        env STUB_STATE_DIR="$_t13s" PFCTX_IFCONFIG_BIN="$_d/ifconfig" PFCTX_BRIDGE_IF=bridge0 PFCTX_BRIDGE_N=0 \
            PFCTX_BRIDGE_ID=a1b2c3d4 PFCTX_BRIDGE_MEMBERS=vtnet1,vtnet2 "$@" "$PHP_REAL" -n "$_d/run.php" 2>&1
    }
    _out=$(t13_run s1)
    if ! printf '%s\n' "$_out" | grep -qx 'PFCTX_BRIDGE:ok' \
        || ! printf '%s\n' "$_out" | grep -qx 'CALLS=config_read_file,pfSense_interface_destroy:bridge0,filter_configure'; then
        echo "t13 ok path: $_out"; return 1
    fi
    for _c in 'bad_request|PFCTX_BRIDGE_IF=bad;if' 'bad_request|PFCTX_BRIDGE_MEMBERS=vtnet1' 'missing_api|STUB_NO_API=1' \
        'missing_api|STUB_NO_FILTER=1' 'still_configured|STUB_CONFIGURED=1' 'not_found|STUB_NO_DEVICE=1' \
        'members_mismatch|STUB_MEMBERS=vtnet1 vtnet8' 'members_mismatch|STUB_MEMBERS=vtnet1 vtnet2 vtnet8' \
        'destroy_failed|STUB_DESTROY_FAIL=1'; do
        _want="${_c%%|*}"
        _out=$(t13_run s2 "${_c#*|}")
        if ! printf '%s\n' "$_out" | grep -qx "PFCTX_BRIDGE:${_want}" || printf '%s\n' "$_out" | grep -q 'filter_configure'; then
            echo "t13 ${_c}: $_out"; return 1
        fi
        case "$_want" in
            destroy_failed) ;;
            *) ! printf '%s\n' "$_out" | grep -q 'pfSense_interface_destroy' || { echo "t13 ${_c} destroyed: $_out"; return 1; } ;;
        esac
    done
}

# ---------------------------------------------------------------- in-place change (stage 7, contract v5 section 3)
CH_NOSTP='143<LEARNING,DISCOVER,AUTOEDGE,AUTOPTP>'
CH_BR_NO='  <bridges><bridged><members>opt1,opt2</members><descr>pfcontext BRIDGE0 #a1b2c3d4</descr><bridgeif>bridge0</bridgeif></bridged></bridges>'
CH_OLD='02:00:00:00:00:22|02:00:00:00:00:33'
# Own BRIDGE0 (vtnet1, vtnet2) in config.xml and live, the own filtering items, spare cards vtnet3
# (02:..:44) and vtnet4 (02:..:55) DOWN. Args: $1 - case, $2 - RSTP of config.xml and live (YES|NO).
ch_sandbox() {
    if [ "$2" = "NO" ]; then
        rm_live_sandbox "$1" "" "$RM_IF" "$CH_BR_NO" || return 1
        ch_members "vtnet1|$CH_NOSTP" "vtnet2|$CH_NOSTP"
    else
        rm_live_sandbox "$1" || return 1
    fi
    add_nic "$d/net" vtnet3 "02:00:00:00:00:44" DOWN
    add_nic "$d/net" vtnet4 "02:00:00:00:00:55" DOWN
    return 0
}
# Replace the live members of bridge0. Args: "dev|flags"...
ch_members() {
    grep -v '^MEMBER=' "$d/net/ifaces/bridge0" > "$d/net/ifaces/bridge0.t"
    for _cm in "$@"; do printf 'MEMBER=%s\n' "$_cm" >> "$d/net/ifaces/bridge0.t"; done
    mv "$d/net/ifaces/bridge0.t" "$d/net/ifaces/bridge0"
}
# Context with ETH1..ETH4 and BRIDGE0. Args: $1 - BRIDGE0, $2 - optional BRIDGE0_RSTP.
ch_ctx() {
    write_ctx "$RM_CTX
ETH3_MAC='02:00:00:00:00:44'
ETH4_MAC='02:00:00:00:00:55'
BRIDGE0='$1'"
    [ -z "${2:-}" ] || printf "BRIDGE0_RSTP='%s'\n" "$2" >> "$d/mnt/context.sh"
}
# Live members of bridge0 as "dev|flags" lines.
ch_live() { sed -n 's/^MEMBER=//p' "$d/net/ifaces/bridge0"; }
# The records file holds exactly one confirmed BRIDGE0 line with a new id and the pair $1 ("mac|mac").
ch_one_confirmed() {
    [ "$(count_lines "$BRIDGES_FILE")" -eq 1 ] && grep -qx "confirmed|0|[0-9a-f]\{8\}|bridge0|$1" "$BRIDGES_FILE" \
        && ! grep -q '|a1b2c3d4|' "$BRIDGES_FILE"
}
# Nothing pfcontext must never do during an in-place change happened.
ch_clean() {
    [ "$(count_lines "$BR_CREATE_LOG")" -eq 0 ] && [ "$(count_lines "$BR_DESTROY_LOG")" -eq 0 ] \
        && [ "$(count_lines "$FORBIDDEN_OPS_LOG")" -eq 0 ] && [ "$(count_lines "$SYSCTL_LOG")" -eq 0 ]
}
# After no command did a bridge have more than two UP members without STP on all of them.
ch_three_stp() { ! grep -q VIOLATION "$d/members_stp.log" 2>/dev/null; }
# Repeat run: no ifconfig command, no xml ed.
ch_repeat() {
    : > "$CALL_ORDER_LOG"; : > "$XML_ED_LOG"
    run_ctx || return 1
    [ "$(count_lines "$CALL_ORDER_LOG")" -eq 0 ] && [ "$(count_lines "$XML_ED_LOG")" -eq 0 ]
}

# ---------------------------------------------------------------- 14
# The own running bridge is changed in place (D7-4): RSTP both ways (proto rstp, then stp; -stp),
# one card swapped in the order of the new RSTP (YES: up, addm new, stp new, deletem old - three
# members only under STP; NO: deletem old, up, addm new - never more than two), RSTP and a swap in
# one run (the swap order first, then stp/-stp), the old card stays up, the transit record is
# dropped once the target is reached, a repeat run runs no ifconfig; both cards swapped: config.xml
# only, the old WARN "after reboot", no transit.
t14_run_rows() {
    _sw_yes='ifconfig bridge0 addm vtnet3
ifconfig bridge0 stp vtnet3
ifconfig vtnet3 up
ifconfig bridge0 deletem vtnet2'
    _sw_no='ifconfig bridge0 deletem vtnet2
ifconfig vtnet3 up
ifconfig bridge0 addm vtnet3'
    # case|live RSTP|BRIDGE0|BRIDGE0_RSTP|expected commands|member counts|expected pair|live members
    while IFS='|' read -r _k _lr _b _r _cmd _mc; do
        [ -n "$_k" ] || continue
        case "$_cmd" in
            SW_YES) _want="$_sw_yes" ;;
            SW_NO) _want="$_sw_no" ;;
            SW_NO_UNSTP) _want="$_sw_no
ifconfig bridge0 -stp vtnet1" ;;
            SW_YES_STP) _want='ifconfig bridge0 proto rstp
ifconfig bridge0 stp vtnet1
ifconfig bridge0 stp vtnet2
ifconfig bridge0 addm vtnet3
ifconfig bridge0 stp vtnet3
ifconfig vtnet3 up
ifconfig bridge0 deletem vtnet2' ;;
            UNSTP) _want='ifconfig bridge0 -stp vtnet1
ifconfig bridge0 -stp vtnet2' ;;
            STP) _want='ifconfig bridge0 proto rstp
ifconfig bridge0 stp vtnet1
ifconfig bridge0 stp vtnet2' ;;
        esac
        ch_sandbox "t14_$_k" "$_lr" || return 1
        ch_ctx "$_b" "$_r"
        run_ctx || { echo "t14_$_k rc"; grep -E 'WARN|ERROR' "$LOG"; return 1; }
        _rs=YES; [ "$_r" = "NO" ] && _rs=NO
        _fl="$RM_STP"; [ "$_rs" = "NO" ] && _fl="$CH_NOSTP"
        _pair="$CH_OLD"; _mems="vtnet1|$_fl
vtnet2|$_fl"
        case "$_b" in ETH1,ETH3) _pair='02:00:00:00:00:22|02:00:00:00:00:44'; _mems="vtnet1|$_fl
vtnet3|$_fl" ;; esac
        if [ "$(cat "$CALL_ORDER_LOG" 2>/dev/null)" != "$_want" ] \
            || [ "$(tr '\n' ' ' < "$MEMBER_COUNT_LOG" 2>/dev/null)" != "$_mc" ] \
            || [ "$(ch_live | sort)" != "$(printf '%s\n' "$_mems" | sort)" ] \
            || ! ch_one_confirmed "$_pair" || ! ch_clean || ! ch_three_stp \
            || ! grep -q '^FLAGS=UP' "$d/net/ifaces/vtnet2" \
            || ! grep -q '\[INFO\].*CHANGED.*Updated live bridge BRIDGE0 (bridge0): ' "$LOG" \
            || grep -q 'after reboot' "$LOG"; then
            echo "t14_$_k: $(tr '\n' ';' < "$CALL_ORDER_LOG" 2>/dev/null) counts=$(tr '\n' ' ' < "$MEMBER_COUNT_LOG" 2>/dev/null)"
            ch_live; cat "$BRIDGES_FILE"; grep -E 'WARN|Updated' "$LOG"; return 1
        fi
        ch_repeat || { echo "t14_$_k repeat"; cat "$CALL_ORDER_LOG"; return 1; }
    done
}

t14() {
    t14_run_rows <<EOF_T14A
swap_yes|YES|ETH1,ETH3||SW_YES|3 2 
swap_no|NO|ETH1,ETH3|NO|SW_NO|1 2 
rstp_off|YES|ETH1,ETH2|NO|UNSTP|
rstp_on|NO|ETH1,ETH2||STP|
EOF_T14A
}

t20() {
    _sw_yes='ifconfig bridge0 addm vtnet3
ifconfig bridge0 stp vtnet3
ifconfig vtnet3 up
ifconfig bridge0 deletem vtnet2'
    t14_run_rows <<EOF_T14B
swap_rstp_off|YES|ETH1,ETH3|NO|SW_NO_UNSTP|1 2 
swap_rstp_on|NO|ETH1,ETH3||SW_YES_STP|3 2 
EOF_T14B
    # The new card is UP before the swap: it is admitted DOWN (down, addm, stp, up), then deletem old.
    ch_sandbox t14_upnew YES || return 1
    sed 's/^FLAGS=.*/FLAGS=UP/' "$d/net/ifaces/vtnet3" > "$d/net/ifaces/vtnet3.t" && mv "$d/net/ifaces/vtnet3.t" "$d/net/ifaces/vtnet3"
    ch_ctx 'ETH1,ETH3'
    run_ctx || { echo "t14_upnew rc"; return 1; }
    if [ "$(tr '\n' ';' < "$CALL_ORDER_LOG")" != "ifconfig vtnet3 down;$(printf '%s\n' "$_sw_yes" | tr '\n' ';')" ] \
        || ! ch_three_stp || ! ch_one_confirmed '02:00:00:00:00:22|02:00:00:00:00:44'; then
        echo "t14_upnew: $(tr '\n' ';' < "$CALL_ORDER_LOG")"; cat "$d/members_stp.log" 2>/dev/null; return 1
    fi
    # The member roles stay (D7-1): opt2 (vtnet2) is still assigned, config.xml has the new pair.
    sandbox_ok=$(xsel "count(//interfaces/opt2[if='vtnet2'])" "$xml_file")
    [ "$sandbox_ok" = "1" ] || { echo "t14 old role"; return 1; }
    # Both cards swapped: config.xml and the record change, the live bridge is not touched.
    ch_sandbox t14_both YES || return 1
    ch_ctx 'ETH3,ETH4'
    run_ctx || { echo "t14_both rc"; return 1; }
    if [ "$(count_lines "$CALL_ORDER_LOG")" -ne 0 ] || [ "$(count_lines "$IFACE_LOG")" -ne 0 ] \
        || ! ch_one_confirmed '02:00:00:00:00:44|02:00:00:00:00:55' || ! ch_clean \
        || [ "$(ch_live)" != "vtnet1|$RM_STP
vtnet2|$RM_STP" ] \
        || ! grep -q '\[WARN\].*Live bridge BRIDGE0 (bridge0) already exists and differs from config.xml.*changes will take effect after reboot' "$LOG"; then
        echo "t14_both"; cat "$CALL_ORDER_LOG" "$BRIDGES_FILE"; return 1
    fi
    # After a reboot pfSense builds the bridge from config.xml: no command, nothing to change.
    ch_members "vtnet3|$RM_STP" "vtnet4|$RM_STP"
    for _u in vtnet3 vtnet4; do sed 's/^FLAGS=.*/FLAGS=UP/' "$d/net/ifaces/$_u" > "$d/net/ifaces/$_u.t" && mv "$d/net/ifaces/$_u.t" "$d/net/ifaces/$_u"; done
    : > "$LOG"
    ch_repeat || { echo "t14_both after reboot"; return 1; }
    grep -q 'Live bridge BRIDGE0 (bridge0) already matches config.xml' "$LOG" || { echo "t14_both match"; return 1; }
}

# ---------------------------------------------------------------- 15
# Refusals and guards (old WARN "after reboot", nothing live): a card outside the documented states
# (with transit: outside the union of the old and the new pair, or the common card missing; without
# transit: anything but the exact pair, also the union), a foreign description, an address on the
# bridge, the new card in another live bridge; config.xml generation (before up/addm/proto/stp/
# deletem) and the card MACs are checked right before every command; the topology check after the
# commands fails -> WARN + TRANSIENT. The transit record stays until the target is reached.
t15() {
    _ok='02:00:00:00:00:22|02:00:00:00:00:44'
    for _k in extra common_missing union_no_transit descr ip foreign_member; do
        ch_sandbox "t15_$_k" YES || return 1
        _b='ETH1,ETH3'
        case "$_k" in
            extra) ch_members "vtnet1|$RM_STP" "vtnet2|$RM_STP" "vtnet4|$RM_STP" ;;
            common_missing) ch_members "vtnet2|$RM_STP" ;;
            union_no_transit) ch_members "vtnet1|$RM_STP" "vtnet2|$RM_STP" "vtnet3|$RM_STP"; _b='ETH1,ETH2' ;;
            descr) sed 's/^DESCR=.*/DESCR=Admin LAN bridge/' "$d/net/ifaces/bridge0" > "$d/net/ifaces/bridge0.t" && mv "$d/net/ifaces/bridge0.t" "$d/net/ifaces/bridge0" ;;
            ip|foreign_member) printf '1\n' > "$d/hook.trig" ;;
        esac
        ch_ctx "$_b"
        # The planner already refuses an address on the bridge or the new card in a live bridge; these
        # two appear after the reload, right before the live step.
        if [ "$_k" = "foreign_member" ]; then
            export MOCK_POST_RELOAD_HOOK="$d/hook.trig" MOCK_POST_RELOAD_MATCH='<members>opt1,opt4</members>' \
                MOCK_POST_RELOAD_ACTION=foreign_live_br MOCK_FOREIGN_DEV=vtnet3
            run_ctx || { unset MOCK_POST_RELOAD_HOOK MOCK_POST_RELOAD_MATCH MOCK_POST_RELOAD_ACTION MOCK_FOREIGN_DEV; echo "t15_$_k rc"; return 1; }
            unset MOCK_POST_RELOAD_HOOK MOCK_POST_RELOAD_MATCH MOCK_POST_RELOAD_ACTION MOCK_FOREIGN_DEV
        elif [ "$_k" = "ip" ]; then
            export MOCK_POST_RELOAD_HOOK="$d/hook.trig" MOCK_POST_RELOAD_MATCH='<members>opt1,opt4</members>' \
                MOCK_POST_RELOAD_ACTION=bridge_ip
            run_ctx || { unset MOCK_POST_RELOAD_HOOK MOCK_POST_RELOAD_MATCH MOCK_POST_RELOAD_ACTION; echo "t15_$_k rc"; return 1; }
            unset MOCK_POST_RELOAD_HOOK MOCK_POST_RELOAD_MATCH MOCK_POST_RELOAD_ACTION
        else
            run_ctx || { echo "t15_$_k rc"; grep -E 'WARN|ERROR' "$LOG"; return 1; }
        fi
        _wt=1; [ "$_k" = "union_no_transit" ] && _wt=0
        if [ "$(count_lines "$CALL_ORDER_LOG")" -ne 0 ] || [ "$(count_lines "$IFACE_LOG")" -ne 0 ] \
            || [ "$(grep -c '^transit|0|[0-9a-f]\{8\}|bridge0|'"$CH_OLD"'$' "$BRIDGES_FILE")" -ne "$_wt" ] \
            || [ "$(count_lines "$BR_CREATE_LOG")" -ne 0 ] \
            || ! grep -q '\[WARN\].*Live bridge BRIDGE0 (bridge0) already exists and differs from config.xml.*changes will take effect after reboot' "$LOG"; then
            echo "t15_$_k"; cat "$CALL_ORDER_LOG" "$BRIDGES_FILE" 2>/dev/null; grep WARN "$LOG"; return 1
        fi
    done
}

t21() {
    _ok='02:00:00:00:00:22|02:00:00:00:00:44'
    # config.xml generation changes right after a command: the next command does not run, WARN,
    # transit kept; the next run goes on from the state left (an interruption after that step).
    # case|live RSTP|BRIDGE0|RSTP|verb|commands of the first run
    while IFS='|' read -r _k _lr _b _r _fv _first; do
        [ -n "$_k" ] || continue
        ch_sandbox "t15_gen_$_k" "$_lr" || return 1
        : > "$d/gen.trig"
        ch_ctx "$_b" "$_r"
        export MOCK_IFC_GEN_AFTER="$_fv" MOCK_IFC_GEN_TRIG="$d/gen.trig"
        run_ctx || { unset MOCK_IFC_GEN_AFTER MOCK_IFC_GEN_TRIG; echo "t15_gen_$_k rc"; return 1; }
        unset MOCK_IFC_GEN_AFTER MOCK_IFC_GEN_TRIG
        _tr=1; [ "$_b" = "ETH1,ETH2" ] && _tr=0
        if [ "$(tr '\n' ';' < "$CALL_ORDER_LOG")" != "$_first" ] || [ -e "$d/gen.trig" ] \
            || [ "$(grep -c '^transit|' "$BRIDGES_FILE")" -ne "$_tr" ] \
            || ! grep -q '\[WARN\].*config.xml generation changed right before ifconfig .* on live bridge BRIDGE0 (bridge0); skipping' "$LOG"; then
            echo "t15_gen_$_k: $(tr '\n' ';' < "$CALL_ORDER_LOG")"; grep WARN "$LOG"; cat "$BRIDGES_FILE"; return 1
        fi
        : > "$CALL_ORDER_LOG"
        run_ctx || { echo "t15_gen_$_k rerun"; return 1; }
        _p="$CH_OLD"; [ "$_b" = "ETH1,ETH3" ] && _p="$_ok"
        if ! ch_one_confirmed "$_p" || [ "$(count_lines "$CALL_ORDER_LOG")" -eq 0 ] \
            || ! grep -q 'Updated live bridge BRIDGE0 (bridge0)' "$LOG"; then
            echo "t15_gen_$_k finish: $(tr '\n' ';' < "$CALL_ORDER_LOG")"; cat "$BRIDGES_FILE"; return 1
        fi
    done <<EOF_T15
addm|YES|ETH1,ETH3||addm|ifconfig bridge0 addm vtnet3;
stp|YES|ETH1,ETH3||stp|ifconfig bridge0 addm vtnet3;ifconfig bridge0 stp vtnet3;
up|YES|ETH1,ETH3||up|ifconfig bridge0 addm vtnet3;ifconfig bridge0 stp vtnet3;ifconfig vtnet3 up;
deletem|NO|ETH1,ETH3|NO|deletem|ifconfig bridge0 deletem vtnet2;
noup|NO|ETH1,ETH3|NO|up|ifconfig bridge0 deletem vtnet2;ifconfig vtnet3 up;
proto|NO|ETH1,ETH2||proto|ifconfig bridge0 proto rstp;
EOF_T15
}

t22() {
    # Generation changed before the first command: nothing live.
    ch_sandbox t15_gen_first YES || return 1
    printf '1\n' > "$d/hook.trig"
    ch_ctx 'ETH1,ETH3'
    export MOCK_POST_RELOAD_HOOK="$d/hook.trig" MOCK_POST_RELOAD_MATCH='<members>opt1,opt4</members>' MOCK_POST_RELOAD_ACTION=edit_xml
    run_ctx || true
    unset MOCK_POST_RELOAD_HOOK MOCK_POST_RELOAD_MATCH MOCK_POST_RELOAD_ACTION
    if [ "$(count_lines "$CALL_ORDER_LOG")" -ne 0 ] || ! grep -q '\[WARN\].*config.xml generation changed' "$LOG"; then
        echo "t15_gen_first"; cat "$CALL_ORDER_LOG"; return 1
    fi
    # A card MAC changes right before a command: WARN "after reboot", nothing more.
    for _k in up:vtnet3 stp:vtnet1 stp:vtnet2; do
        ch_sandbox "t15_mac_${_k%%:*}_${_k#*:}" YES || return 1
        ch_ctx 'ETH1,ETH3'
        export MOCK_IFC_MAC_AFTER="${_k%%:*}" MOCK_IFC_MAC_DEV="${_k#*:}"
        run_ctx || { unset MOCK_IFC_MAC_AFTER MOCK_IFC_MAC_DEV; echo "t15_mac rc"; return 1; }
        unset MOCK_IFC_MAC_AFTER MOCK_IFC_MAC_DEV
        _last=$(tail -n 1 "$CALL_ORDER_LOG")
        case "$_k" in up:*|stp:vtnet2) _w='ifconfig vtnet3 up' ;; *) _w='ifconfig bridge0 stp vtnet3' ;; esac
        if [ "$_last" != "$_w" ] || ! grep -q '\[WARN\].*Live bridge BRIDGE0 (bridge0).*MAC.*changes will take effect after reboot' "$LOG" \
            || [ "$(grep -c '^transit|' "$BRIDGES_FILE")" -ne 1 ]; then
            echo "t15_mac_$_k: $(tr '\n' ';' < "$CALL_ORDER_LOG")"; grep WARN "$LOG"; return 1
        fi
    done
    # The topology check after the commands fails (stp had no effect): WARN + TRANSIENT, transit kept.
    ch_sandbox t15_topo YES || return 1
    ch_ctx 'ETH1,ETH3'
    _rc=0
    export MOCK_IFC_NOOP=stp PFCTX_MAX_RERUNS=0
    run_ctx || _rc=$?
    unset MOCK_IFC_NOOP PFCTX_MAX_RERUNS
    if [ "$_rc" -eq 0 ] || [ "$(grep -c '^transit|' "$BRIDGES_FILE")" -ne 1 ] \
        || ! grep -q '\[WARN\].*Live bridge BRIDGE0 (bridge0): the topology check failed after the live change; changes will take effect after reboot (TRANSIENT bridge_change_failed)' "$LOG"; then
        echo "t15_topo rc=$_rc"; grep -E 'WARN|ERROR' "$LOG"; return 1
    fi
}

# ---------------------------------------------------------------- 16
# A failure of every command is WARN "after reboot" + TRANSIENT (exit 1), config.xml and the steps
# already done are kept, the transit record stays; the next run finishes forward only. An interruption
# right after the commit (--early: config.xml and the records, nothing live) and between the commit and
# the records update (old confirmed + intent + transit) is finished by the next run; after a reboot
# (pfSense built the new pair) the transit record is dropped without any command.
t16_fail_rows() {
    _ok='02:00:00:00:00:22|02:00:00:00:00:44'
    # case|live RSTP|BRIDGE0|RSTP|failing verb
    while IFS='|' read -r _k _lr _b _r _fv; do
        [ -n "$_k" ] || continue
        ch_sandbox "t16_$_k" "$_lr" || return 1
        case "$_k" in
            upnew_*) sed 's/^FLAGS=.*/FLAGS=UP/' "$d/net/ifaces/vtnet3" > "$d/net/ifaces/vtnet3.t" && mv "$d/net/ifaces/vtnet3.t" "$d/net/ifaces/vtnet3" ;;
        esac
        ch_ctx "$_b" "$_r"
        _rc=0
        export MOCK_IFC_FAIL="$_fv" PFCTX_MAX_RERUNS=0
        run_ctx || _rc=$?
        unset MOCK_IFC_FAIL PFCTX_MAX_RERUNS
        _tr=1; [ "$_b" = "ETH1,ETH2" ] && _tr=0
        # The failed command is the last one: nothing runs after a failure.
        if [ "$_rc" -eq 0 ] || [ "$(grep -c '^transit|' "$BRIDGES_FILE")" -ne "$_tr" ] \
            || ! tail -n 1 "$CALL_ORDER_LOG" | grep -q -- " ${_fv}\( \|\$\)" \
            || ! grep -q "\\[WARN\\].*Live bridge BRIDGE0 (bridge0): ifconfig .*${_fv} .*failed; changes will take effect after reboot (TRANSIENT bridge_change_failed)" "$LOG"; then
            echo "t16_$_k rc=$_rc"; cat "$CALL_ORDER_LOG"; grep -E 'WARN|ERROR|Updated' "$LOG"; cat "$BRIDGES_FILE"; return 1
        fi
        : > "$CALL_ORDER_LOG"
        run_ctx || { echo "t16_$_k retry rc"; grep -E 'WARN|ERROR' "$LOG"; return 1; }
        _p="$CH_OLD"; [ "$_b" = "ETH1,ETH3" ] && _p="$_ok"
        if ! ch_one_confirmed "$_p" || ! grep -q 'Updated live bridge BRIDGE0 (bridge0)' "$LOG" || ! ch_three_stp \
            || [ "$(sort -u "$MEMBER_COUNT_LOG" | tail -n 1)" -gt "$([ "$_r" = "NO" ] && echo 2 || echo 3)" ]; then
            echo "t16_$_k retry"; cat "$CALL_ORDER_LOG" "$BRIDGES_FILE"; return 1
        fi
    done
}

t16() {
    t16_fail_rows <<EOF_T16A
up|YES|ETH1,ETH3||up
addm|YES|ETH1,ETH3||addm
stp|YES|ETH1,ETH3||stp
deletem|YES|ETH1,ETH3||deletem
no_deletem|NO|ETH1,ETH3|NO|deletem
no_addm|NO|ETH1,ETH3|NO|addm
unstp|YES|ETH1,ETH2|NO|-stp
proto|NO|ETH1,ETH2||proto
EOF_T16A
}

t23() {
    t16_fail_rows <<EOF_T16B
upnew_down|YES|ETH1,ETH3||down
upnew_addm|YES|ETH1,ETH3||addm
upnew_stp|YES|ETH1,ETH3||stp
upnew_up|YES|ETH1,ETH3||up
on_stp|NO|ETH1,ETH3||stp
on_addm|NO|ETH1,ETH3||addm
off_addm|YES|ETH1,ETH3|NO|addm
EOF_T16B
}

t24() {
    _ok='02:00:00:00:00:22|02:00:00:00:00:44'
    # Interrupted right after the commit: --early wrote config.xml and the records (confirmed + transit).
    for _r in YES NO; do
        ch_sandbox "t16_early_$_r" "$_r" || return 1
        ch_ctx 'ETH1,ETH3' "$([ "$_r" = NO ] && echo NO)"
        run_ctx --early || return 1
        if [ "$(count_lines "$CALL_ORDER_LOG")" -ne 0 ] \
            || ! grep -q "^transit|0|[0-9a-f]\{8\}|bridge0|$CH_OLD\$" "$BRIDGES_FILE" \
            || ! grep -q "^confirmed|0|[0-9a-f]\{8\}|bridge0|$_ok\$" "$BRIDGES_FILE"; then
            echo "t16_early_$_r early"; cat "$BRIDGES_FILE"; return 1
        fi
        # Interrupted between the commit and the records update: old confirmed + intent + transit.
        if [ "$_r" = "NO" ]; then
            _nid=$(sed -n 's/^confirmed|0|\([0-9a-f]*\)|.*/\1/p' "$BRIDGES_FILE")
            printf '%s\nintent|0|%s|bridge0|%s\ntransit|0|%s|bridge0|%s\n' "$RM_REC" "$_nid" "$_ok" "$_nid" "$CH_OLD" > "$BRIDGES_FILE"
        fi
        run_ctx || { echo "t16_early_$_r normal rc"; grep -E 'WARN|ERROR' "$LOG"; return 1; }
        if ! ch_one_confirmed "$_ok" || ! grep -q 'Updated live bridge BRIDGE0 (bridge0)' "$LOG"; then
            echo "t16_early_$_r normal"; cat "$CALL_ORDER_LOG" "$BRIDGES_FILE"; return 1
        fi
    done
    # Retry states of the admission (RSTP=YES, transit open): the new card a member without STP and
    # UP -> down, stp, up, deletem old; a member with STP but DOWN -> up, deletem old.
    for _k in nostp_up stp_down; do
        ch_sandbox "t16_$_k" YES || return 1
        ch_ctx 'ETH1,ETH3'
        run_ctx --early || return 1
        if [ "$_k" = "nostp_up" ]; then
            ch_members "vtnet1|$RM_STP" "vtnet2|$RM_STP" "vtnet3|$CH_NOSTP"
            sed 's/^FLAGS=.*/FLAGS=UP/' "$d/net/ifaces/vtnet3" > "$d/net/ifaces/vtnet3.t" && mv "$d/net/ifaces/vtnet3.t" "$d/net/ifaces/vtnet3"
            _want='ifconfig vtnet3 down;ifconfig bridge0 stp vtnet3;ifconfig vtnet3 up;ifconfig bridge0 deletem vtnet2;'
        else
            ch_members "vtnet1|$RM_STP" "vtnet2|$RM_STP" "vtnet3|$RM_STP"
            _want='ifconfig vtnet3 up;ifconfig bridge0 deletem vtnet2;'
        fi
        run_ctx || { echo "t16_$_k rc"; grep -E 'WARN|ERROR' "$LOG"; return 1; }
        if [ "$(tr '\n' ';' < "$CALL_ORDER_LOG")" != "$_want" ] || ! ch_three_stp || ! ch_one_confirmed "$_ok"; then
            echo "t16_$_k: $(tr '\n' ';' < "$CALL_ORDER_LOG")"; cat "$d/members_stp.log" 2>/dev/null; return 1
        fi
    done
    # Reboot with transit: pfSense built the new pair from config.xml -> no command, transit dropped.
    ch_sandbox t16_reboot YES || return 1
    ch_ctx 'ETH1,ETH3'
    run_ctx --early || return 1
    ch_members "vtnet1|$RM_STP" "vtnet3|$RM_STP"
    sed 's/^FLAGS=.*/FLAGS=UP/' "$d/net/ifaces/vtnet3" > "$d/net/ifaces/vtnet3.t" && mv "$d/net/ifaces/vtnet3.t" "$d/net/ifaces/vtnet3"
    run_ctx || return 1
    if [ "$(count_lines "$CALL_ORDER_LOG")" -ne 0 ] || ! ch_one_confirmed "$_ok"; then
        echo "t16_reboot"; cat "$CALL_ORDER_LOG" "$BRIDGES_FILE"; return 1
    fi
}

run_case 1  "Живое создание BRIDGE0 (RSTP=YES и NO): порядок шагов, топология, повтор UNCHANGED, без reload, sysctl только фильтрация моста" t01
run_case 2  "Живое создание после --early при XML_COMMIT_STATE=UNCHANGED" t02
run_case 3  "Существующий живой bridgeN отличается (неполный состав, участник DOWN): не пересоздавать, WARN после перезагрузки" t03
run_case 4  "Смена поколения config.xml после коммита блокирует живое создание" t04
run_case 5  "Подмена MAC участника или чужой живой мост перед созданием блокируют живое создание" t05
run_case 6  "Сбой или отложенный reload (apply.pending) блокируют живое создание" t06
run_case 7  "Сбой создания: TRANSIENT/ERROR без отката XML; неполный bridgeN -> WARN нужна перезагрузка и без пересоздания" t07
run_case 8  "Прямой тест PHP-фрагмента pfctxBridgeCreate: порядок вызовов, already_exists, not_found, bad_request" t08
run_case 9  "LAN, живые маршруты и restartallwan/rc.reload_all не затрагиваются; sysctl только pfil_bridge/pfil_member" t09
run_case 10 "Контракт упаковки: pfctxBridgeCreate и pfctxBridgeDestroy проходят php -l и включены в build-package.sh и test_packaging.sh" t10
run_case 11 "Фильтрация на интерфейсе моста вживую (часть 1): только отличающиеся значения, pfil_bridge раньше pfil_member, сбой sysctl - WARN и повтор" t11
run_case 12 "Живое удаление своего моста (часть 1): pfctxBridgeDestroy для точно своего (пара, описание, без адреса), иначе WARN до перезагрузки" t12
run_case 13 "Прямой тест PHP-фрагмента pfctxBridgeDestroy: порядок вызовов, bad_request, missing_api, still_configured, not_found, members_mismatch, destroy_failed" t13
run_case 14 "Изменение своего работающего моста на месте (часть 1): RSTP в обе стороны и замена одной карты (RSTP=YES/NO), повтор без ifconfig" t14
run_case 15 "Изменение на месте (часть 1): лишняя карта/нет общей/описание/адрес/новая карта в чужом мосту - WARN" t15
run_case 16 "Изменение на месте (часть 1): сбой команд up/addm/stp/deletem/-stp/proto - WARN+TRANSIENT и доводка" t16
run_case 17 "Фильтрация на интерфейсе моста вживую (часть 2): --early, чужой мост, tunable админа и NETWORK!=YES не трогают" t17
run_case 18 "Живое удаление своего моста (часть 2): сбой destroy - WARN+TRANSIENT и повтор; обрыв после SAVED; --early; смена поколения" t18
run_case 19 "Живое удаление своего моста (часть 3): возврат фильтрации member=1 затем bridge=0, запись админа блокирует, чужой мост нет, сбой - повтор" t19
run_case 20 "Изменение своего работающего моста на месте (часть 2): RSTP+замена в одном прогоне, новая карта UP, замена обеих карт - WARN без transit" t20
run_case 21 "Изменение на месте (часть 2): смена поколения config.xml после каждой команды - WARN и доводка следующим прогоном" t21
run_case 22 "Изменение на месте (часть 3): смена поколения до первой команды, подмена MAC перед командой, сбой проверки топологии - WARN+TRANSIENT" t22
run_case 23 "Изменение на месте (часть 2): сбой команд для новой карты UP и совмещённого RSTP+замена - WARN+TRANSIENT и доводка" t23
run_case 24 "Изменение на месте (часть 3): обрыв после commit (--early) и между commit и записью, доводка состояний, перезагрузка с transit" t24
run_cases_wait

host_guard_fp "$TMPDIR_ROOT/host.guard.start" > "$TMPDIR_ROOT/host.guard.after"
if ! cmp -s "$TMPDIR_ROOT/host.guard.before" "$TMPDIR_ROOT/host.guard.after"; then
    _hg_chg=$(diff "$TMPDIR_ROOT/host.guard.before" "$TMPDIR_ROOT/host.guard.after" | sed -n 's/^[<>] //p' | tr '\n' ' ')
    report_case "0" "HOST GUARD: pfSense paths of the host changed" "FAIL" "$_hg_chg"
fi

echo "SUMMARY: PASS=$PASS_COUNT FAIL=$FAIL_COUNT SKIP=$SKIP_COUNT"
[ "$FAIL_COUNT" -eq 0 ]
