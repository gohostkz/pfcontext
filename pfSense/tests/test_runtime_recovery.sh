#!/bin/sh
# Stage 0.4.10: runtime network snapshot, targeted NOT_SAVED recovery,
# XML_COMMIT_STATE policy, post-restartallwan gateway reconciliation,
# LAN preservation, and event queue boundary hardening (28 cases).
set -u

SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
# shellcheck source=tests/lib_common.sh
. "$SCRIPT_DIR/lib_common.sh"
REPO_DIR=$(CDPATH= cd -- "$SCRIPT_DIR/.." && pwd)
SRC_DIR="${PFCTX_SRC_DIR:-$REPO_DIR}"

CONTEXT_ONLY="$SRC_DIR/etc/context.d/ContextOnly"
CHANGEPASS="$SRC_DIR/etc/phpshellsessions/ChangePassTool"
SYNC_CONF="$SRC_DIR/etc/context.d/modules/sync-conf.sh"
RELOAD_IFACE="$SRC_DIR/etc/context.d/modules/reload-iface.sh"
PFCTL_MOD="$SRC_DIR/etc/context.d/modules/pfctl.sh"
FIXTURE_XML="$SCRIPT_DIR/fixtures/config.xml"

PASS_COUNT=0
FAIL_COUNT=0
SKIP_COUNT=0



PHP_REAL=$(first_executable "${PHP_BINARY:-php}" php php8.3 /opt/pf/php-tools/extracted/usr/bin/php8.3 || true)
REAL_XMLSTARLET=$(first_executable "${XMLSTARLET_BINARY:-xmlstarlet}" xmlstarlet xml /opt/pf/php-tools/extracted/usr/bin/xmlstarlet || true)
REAL_MD5SUM=$(first_executable md5sum || true)

if [ -z "$PHP_REAL" ] || [ -z "$REAL_XMLSTARLET" ] || [ -z "$T_LOCK_BIN" ] || [ -z "$REAL_MD5SUM" ]; then
    report_case "0" "Проверка зависимостей (php, xmlstarlet, lockf|flock, md5sum)" "SKIP" "dependency_missing"
    echo "SUMMARY: PASS=$PASS_COUNT FAIL=$FAIL_COUNT SKIP=$SKIP_COUNT"
    exit 0
fi

for req in "$CONTEXT_ONLY" "$CHANGEPASS" "$SYNC_CONF" "$RELOAD_IFACE" "$PFCTL_MOD" "$FIXTURE_XML"; do
    if [ ! -f "$req" ]; then
        report_case "0" "Проверка файлов проекта ($req)" "FAIL" "missing_required_file"
        echo "SUMMARY: PASS=$PASS_COUNT FAIL=$FAIL_COUNT SKIP=$SKIP_COUNT"
        exit 1
    fi
done

TMPDIR_ROOT=$(umask 077 && mktemp -d "${TMPDIR:-/tmp}/pfctx_rec.XXXXXX")
trap 'rm -rf "$TMPDIR_ROOT"' EXIT
export PFCTX_LOGLEVEL_FILE="$TMPDIR_ROOT/loglevel"

MOCK_BIN="$TMPDIR_ROOT/bin"
INC_DIR="$TMPDIR_ROOT/inc"
mkdir -p "$MOCK_BIN" "$INC_DIR"

REAL_CP=$(command -v cp)
REAL_MV=$(command -v mv)
REAL_SED=$(command -v sed)
REAL_UNAME=$(command -v uname)

# ---- pfSense include mocks for ChangePassTool ----
cat > "$INC_DIR/config.inc" <<'EOF'
<?php
$g = [];
function config_del_path($path) {}
function write_config($desc) {
    global $pfctx_new_hash, $pfctx_username;
    $path = getenv('MOCK_XML_FILE');
    $lockfile = getenv('PFCTX_CONFIG_LOCK');
    $fp = fopen($lockfile, 'c+');
    if (!$fp) { return false; }
    if (!flock($fp, LOCK_EX | LOCK_NB)) {
        $t0 = time();
        while (!flock($fp, LOCK_EX | LOCK_NB)) {
            if (time() - $t0 >= 5) { fclose($fp); return false; }
            usleep(50000);
        }
    }
    $cmd = 'xml ed -L -u ' . escapeshellarg("//user[name='{$pfctx_username}']/bcrypt-hash")
         . ' -v ' . escapeshellarg($pfctx_new_hash)
         . ' -u /pfsense/revision/time -v 2000 -u /pfsense/revision/description -v "password changed" -u /pfsense/revision/username -v "(system)"'
         . ' ' . escapeshellarg($path);
    $rc = 0;
    system($cmd, $rc);
    flock($fp, LOCK_UN);
    fclose($fp);
    return $rc === 0 ? ['written' => true] : false;
}
EOF
cat > "$INC_DIR/auth.inc" <<'EOF'
<?php
function index_users() { return []; }
function getUserEntry($username) {
    global $pfctx_username;
    $pfctx_username = $username;
    $path = getenv('MOCK_XML_FILE');
    if ($username !== 'admin') { return ['item' => null]; }
    $hash = trim((string)shell_exec('xml sel -t -m "//user[name=\'admin\']" -v "bcrypt-hash" -n ' . escapeshellarg($path) . ' 2>/dev/null'));
    return ['item' => ['name' => 'admin', 'uid' => '0', 'bcrypt-hash' => $hash]];
}
function local_user_set_password(&$user_item_config, $password) {
    global $pfctx_new_hash;
    if (strlen($password) > 72) { return false; }
    $hash = password_hash($password, PASSWORD_BCRYPT);
    if ($hash === false) { return false; }
    $pfctx_new_hash = $hash;
    $user_item_config['item']['bcrypt-hash'] = $hash;
    return true;
}
function local_user_set($user) { return true; }
function is_account_disabled($username) { return false; }
function is_account_expired($username) { return false; }
EOF
cat > "$INC_DIR/functions.inc" <<'EOF'
<?php
if (!function_exists('gettext')) { function gettext($s) { return $s; } }
EOF
cat > "$INC_DIR/pfSsh_runner.php" <<EOF
<?php
\$code = file_get_contents('$CHANGEPASS');
eval(\$code);
EOF

# ---- Stateful OS / pfSense command mocks ----
cat > "$MOCK_BIN/$T_LOCK_TOOL" <<EOF
#!/bin/sh
# Lock tool mock (lockf or flock, whichever the host has; tests/lib_common.sh).
if [ -n "\${MOCK_CONFIG_LOCK_READY:-}" ]; then
    for _fa in "\$@"; do
        # The lock target is a path argument or, in fd form, an inherited descriptor: compared by
        # dev:inode through php://fd (no /proc on FreeBSD).
        case "\$_fa" in
            ''|*[!0-9]*) [ "\$_fa" = "\${PFCTX_CONFIG_LOCK:-}" ] && : > "\$MOCK_CONFIG_LOCK_READY" ;;
            *) "$PHP_REAL" -r '\$a = @fstat(@fopen("php://fd/" . \$argv[1], "r")); \$b = @stat(\$argv[2]);
                   exit(\$a && \$b && \$a["dev"] === \$b["dev"] && \$a["ino"] === \$b["ino"] ? 0 : 1);' \
                   "\$_fa" "\${PFCTX_CONFIG_LOCK:-}" 2>/dev/null && : > "\$MOCK_CONFIG_LOCK_READY" ;;
        esac
    done
fi
# One refused no-wait attempt: "flock -n" or "lockf -t 0".
if [ -n "\${MOCK_FLOCK_CONFLICT_ONCE_DIR:-}" ] && [ ! -e "\$MOCK_FLOCK_CONFLICT_ONCE_DIR" ]; then
    _fp=""
    for _fa in "\$@"; do
        if [ "\$_fa" = "-n" ] || { [ "\$_fp" = "-t" ] && [ "\$_fa" = "0" ]; }; then
            mkdir -p "\$MOCK_FLOCK_CONFLICT_ONCE_DIR" 2>/dev/null || true
            exit 75
        fi
        _fp=\$_fa
    done
fi
exec "$T_LOCK_BIN" "\$@"
EOF

cat > "$MOCK_BIN/php" <<EOF
#!/bin/sh
exec "$PHP_REAL" "\$@"
EOF

cat > "$MOCK_BIN/xml" <<EOF
#!/bin/sh
if [ "\${1:-}" = "sel" ] && [ -n "\${MOCK_XML_SEL_TRUNC_MATCH:-}" ]; then
    for _xa in "\$@"; do
        case "\$_xa" in
            *"\$MOCK_XML_SEL_TRUNC_MATCH"*)
                . "$SCRIPT_DIR/lib_xmlmock.sh"
                xmlmock_trunc_out "\$@"
                exit 0
                ;;
        esac
    done
fi
if [ "\${1:-}" = "val" ] && [ -n "\${MOCK_FAIL_XML_VAL_FILE:-}" ]; then
    _last=""
    for _a in "\$@"; do _last="\$_a"; done
    if [ "\$_last" = "\$MOCK_FAIL_XML_VAL_FILE" ]; then
        echo "Simulated xml val failure on \$_last" >&2
        exit 1
    fi
fi
exec "$REAL_XMLSTARLET" "\$@"
EOF

cat > "$MOCK_BIN/sed" <<EOF
#!/bin/sh
if [ "$T_SED_GNU" = "1" ] && [ "\${1:-}" = "-i" ] && [ "\${2:-}" = "" ]; then
    shift 2
    exec "$REAL_SED" -i "\$@"
fi
exec "$REAL_SED" "\$@"
EOF

cat > "$MOCK_BIN/mv" <<EOF
#!/bin/sh
_mv_last=""
for _mv_a in "\$@"; do _mv_last="\$_mv_a"; done
case "\$_mv_last" in
    *resolv.conf)
        if [ -n "\${MOCK_RESOLV_AFTER_HOOK:-}" ]; then
            "$REAL_MV" "\$@" || exit \$?
            eval "\$MOCK_RESOLV_AFTER_HOOK"
            exit 0
        fi
        ;;
    *config.xml)
        if [ -n "\${MOCK_EXT_EDIT_BEFORE_MV:-}" ] && [ -n "\${MOCK_XML_FILE:-}" ]; then
            "$REAL_XMLSTARLET" ed -L -u "//system/domain" -v "\$MOCK_EXT_EDIT_BEFORE_MV" "\$MOCK_XML_FILE"
        fi
        if [ "\${MOCK_MV_UNKNOWN:-0}" = "1" ]; then
            printf 'CORRUPT-UNKNOWN' > "\$_mv_last"
            exit 1
        fi
        if [ "\${MOCK_FAIL_MV:-0}" = "1" ]; then
            [ -z "\${MOCK_MV_FAIL_HOOK:-}" ] || eval "\$MOCK_MV_FAIL_HOOK"
            echo "Simulated mv failure" >&2
            exit 1
        fi
        if [ -n "\${MV_COUNT_FILE:-}" ]; then
            n=0; [ -f "\$MV_COUNT_FILE" ] && n=\$(cat "\$MV_COUNT_FILE")
            echo \$((n + 1)) > "\$MV_COUNT_FILE"
        fi
        if [ -n "\${MOCK_MV_AFTER_HOOK:-}" ]; then
            "$REAL_MV" "\$@" || exit \$?
            eval "\$MOCK_MV_AFTER_HOOK"
            exit 0
        fi
        ;;
esac
exec "$REAL_MV" "\$@"
EOF

cat > "$MOCK_BIN/rm" <<'EOF'
#!/bin/sh
if [ -n "${PFCTX_CONFIG_CACHE:-}" ]; then
    for _a in "$@"; do
        if [ "$_a" = "$PFCTX_CONFIG_CACHE" ] && [ "${MOCK_FAIL_CACHE_RM:-0}" = "1" ]; then
            echo "Simulated cache removal failure" >&2
            exit 1
        fi
    done
fi
exec /bin/rm "$@"
EOF

cat > "$MOCK_BIN/mount" <<'EOF'
#!/bin/sh
[ "$#" -eq 0 ] && exit 0
exit 0
EOF
cat > "$MOCK_BIN/umount" <<'EOF'
#!/bin/sh
exit 0
EOF

cat > "$MOCK_BIN/uname" <<EOF
#!/bin/sh
if [ "\${1:-}" = "-n" ] && [ -n "\${MOCK_HOSTNAME_FILE:-}" ] && [ -f "\$MOCK_HOSTNAME_FILE" ]; then
    cat "\$MOCK_HOSTNAME_FILE"
    exit 0
fi
exec "$REAL_UNAME" "\$@"
EOF

cat > "$MOCK_BIN/hostname" <<'EOF'
#!/bin/sh
if [ "$#" -eq 0 ]; then
    cat "${MOCK_HOSTNAME_FILE:-/etc/hostname}"
    exit 0
fi
if [ -n "${MOCK_HOSTNAME_HOOK:-}" ]; then
    sh -c "$MOCK_HOSTNAME_HOOK" sh "$1"
fi
if [ "${MOCK_FAIL_HOSTNAME:-0}" = "1" ]; then
    echo "Simulated hostname failure" >&2
    exit 1
fi
printf '%s\n' "$1" > "$MOCK_HOSTNAME_FILE"
echo "$1" >> "${HOSTNAME_LOG:-/dev/null}"
exit 0
EOF

cat > "$MOCK_BIN/ifconfig" <<'EOF'
#!/bin/sh
# Stateful interface simulator in $MOCK_NET_DIR/ifaces/<iface>
_if_dir="$MOCK_NET_DIR/ifaces"
_if_ord="$MOCK_NET_DIR/if_order"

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
    grep '^IP=' "$_f" | while IFS='=' read -r _k _val; do
        _ip="${_val%%|*}"
        _mask="${_val#*|}"
        printf '\tinet %s netmask %s broadcast 255.255.255.255\n' "$_ip" "$_mask"
    done
    exit 0
fi

if [ -n "${MOCK_IFACE_WRITE_HOOK:-}" ]; then
    sh -c "$MOCK_IFACE_WRITE_HOOK"
fi

shift
# Re-check existence after hook (allows simulating NIC detach mid-run)
if [ ! -f "$_f" ]; then
    echo "ifconfig: interface $_dev does not exist" >&2
    exit 1
fi

if [ "${MOCK_FAIL_IFACE_ALL:-0}" = "1" ]; then
    exit 1
fi

_cur_mac=$(sed -n 's/^MAC=//p' "$_f" | head -n 1)
_cur_flags=$(sed -n 's/^FLAGS=//p' "$_f" | head -n 1)
_cur_descr=$(sed -n 's/^DESCR=//p' "$_f" | head -n 1)

_cmd="$*"
case "$_cmd" in
    *" down"*|"down"|*" delete"*|"delete")
        echo "FORBIDDEN ifconfig $_dev $_cmd" >> "${FORBIDDEN_OPS_LOG:-/dev/null}"
        echo "ifconfig $_dev $_cmd" >> "${IFACE_LOG:-/dev/null}"
        exit 1
        ;;
esac

echo "ifconfig $_dev $_cmd" >> "${IFACE_LOG:-/dev/null}"

if [ -n "${MOCK_DETACH_ON_IFACE:-}" ] && [ "$_dev" = "$MOCK_DETACH_ON_IFACE" ]; then
    /bin/rm -f "$_f"
    echo "ifconfig: interface $_dev does not exist" >&2
    exit 1
fi

if [ "${1:-}" = "ether" ] && [ "$#" -ge 2 ]; then
    _new_mac="$2"
    _tmp="${_f}.tmp.$$"
    {
        printf 'MAC=%s\n' "$_new_mac"
        printf 'FLAGS=%s\n' "${_cur_flags:-UP}"
        printf 'DESCR=%s\n' "$_cur_descr"
        grep '^IP=' "$_f" || true
    } > "$_tmp" && /bin/mv "$_tmp" "$_f"
    exit 0
fi

if [ "${1:-}" = "description" ] && [ "$#" -ge 2 ]; then
    _new_descr="$2"
    _tmp="${_f}.tmp.$$"
    {
        printf 'MAC=%s\n' "$_cur_mac"
        printf 'FLAGS=%s\n' "${_cur_flags:-UP}"
        printf 'DESCR=%s\n' "$_new_descr"
        grep '^IP=' "$_f" || true
    } > "$_tmp" && /bin/mv "$_tmp" "$_f"
    exit 0
fi

if [ "${1:-}" = "inet" ] && [ "${3:-}" = "-alias" ]; then
    _del_ip="$2"
    if [ -n "${MOCK_FAIL_IFACE_IP:-}" ] && [ "$_del_ip" = "$MOCK_FAIL_IFACE_IP" ]; then
        exit 1
    fi
    _tmp="${_f}.tmp.$$"
    {
        printf 'MAC=%s\n' "$_cur_mac"
        printf 'FLAGS=%s\n' "${_cur_flags:-UP}"
        printf 'DESCR=%s\n' "$_cur_descr"
        grep '^IP=' "$_f" | grep -Fv "IP=${_del_ip}|" || true
    } > "$_tmp" && /bin/mv "$_tmp" "$_f"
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
    if [ -n "${MOCK_FAIL_IFACE_IP:-}" ] && [ "$_new_ip" = "$MOCK_FAIL_IFACE_IP" ]; then
        echo "Simulated ifconfig fail for $_new_ip" >&2
        exit 1
    fi
    if [ -n "${MOCK_FAIL_ROLLBACK_IFACE:-}" ] && [ "${_dev}:${_new_ip}" = "$MOCK_FAIL_ROLLBACK_IFACE" ]; then
        echo "Simulated ifconfig rollback fail for $_dev:$_new_ip" >&2
        exit 1
    fi
    _tmp="${_f}.tmp.$$"
    {
        printf 'MAC=%s\n' "$_cur_mac"
        printf 'FLAGS=%s\n' "${_cur_flags:-UP}"
        printf 'DESCR=%s\n' "$_new_descr"
        if [ "$_is_alias" -eq 1 ]; then
            # Match FreeBSD TAILQ_INSERT_TAIL semantics: `alias` appends at the tail of existing IPv4s.
            grep '^IP=' "$_f" || true
            if ! grep -Fq "IP=${_new_ip}|" "$_f"; then
                printf 'IP=%s|%s\n' "$_new_ip" "$_new_mask"
            fi
        else
            printf 'IP=%s|%s\n' "$_new_ip" "$_new_mask"
            # Preserve all secondary aliases (line 2+) when replacing primary IP!
            grep '^IP=' "$_f" | sed -n '2,$p' || true
        fi
    } > "$_tmp" && /bin/mv "$_tmp" "$_f"
    if [ -n "${MOCK_IFACE_DROP_GW_ONCE:-}" ] && [ ! -e "$MOCK_IFACE_DROP_GW_ONCE" ]; then
        : > "$MOCK_IFACE_DROP_GW_ONCE"
        grep -v '^default[[:space:]]' "$MOCK_ROUTES_FILE" > "${MOCK_ROUTES_FILE}.tmp" || true
        /bin/mv "${MOCK_ROUTES_FILE}.tmp" "$MOCK_ROUTES_FILE"
    fi
    if [ -n "${MOCK_IFACE_AFTER_HOOK:-}" ]; then sh -c "$MOCK_IFACE_AFTER_HOOK"; fi
    if [ -n "${MOCK_IFACE_FAIL_AFTER_ONCE:-}" ] && [ ! -e "$MOCK_IFACE_FAIL_AFTER_ONCE" ]; then
        : > "$MOCK_IFACE_FAIL_AFTER_ONCE"
        exit 1
    fi
    exit 0
fi

exit 0
EOF

cat > "$MOCK_BIN/netstat" <<'EOF'
#!/bin/sh
if [ -n "${MOCK_NETSTAT_FAIL_WHEN:-}" ] && [ -e "$MOCK_NETSTAT_FAIL_WHEN" ]; then exit 1; fi
echo "Routing tables"
echo "Internet:"
echo "Destination        Gateway            Netif"
if [ -f "${MOCK_ROUTES_FILE:-}" ]; then
    cat "$MOCK_ROUTES_FILE"
fi
exit 0
EOF

cat > "$MOCK_BIN/route" <<'EOF'
#!/bin/sh
_rf="${MOCK_ROUTES_FILE:?}"
if [ -n "${MOCK_ROUTE_HOOK:-}" ]; then
    sh -c "$MOCK_ROUTE_HOOK"
fi
if [ "${1:-}" = "flush" ]; then
    echo "FORBIDDEN route flush" >> "${FORBIDDEN_OPS_LOG:-/dev/null}"
    echo "route $*" >> "${ROUTE_LOG:-/dev/null}"
    exit 1
fi
echo "route $*" >> "${ROUTE_LOG:-/dev/null}"
if [ "${1:-}" = "delete" ] && [ "${2:-}" = "default" ]; then
    if [ "${MOCK_FAIL_ROUTE_DEL:-0}" = "1" ]; then
        exit 1
    fi
    if [ -n "${3:-}" ] && [ "$(awk '/^default[[:space:]]/{print $2; exit}' "$_rf")" != "$3" ]; then
        exit 1
    fi
    _tmp="${_rf}.tmp.$$"
    grep -v '^default[[:space:]]' "$_rf" > "$_tmp" || true
    /bin/mv "$_tmp" "$_rf"
    exit 0
fi
if [ "${1:-}" = "add" ] && [ "${2:-}" = "default" ] && [ -n "${3:-}" ]; then
    _gw="$3"
    if [ -n "${MOCK_FAIL_ROUTE_ADD:-}" ] && [ "$_gw" = "$MOCK_FAIL_ROUTE_ADD" ]; then
        exit 1
    fi
    if [ -n "${MOCK_FAIL_ROLLBACK_ROUTE:-}" ] && [ "$_gw" = "$MOCK_FAIL_ROLLBACK_ROUTE" ]; then
        exit 1
    fi
    if grep -q '^default[[:space:]]' "$_rf"; then
        echo "DUPLICATE_DEFAULT_ADD $_gw" >> "${ROUTE_DUP_LOG:-/dev/null}"
    fi
    # Simulate FreeBSD ENETUNREACH check: gateway must be on-link with a configured IPv4 subnet
    _on_link=0
    for _iff in "$MOCK_NET_DIR"/ifaces/*; do
        [ -f "$_iff" ] || continue
        _match_line=$(grep '^IP=' "$_iff" | while IFS='=' read -r _k _val; do
            _nip="${_val%%|*}"; _nmk="${_val#*|}"
            awk -v ip="$_nip" -v mk="$_nmk" -v gw="$_gw" 'BEGIN {
                split(ip,a,"."); split(mk,m,"."); split(gw,g,".");
                ok=1;
                for(i=1;i<=4;i++) {
                    if (m[i]==255 && a[i]!=g[i]) { ok=0; break; }
                }
                if (ok) { print "1"; exit; }
            }'
        done)
        if [ -n "$_match_line" ]; then _on_link=1; break; fi
    done
    if [ "$_on_link" -ne 1 ]; then
        echo "route: writing to routing socket: Network is unreachable (gw=$_gw)" >&2
        exit 1
    fi
    _tmp="${_rf}.tmp.$$"
    {
        printf 'default\t%s\twan\n' "$_gw"
        grep -v '^default[[:space:]]' "$_rf" || true
    } > "$_tmp" && /bin/mv "$_tmp" "$_rf"
    exit 0
fi
exit 0
EOF

cat > "$MOCK_BIN/pfSsh.php" <<EOF
#!/bin/sh
if [ "\${1:-}" = playback ] && [ "\${2:-}" = ChangePassTool ] \
    && [ "\${MOCK_ASSERT_PW_CACHE_GONE:-0}" = 1 ] && [ -e "\${PFCTX_CONFIG_CACHE:-}" ]; then
    : > "\${MOCK_PW_STALE_SEEN:?}"
    exit 1
fi
if [ "\${1:-}" = "playback" ] && [ "\${2:-}" = "restartallwan" ]; then
    if [ -n "\${RESTART_COUNT_FILE:-}" ]; then
        n=0; [ -f "\$RESTART_COUNT_FILE" ] && n=\$(cat "\$RESTART_COUNT_FILE")
        echo \$((n + 1)) > "\$RESTART_COUNT_FILE"
    fi
    if [ "\${MOCK_DROP_GW_ON_RESTART:-0}" = "1" ] && [ -f "\${MOCK_ROUTES_FILE:-}" ]; then
        # Simulate pfSense interface_bring_down deleting the default route before WAN link up
        _tmp="\${MOCK_ROUTES_FILE}.tmp.\$\$"
        grep -v '^default[[:space:]]' "\$MOCK_ROUTES_FILE" > "\$_tmp" || true
        /bin/mv "\$_tmp" "\$MOCK_ROUTES_FILE"
    fi
    if [ -n "\${MOCK_RESTART_HOOK:-}" ]; then
        sh -c "\$MOCK_RESTART_HOOK"
    fi
    if [ "\${MOCK_FAIL_RESTARTALLWAN:-0}" = "1" ]; then
        echo "Simulated restartallwan failure" >&2
        exit 1
    fi
    exit 0
fi
"$PHP_REAL" -d "include_path=$INC_DIR" "$INC_DIR/pfSsh_runner.php" "\$@"
EOF

cat > "$MOCK_BIN/rc.reload_all" <<'EOF'
#!/bin/sh
if [ -n "${RELOAD_ALL_COUNT_FILE:-}" ]; then
    n=0; [ -f "$RELOAD_ALL_COUNT_FILE" ] && n=$(cat "$RELOAD_ALL_COUNT_FILE")
    echo $((n + 1)) > "$RELOAD_ALL_COUNT_FILE"
fi
if [ "${MOCK_FAIL_RELOAD_ALL:-0}" = "1" ]; then
    exit 1
fi
exit 0
EOF

cat > "$MOCK_BIN/pfctl" <<'EOF'
#!/bin/sh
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

chmod +x "$MOCK_BIN"/*
# The hash tools ContextOnly needs, by absolute path: pfSense keeps md5/md5sum/sha256 in /sbin, which the
# sandbox PATH ($MOCK_BIN:$T_SYS_PATH) never contains.
if ! t_hash_tools_install "$MOCK_BIN"; then
    report_case "0" "Подготовка песочницы (md5/sha256 в MOCK_BIN)" "FAIL" "hash_tools_install_failed"
    echo "SUMMARY: PASS=$PASS_COUNT FAIL=$FAIL_COUNT SKIP=$SKIP_COUNT"
    exit 1
fi
export PATH="$MOCK_BIN:$PATH"

file_md5() { "$REAL_MD5SUM" "$1" | awk '{print $1}'; }
xsel() { "$REAL_XMLSTARLET" sel -t -v "$1" "$2"; }
count_lines() { if [ -f "$1" ]; then wc -l < "$1" | awk '{print $1}'; else echo 0; fi; }
verify_pw() { printf '%s\n%s' "$2" "$1" | "$PHP_REAL" -r '$p = explode("\n", stream_get_contents(STDIN), 2); exit(password_verify($p[1], $p[0]) ? 0 : 1);'; }
admin_hash() { "$REAL_XMLSTARLET" sel -t -m "//user[name='admin']" -v "bcrypt-hash" -n "$1"; }
run_lock_free() { t_lock_try "$PFCTX_RUN_LOCK"; }

add_iface() {
    # Usage: add_iface <ifname> <mac> <flags> <descr> [<ip> <mask> [alias_ip alias_mask]]
    _ai_if="$1"; _ai_mac="$2"; _ai_fl="$3"; _ai_des="$4"
    _ai_ip="${5:-}"; _ai_mask="${6:-}"
    _ai_al_ip="${7:-}"; _ai_al_mask="${8:-}"
    printf '%s\n' "$_ai_if" >> "$MOCK_NET_DIR/if_order"
    {
        printf 'MAC=%s\n' "$_ai_mac"
        printf 'FLAGS=%s\n' "$_ai_fl"
        printf 'DESCR=%s\n' "$_ai_des"
        [ -n "$_ai_ip" ] && printf 'IP=%s|%s\n' "$_ai_ip" "$_ai_mask"
        [ -n "$_ai_al_ip" ] && printf 'IP=%s|%s\n' "$_ai_al_ip" "$_ai_al_mask"
    } > "$MOCK_NET_DIR/ifaces/$_ai_if"
}

iface_has_ip() {
    grep -Fq "IP=$2|" "$MOCK_NET_DIR/ifaces/$1" 2>/dev/null
}
iface_primary_ip() {
    sed -n 's/^IP=\([^|]*\)|.*/\1/p' "$MOCK_NET_DIR/ifaces/$1" 2>/dev/null | head -n 1
}
iface_descr() {
    sed -n 's/^DESCR=//p' "$MOCK_NET_DIR/ifaces/$1" 2>/dev/null | head -n 1
}
iface_flags() {
    sed -n 's/^FLAGS=//p' "$MOCK_NET_DIR/ifaces/$1" 2>/dev/null | head -n 1
}
cur_default_gw() {
    awk '/^default[[:space:]]/{print $2; exit}' "$MOCK_ROUTES_FILE" 2>/dev/null
}
cur_hostname() {
    cat "$MOCK_HOSTNAME_FILE" 2>/dev/null
}

build_xml() {
    h=$("$PHP_REAL" -r 'echo password_hash("initial_password", PASSWORD_BCRYPT);')
    sed "s|__BCRYPT_HASH__|$h|" "$FIXTURE_XML" | awk '/<\/pfsense>/{print "  <revision><time>1000</time><description>old</description><username>init</username></revision>"} {print}' > "$1"
}

reset_env() {
    for v in MOCK_FAIL_XML_VAL_FILE MOCK_EXT_EDIT_BEFORE_MV MOCK_MV_UNKNOWN MOCK_FAIL_MV \
             MOCK_FAIL_CACHE_RM MOCK_HOSTNAME_HOOK MOCK_FAIL_HOSTNAME MOCK_IFACE_WRITE_HOOK \
             MOCK_FAIL_IFACE_ALL MOCK_DETACH_ON_IFACE MOCK_FAIL_IFACE_IP MOCK_FAIL_ROLLBACK_IFACE \
             MOCK_ROUTE_HOOK MOCK_FAIL_ROUTE_DEL MOCK_FAIL_ROUTE_ADD MOCK_FAIL_ROLLBACK_ROUTE \
             MOCK_DROP_GW_ON_RESTART MOCK_RESTART_HOOK MOCK_FAIL_RESTARTALLWAN MOCK_FAIL_RELOAD_ALL \
             MOCK_FLOCK_CONFLICT_ONCE_DIR \
             PFCTX_EVENT_TYPE PFCTX_MAX_RERUNS PFCTX_RERUN_COUNT PFCTX_CLAIMED_EVENTS \
             PFCTX_LOCK_INHERITED _pfctx_rl_dir _pfctx_rl_pid PFCTX_NET_SNAPSHOT_DIR \
             PFCTX_NET_JOURNAL PFCTX_RECOVERY_STATE _PFCTX_COMMIT_BASELINE_HASH \
             XML_BASELINE_FILE XML_BASELINE_HASH XML_BASELINE_TRACKED; do
        unset "$v" 2>/dev/null || true
    done
}

setup_sandbox() {
    d="$TMPDIR_ROOT/$1"
    mkdir -p "$d/backup" "$d/tmp" "$d/mnt" "$d/modules" "$d/events" "$d/net/ifaces"
    reset_env
    xml_file="$d/config.xml"
    LOG="$d/ctx.log"
    PID="$d/net.pid"
    build_xml "$xml_file"
    : > "$LOG"
    : > "$d/firstboot"
    printf 'nameserver 1.1.1.1\nnameserver 8.8.8.8\n' > "$d/resolv.conf"
    : > "$d/net/if_order"
    printf 'old-host\n' > "$d/net/hostname"
    printf 'default\t10.0.0.1\twan\n' > "$d/net/routes"

    export TMPDIR="$d/tmp"
    export PFCTX_CONFIG_LOCK="$d/config.lock"
    export PFCTX_CONFIG_CACHE="$d/config.cache"
    export PFCTX_RUN_LOCK="$d/pfcontext.lock"
    export PFCTX_EVENT_DIR="$d/events"
    export PFCTX_LOCK_TIMEOUT=5
    export PFCTX_MODULES_DIR="$d/modules"
    export PFCTX_DNS_PENDING_FILE="$d/pfcontext.dns.pending"
    export MOCK_PFCTL_STATE_FILE="$d/pfctl.state"
    echo "Enabled" > "$MOCK_PFCTL_STATE_FILE"
    export MOCK_XML_FILE="$xml_file"
    export MOCK_NET_DIR="$d/net"
    export MOCK_HOSTNAME_FILE="$d/net/hostname"
    export MOCK_ROUTES_FILE="$d/net/routes"
    export MV_COUNT_FILE="$d/mv.cnt"
    export RESTART_COUNT_FILE="$d/restart.cnt"
    export RELOAD_ALL_COUNT_FILE="$d/reload_all.cnt"
    export IFACE_LOG="$d/iface.log"
    export ROUTE_LOG="$d/route.log"
    export HOSTNAME_LOG="$d/hostname.log"
    export PFCTL_LOG="$d/pfctl.log"
    export FORBIDDEN_OPS_LOG="$d/forbidden_ops.log"
    export ROUTE_DUP_LOG="$d/route_dup.log"
    echo 0 > "$MV_COUNT_FILE"; echo 0 > "$RESTART_COUNT_FILE"; echo 0 > "$RELOAD_ALL_COUNT_FILE"
    : > "$IFACE_LOG"; : > "$ROUTE_LOG"; : > "$HOSTNAME_LOG"; : > "$PFCTL_LOG"
    : > "$FORBIDDEN_OPS_LOG"; : > "$ROUTE_DUP_LOG"

    for m in "$SRC_DIR/etc/context.d/modules/"*.sh; do
        [ -f "$m" ] || continue
        mb=$(basename "$m")
        sed -e "s|/etc/context.d/modules/|$d/modules/|g" \
            -e "s|/var/run/pfctlcontext.pid|$d/pfctlcontext.pid|g" \
            -e "s|/var/run/pfcontext.dns.pending|$d/pfcontext.dns.pending|g" \
            -e "s|/etc/rc.reload_all|$MOCK_BIN/rc.reload_all|g" \
            -e "s|/etc/resolv.conf|$d/resolv.conf|g" \
            "$m" > "$d/modules/$mb"
    done
    [ -f "$SRC_DIR/etc/context.d/VERSION" ] && cp "$SRC_DIR/etc/context.d/VERSION" "$d/VERSION"

    sed -e "s|/cf/conf/config.xml|$d/config.xml|g" \
        -e "s|/cf/conf/backup/|$d/backup/|g" \
        -e "s|/var/log/context.log|$d/ctx.log|g" \
        -e "s|/etc/context.d/net.pid|$d/net.pid|g" \
        -e "s|/etc/context.d/firstboot|$d/firstboot|g" \
        -e "s|/etc/context.d/modules/|$d/modules/|g" \
        -e "s|/mnt/context|$d/mnt|g" \
        -e "s|/dev/cd0|$d/cd0|g" \
        -e "s|/etc/resolv.conf|$d/resolv.conf|g" \
        -e "s|^PATH=.*|PATH=$MOCK_BIN:$T_SYS_PATH|" \
        "$CONTEXT_ONLY" > "$d/ContextOnly"
    chmod +x "$d/ContextOnly"
}

run_sandbox() {
    sh "$d/ContextOnly"
}

seed_wan_lan_xml() {
    # Populate XML interfaces matching add_iface wan (re0) and lan (em0)
    "$REAL_XMLSTARLET" ed -L -d "//interfaces/*" \
        -s "//interfaces" -t elem -n wan -v "" \
        -s "//interfaces/wan" -t elem -n descr -v "WAN" \
        -s "//interfaces/wan" -t elem -n enable -v "" \
        -s "//interfaces/wan" -t elem -n ipaddr -v "${1}" \
        -s "//interfaces/wan" -t elem -n if -v "${2}" \
        -s "//interfaces/wan" -t elem -n spoofmac -v "${3}" \
        -s "//interfaces/wan" -t elem -n subnet -v "24" \
        -s "//interfaces" -t elem -n lan -v "" \
        -s "//interfaces/lan" -t elem -n descr -v "LAN" \
        -s "//interfaces/lan" -t elem -n enable -v "" \
        -s "//interfaces/lan" -t elem -n ipaddr -v "192.168.10.1" \
        -s "//interfaces/lan" -t elem -n if -v "em0" \
        -s "//interfaces/lan" -t elem -n spoofmac -v "02:00:00:00:00:22" \
        -s "//interfaces/lan" -t elem -n subnet -v "24" \
        "$xml_file"
}

# ---------------------------------------------------------------- 1
# Successful apply with MAC-based matching on heterogeneous drivers (re0/vmx0)
t01() {
    setup_sandbox t01
    add_iface re0 "02:00:00:00:00:11" UP "WAN" "10.0.0.10" "255.255.255.0"
    add_iface vmx0 "02:00:00:00:00:22" UP "LAN" "192.168.10.1" "255.255.255.0"
    echo "add" > "$PID"
    cat > "$d/mnt/context.sh" <<'EOF'
SET_HOSTNAME="gw-apply-01"
ETH0_MAC="02:00:00:00:00:11"
ETH0_IP="203.0.113.10"
ETH0_MASK="255.255.255.0"
ETH0_GATEWAY="203.0.113.1"
ETH0_TYPE="wan"
ETH0_DNS="9.9.9.9 1.0.0.1"
ETH1_MAC="02:00:00:00:00:22"
ETH1_IP="192.168.20.1"
ETH1_MASK="255.255.255.0"
ETH1_TYPE="lan"
EOF
    run_sandbox || return 1
    [ "$(iface_primary_ip re0)" = "203.0.113.10" ] \
        && [ "$(iface_primary_ip vmx0)" = "192.168.20.1" ] \
        && [ "$(cur_default_gw)" = "203.0.113.1" ] \
        && [ "$(cur_hostname)" = "gw-apply-01" ] \
        && grep -Fxq "nameserver 9.9.9.9" "$d/resolv.conf" \
        && [ "$(xsel '//interfaces/wan/if' "$xml_file")" = "re0" ] \
        && [ "$(xsel '//interfaces/lan/if' "$xml_file")" = "vmx0" ] \
        && [ ! -f "$PID" ] && [ "$(count_lines "$FORBIDDEN_OPS_LOG")" -eq 0 ]
}

# ---------------------------------------------------------------- 2
# Error before network mutations (bad XML or invalid WAN_GATEWAY) -> 0 network writes
t02() {
    setup_sandbox t02
    add_iface re0 "02:00:00:00:00:11" UP "WAN" "10.0.0.10" "255.255.255.0"
    add_iface em0 "02:00:00:00:00:22" UP "LAN" "192.168.10.1" "255.255.255.0"
    echo "add" > "$PID"
    cat > "$d/mnt/context.sh" <<'EOF'
SET_HOSTNAME="should-not-set"
ETH0_MAC="02:00:00:00:00:11"
ETH0_IP="198.51.100.10"
ETH0_MASK="255.255.255.0"
ETH0_TYPE="wan"
WAN_GATEWAY="999.999.1.1"
EOF
    rc=0; run_sandbox || rc=$?
    [ "$rc" -eq 1 ] && grep -q "Invalid WAN_GATEWAY '999.999.1.1' before network changes" "$LOG" \
        && [ "$(count_lines "$IFACE_LOG")" -eq 0 ] \
        && [ "$(count_lines "$ROUTE_LOG")" -eq 0 ] \
        && [ "$(count_lines "$HOSTNAME_LOG")" -eq 0 ] \
        && [ "$(iface_primary_ip re0)" = "10.0.0.10" ] \
        && [ "$(cur_default_gw)" = "10.0.0.1" ] \
        && [ "$(cur_hostname)" = "old-host" ] && [ -f "$PID" ] || return 1

    # Also test invalid XML before runtime start
    setup_sandbox t02b
    add_iface re0 "02:00:00:00:00:11" UP "WAN" "10.0.0.10" "255.255.255.0"
    printf '<broken>' > "$xml_file"
    cat > "$d/mnt/context.sh" <<'EOF'
SET_HOSTNAME="broken-xml-host"
ETH0_MAC="02:00:00:00:00:11"
ETH0_IP="198.51.100.10"
ETH0_MASK="255.255.255.0"
ETH0_TYPE="wan"
EOF
    rc=0; run_sandbox || rc=$?
    [ "$rc" -eq 1 ] && grep -q 'is not a valid pfSense XML' "$LOG" && [ "$(count_lines "$IFACE_LOG")" -eq 0 ] \
        && [ "$(cur_hostname)" = "old-host" ]
}

# ---------------------------------------------------------------- 3
# Failure after IP change -> previous static IP restored in actual NIC state
t03() {
    setup_sandbox t03
    add_iface re0 "02:00:00:00:00:11" UP "WAN" "10.0.0.10" "255.255.255.0"
    seed_wan_lan_xml "10.0.0.10" "re0" "02:00:00:00:00:11"
    echo "add" > "$PID"
    cat > "$d/mnt/context.sh" <<'EOF'
ETH0_MAC="02:00:00:00:00:11"
ETH0_IP="198.51.100.20"
ETH0_MASK="255.255.255.0"
ETH0_TYPE="wan"
EOF
    export MOCK_FAIL_MV=1
    rc=0; run_sandbox || rc=$?
    [ "$rc" -eq 1 ] && grep -q '^ifconfig re0 inet 198.51.100.20 netmask' "$IFACE_LOG" \
        && [ "$(iface_primary_ip re0)" = "10.0.0.10" ] \
        && ! iface_has_ip re0 "198.51.100.20" \
        && [ "$(cat "$RESTART_COUNT_FILE")" -eq 0 ] && [ -f "$PID" ]
}

# ---------------------------------------------------------------- 4
# Failure after default route change -> previous default route restored in routing table
t04() {
    setup_sandbox t04
    add_iface re0 "02:00:00:00:00:11" UP "WAN" "10.0.0.10" "255.255.255.0"
    seed_wan_lan_xml "10.0.0.10" "re0" "02:00:00:00:00:11"
    cat > "$d/mnt/context.sh" <<'EOF'
WAN_GATEWAY="10.0.0.254"
EOF
    export MOCK_FAIL_MV=1
    rc=0; run_sandbox || rc=$?
    [ "$rc" -eq 1 ] && grep -qx 'route add default 10.0.0.254' "$ROUTE_LOG" && [ "$(cur_default_gw)" = "10.0.0.1" ] \
        && [ "$(cat "$RESTART_COUNT_FILE")" -eq 0 ]
}

# ---------------------------------------------------------------- 5
# Failure after hostname change -> previous hostname restored via uname/hostname
t05() {
    setup_sandbox t05
    add_iface re0 "02:00:00:00:00:11" UP "WAN" "10.0.0.10" "255.255.255.0"
    seed_wan_lan_xml "10.0.0.10" "re0" "02:00:00:00:00:11"
    cat > "$d/mnt/context.sh" <<'EOF'
SET_HOSTNAME="new-host-05"
EOF
    export MOCK_FAIL_MV=1
    rc=0; run_sandbox || rc=$?
    [ "$rc" -eq 1 ] && grep -qx 'new-host-05' "$HOSTNAME_LOG" && [ "$(uname -n)" = "old-host" ] && [ "$(cur_hostname)" = "old-host" ]
}

# ---------------------------------------------------------------- 6
# Failure after resolv.conf change -> original resolv.conf bytes restored
t06() {
    setup_sandbox t06
    add_iface re0 "02:00:00:00:00:11" UP "WAN" "10.0.0.10" "255.255.255.0"
    seed_wan_lan_xml "10.0.0.10" "re0" "02:00:00:00:00:11"
    orig_res_md5=$(file_md5 "$d/resolv.conf")
    cat > "$d/mnt/context.sh" <<'EOF'
ETH0_DNS="208.67.220.220 4.2.2.1"
EOF
    export MOCK_FAIL_MV=1
    rc=0; run_sandbox || rc=$?
    [ "$rc" -eq 1 ] && grep -q 'Set DNS: 208.67.220.220 4.2.2.1' "$LOG" && [ "$(file_md5 "$d/resolv.conf")" = "$orig_res_md5" ]
}

# ---------------------------------------------------------------- 7
# Atomic XML save failure -> all 4 runtime dimensions restored, config.xml untouched
t07() {
    setup_sandbox t07
    add_iface re0 "02:00:00:00:00:11" UP "WAN" "10.0.0.10" "255.255.255.0"
    add_iface em0 "02:00:00:00:00:22" UP "LAN" "192.168.10.1" "255.255.255.0"
    seed_wan_lan_xml "10.0.0.10" "re0" "02:00:00:00:00:11"
    orig_xml_md5=$(file_md5 "$xml_file")
    orig_res_md5=$(file_md5 "$d/resolv.conf")
    echo "add" > "$PID"
    cat > "$d/mnt/context.sh" <<'EOF'
SET_HOSTNAME="full-rollback-07"
ETH0_MAC="02:00:00:00:00:11"
ETH0_IP="198.51.100.77"
ETH0_MASK="255.255.255.0"
ETH0_GATEWAY="198.51.100.1"
ETH0_TYPE="wan"
ETH0_DNS="9.9.9.9"
EOF
    export MOCK_FAIL_MV=1
    rc=0; run_sandbox || rc=$?
    [ "$rc" -eq 1 ] && grep -q '^ifconfig re0 inet 198.51.100.77 netmask' "$IFACE_LOG" \
        && grep -qx 'route add default 198.51.100.1' "$ROUTE_LOG" && grep -qx 'full-rollback-07' "$HOSTNAME_LOG" \
        && [ "$(file_md5 "$xml_file")" = "$orig_xml_md5" ] \
        && [ "$(iface_primary_ip re0)" = "10.0.0.10" ] \
        && [ "$(cur_default_gw)" = "10.0.0.1" ] \
        && [ "$(cur_hostname)" = "old-host" ] \
        && [ "$(file_md5 "$d/resolv.conf")" = "$orig_res_md5" ] \
        && [ -f "$PID" ]
}

# ---------------------------------------------------------------- 8
# Concurrent config.xml conflict -> apply the saved hostname; preserve the external IP.
t08() {
    setup_sandbox t08
    add_iface re0 "02:00:00:00:00:11" UP "WAN" "10.0.0.10" "255.255.255.0"
    seed_wan_lan_xml "10.0.0.10" "re0" "02:00:00:00:00:11"
    cat > "$d/mnt/context.sh" <<'EOF'
SET_HOSTNAME="conflict-host-08"
ETH0_MAC="02:00:00:00:00:11"
ETH0_IP="198.51.100.88"
ETH0_MASK="255.255.255.0"
ETH0_TYPE="wan"
EOF
    # External process changes config.xml AND also changes re0 IP independently during hostname step
    export MOCK_HOSTNAME_HOOK="if [ \"\$1\" = 'conflict-host-08' ]; then printf 'MAC=02:00:00:00:00:11\nFLAGS=UP\nDESCR=EXT\nIP=172.31.0.5|255.255.255.0\n' > '$d/net/ifaces/re0'; '$REAL_XMLSTARLET' ed -L -u '//system/domain' -v 'ext.concurrent.dom' '$xml_file'; cp '$xml_file' '$d/external.xml'; fi"
    rc=0; run_sandbox || rc=$?
    [ "$rc" -eq 1 ] && [ "$(cur_hostname)" = "$(xsel '//system/hostname' "$xml_file").ext.concurrent.dom" ] \
        && cmp -s "$xml_file" "$d/external.xml" \
        && [ "$(iface_primary_ip re0)" = "172.31.0.5" ] \
        && [ "$(iface_descr re0)" = "EXT" ] \
        && [ "$(cat "$RELOAD_ALL_COUNT_FILE")" -eq 0 ] \
        && [ "$(cat "$RESTART_COUNT_FILE")" -eq 0 ] \
        && grep -Fq 'Applied hostname from current config.xml' "$LOG" \
        && run_lock_free
}

# ---------------------------------------------------------------- 9
# Restore previous static IPv4, mask, descr; never clobber DHCP-managed interface
t09() {
    setup_sandbox t09
    add_iface re0 "02:00:00:00:00:11" UP "OLDWAN" "10.0.0.10" "255.255.255.0"
    add_iface em0 "02:00:00:00:00:22" UP "LAN" "192.168.10.1" "255.255.255.0"
    seed_wan_lan_xml "10.0.0.10" "re0" "02:00:00:00:00:11"
    echo "add" > "$PID"
    cat > "$d/mnt/context.sh" <<'EOF'
ETH0_MAC="02:00:00:00:00:11"
ETH0_IP="198.51.100.9"
ETH0_MASK="255.255.255.128"
ETH0_TYPE="wan"
EOF
    export MOCK_FAIL_MV=1
    rc=0; run_sandbox || rc=$?
    [ "$rc" -eq 1 ] && [ "$(iface_primary_ip re0)" = "10.0.0.10" ] \
        && grep -Fq "IP=10.0.0.10|255.255.255.0" "$d/net/ifaces/re0" \
        && [ "$(iface_descr re0)" = "OLDWAN" ] || return 1

    # Subcase: DHCP-configured interface in XML must not be overwritten with stale IP during rollback
    setup_sandbox t09b
    add_iface re0 "02:00:00:00:00:11" UP "WAN" "192.0.2.50" "255.255.255.0"
    add_iface em0 "02:00:00:00:00:22" UP "LAN" "192.168.10.1" "255.255.255.0"
    seed_wan_lan_xml "dhcp" "re0" "02:00:00:00:00:11"
    echo "add" > "$PID"
    cat > "$d/mnt/context.sh" <<'EOF'
ETH0_MAC="02:00:00:00:00:11"
ETH0_IP="198.51.100.9"
ETH0_MASK="255.255.255.0"
ETH0_TYPE="wan"
EOF
    export MOCK_FAIL_MV=1
    rc=0; run_sandbox || rc=$?
    [ "$rc" -eq 1 ] && grep -qi 'dhcp' "$LOG" \
        && [ "$(iface_primary_ip re0)" = "198.51.100.9" ] \
        && ! iface_has_ip re0 "192.0.2.50"
}

# ---------------------------------------------------------------- 10
# Restore previous default gateway (both existing static GW and previously empty GW)
t10() {
    # (a) Previous default gateway was 10.0.0.1
    setup_sandbox t10a
    add_iface re0 "02:00:00:00:00:11" UP "WAN" "10.0.0.10" "255.255.255.0"
    seed_wan_lan_xml "10.0.0.10" "re0" "02:00:00:00:00:11"
    cat > "$d/mnt/context.sh" <<'EOF'
WAN_GATEWAY="10.0.0.200"
EOF
    export MOCK_FAIL_MV=1
    rc=0; run_sandbox || rc=$?
    [ "$rc" -eq 1 ] && grep -qx 'route add default 10.0.0.200' "$ROUTE_LOG" && [ "$(cur_default_gw)" = "10.0.0.1" ] || return 1

    # (b) No default gateway existed before run -> newly added default gateway must be deleted on NOT_SAVED
    setup_sandbox t10b
    add_iface re0 "02:00:00:00:00:11" UP "WAN" "10.0.0.10" "255.255.255.0"
    seed_wan_lan_xml "10.0.0.10" "re0" "02:00:00:00:00:11"
    : > "$MOCK_ROUTES_FILE"
    cat > "$d/mnt/context.sh" <<'EOF'
WAN_GATEWAY="10.0.0.200"
EOF
    export MOCK_FAIL_MV=1
    rc=0; run_sandbox || rc=$?
    [ "$rc" -eq 1 ] && grep -qx 'route add default 10.0.0.200' "$ROUTE_LOG" && [ -z "$(cur_default_gw)" ]
}

# ---------------------------------------------------------------- 11
# Preserve additional (alias/VIP) IP addresses on apply AND on rollback (no `ifconfig delete`)
t11() {
    setup_sandbox t11
    add_iface re0 "02:00:00:00:00:11" UP "WAN" "10.0.0.10" "255.255.255.0" "10.0.0.99" "255.255.255.255"
    seed_wan_lan_xml "10.0.0.10" "re0" "02:00:00:00:00:11"
    echo "add" > "$PID"
    cat > "$d/mnt/context.sh" <<'EOF'
ETH0_MAC="02:00:00:00:00:11"
ETH0_IP="198.51.100.11"
ETH0_MASK="255.255.255.0"
ETH0_TYPE="wan"
EOF
    export MOCK_FAIL_MV=1
    rc=0; run_sandbox || rc=$?
    [ "$rc" -eq 1 ] && iface_has_ip re0 "10.0.0.10" \
        && ! iface_has_ip re0 "198.51.100.11" \
        && iface_has_ip re0 "10.0.0.99" \
        && [ "$(count_lines "$FORBIDDEN_OPS_LOG")" -eq 0 ] || return 1

    # Also verify retry after FreeBSD tail-ordered alias rollback never clobbers VIP 10.0.0.99
    unset MOCK_FAIL_MV
    run_sandbox || return 1
    iface_has_ip re0 "198.51.100.11" && iface_has_ip re0 "10.0.0.99" \
        && ! iface_has_ip re0 "10.0.0.10" \
        && [ "$(count_lines "$FORBIDDEN_OPS_LOG")" -eq 0 ]
}

# ---------------------------------------------------------------- 12
# Preserve independent non-default routes on apply AND rollback (never `route flush`)
t12() {
    setup_sandbox t12
    add_iface re0 "02:00:00:00:00:11" UP "WAN" "10.0.0.10" "255.255.255.0"
    seed_wan_lan_xml "10.0.0.10" "re0" "02:00:00:00:00:11"
    printf 'default\t10.0.0.1\twan\n172.16.0.0/16\t192.168.1.254\tem0\n' > "$MOCK_ROUTES_FILE"
    cat > "$d/mnt/context.sh" <<'EOF'
WAN_GATEWAY="10.0.0.222"
EOF
    export MOCK_FAIL_MV=1
    rc=0; run_sandbox || rc=$?
    [ "$rc" -eq 1 ] && grep -qx 'route add default 10.0.0.222' "$ROUTE_LOG" && [ "$(cur_default_gw)" = "10.0.0.1" ] \
        && grep -q '172\.16\.0\.0/16.*192\.168\.1\.254' "$MOCK_ROUTES_FILE" \
        && [ "$(count_lines "$FORBIDDEN_OPS_LOG")" -eq 0 ]
}

# ---------------------------------------------------------------- 13
# Preserve LAN IP, UP state, and assignment when WAN configuration fails
t13() {
    setup_sandbox t13
    add_iface re0 "02:00:00:00:00:11" UP "WAN" "10.0.0.10" "255.255.255.0"
    add_iface em1 "02:00:00:00:00:22" UP "LAN" "192.168.10.1" "255.255.255.0"
    echo "add" > "$PID"
    cat > "$d/mnt/context.sh" <<'EOF'
ETH0_MAC="02:00:00:00:00:11"
ETH0_IP="198.51.100.13"
ETH0_MASK="255.255.255.0"
ETH0_TYPE="wan"
ETH1_MAC="02:00:00:00:00:22"
ETH1_IP="192.168.99.1"
ETH1_MASK="255.255.255.0"
ETH1_TYPE="lan"
EOF
    export MOCK_FAIL_IFACE_IP="198.51.100.13"
    rc=0; run_sandbox || rc=$?
    [ "$rc" -eq 1 ] && grep -q '^ifconfig re0 inet 198.51.100.13 netmask' "$IFACE_LOG" \
        && [ "$(iface_primary_ip em1)" = "192.168.10.1" ] \
        && [ "$(iface_flags em1)" = "UP" ] \
        && [ "$(iface_descr em1)" = "LAN" ] \
        && [ "$(count_lines "$FORBIDDEN_OPS_LOG")" -eq 0 ] \
        && [ "$(cat "$RESTART_COUNT_FILE")" -eq 0 ]
}

# ---------------------------------------------------------------- 14
# Failure during recovery itself -> explicit failure diagnostic, never reports success
t14() {
    setup_sandbox t14
    add_iface re0 "02:00:00:00:00:11" UP "WAN" "10.0.0.10" "255.255.255.0"
    seed_wan_lan_xml "10.0.0.10" "re0" "02:00:00:00:00:11"
    echo "add" > "$PID"
    cat > "$d/mnt/context.sh" <<'EOF'
ETH0_MAC="02:00:00:00:00:11"
ETH0_IP="198.51.100.14"
ETH0_MASK="255.255.255.0"
ETH0_TYPE="wan"
EOF
    export MOCK_FAIL_MV=1
    export MOCK_FAIL_ROLLBACK_IFACE="re0:10.0.0.10"
    rc=0; run_sandbox || rc=$?
    [ "$rc" -eq 1 ] && grep -Eq 'RECOVERY_FAILED|recovery failed' "$LOG" \
        && ! grep -q 'RECOVERY_OK' "$LOG" && [ -f "$PID" ]
}

# ---------------------------------------------------------------- 15
# Partial recovery: hostname rolls back OK, route rollback fails -> PARTIAL error reported
t15() {
    setup_sandbox t15
    add_iface re0 "02:00:00:00:00:11" UP "WAN" "10.0.0.10" "255.255.255.0"
    seed_wan_lan_xml "10.0.0.10" "re0" "02:00:00:00:00:11"
    echo "add" > "$PID"
    cat > "$d/mnt/context.sh" <<'EOF'
SET_HOSTNAME="partial-host-15"
ETH0_MAC="02:00:00:00:00:11"
ETH0_IP="10.0.0.10"
ETH0_MASK="255.255.255.0"
ETH0_TYPE="wan"
WAN_GATEWAY="10.0.0.250"
EOF
    export MOCK_FAIL_MV=1
    export MOCK_FAIL_ROLLBACK_ROUTE="10.0.0.1"
    rc=0; run_sandbox || rc=$?
    [ "$rc" -eq 1 ] && [ "$(cur_hostname)" = "old-host" ] \
        && grep -Eq 'RECOVERY_PARTIAL|PARTIAL' "$LOG" \
        && ! grep -q 'RECOVERY_OK' "$LOG" && [ -f "$PID" ]
}

# ---------------------------------------------------------------- 16
# XML_COMMIT_STATE=UNKNOWN -> no rollback, no service reload, diagnostics & net.pid kept, exit 1
t16() {
    setup_sandbox t16
    add_iface re0 "02:00:00:00:00:11" UP "WAN" "10.0.0.10" "255.255.255.0"
    seed_wan_lan_xml "10.0.0.10" "re0" "02:00:00:00:00:11"
    echo "add" > "$PID"
    cat > "$d/mnt/context.sh" <<'EOF'
SET_HOSTNAME="unknown-host-16"
ETH0_MAC="02:00:00:00:00:11"
ETH0_IP="198.51.100.16"
ETH0_MASK="255.255.255.0"
ETH0_TYPE="wan"
EOF
    export MOCK_MV_UNKNOWN=1
    rc=0; run_sandbox || rc=$?
    # Hostname & IP stay at new runtime values (NOT rolled back to old when XML state is UNKNOWN), 0 restarts!
    [ "$rc" -eq 1 ] && [ "$(cur_hostname)" = "unknown-host-16" ] \
        && [ "$(iface_primary_ip re0)" = "198.51.100.16" ] \
        && [ "$(cat "$RESTART_COUNT_FILE")" -eq 0 ] \
        && grep -q 'STATE=UNKNOWN' "$LOG" && grep -q 'SKIPPED_UNKNOWN' "$LOG" && [ -f "$PID" ]
}

# ---------------------------------------------------------------- 17
# XML_COMMIT_STATE=SAVED_UNVERIFIED -> inspects config.xml, refuses automatic old-network rollback, exit 1
t17() {
    setup_sandbox t17
    add_iface re0 "02:00:00:00:00:11" UP "WAN" "10.0.0.10" "255.255.255.0"
    seed_wan_lan_xml "10.0.0.10" "re0" "02:00:00:00:00:11"
    echo "add" > "$PID"
    : > "$PFCTX_CONFIG_CACHE"
    cat > "$d/mnt/context.sh" <<'EOF'
SET_HOSTNAME="unverified-host-17"
ETH0_MAC="02:00:00:00:00:11"
ETH0_IP="198.51.100.17"
ETH0_MASK="255.255.255.0"
ETH0_TYPE="wan"
EOF
    export MOCK_FAIL_CACHE_RM=1
    rc=0; run_sandbox || rc=$?
    [ "$rc" -eq 1 ] && [ "$(cur_hostname)" = "unverified-host-17" ] \
        && [ "$(iface_primary_ip re0)" = "198.51.100.17" ] \
        && [ "$(cat "$RESTART_COUNT_FILE")" -eq 0 ] \
        && grep -q 'SKIPPED_SAVED_UNVERIFIED' "$LOG" && [ -f "$PID" ]
}

# ---------------------------------------------------------------- 18
# restartallwan failure after XML_COMMIT_STATE=SAVED -> no rollback to old network, exit 1, net.pid kept
t18() {
    setup_sandbox t18
    add_iface re0 "02:00:00:00:00:11" UP "WAN" "10.0.0.10" "255.255.255.0"
    seed_wan_lan_xml "10.0.0.10" "re0" "02:00:00:00:00:11"
    echo "add" > "$PID"
    cat > "$d/mnt/context.sh" <<'EOF'
SET_HOSTNAME="saved-reload-fail-18"
ETH0_MAC="02:00:00:00:00:11"
ETH0_IP="198.51.100.18"
ETH0_MASK="255.255.255.0"
ETH0_GATEWAY="198.51.100.1"
ETH0_TYPE="wan"
RC_RELOAD_IFACE="YES"
EOF
    export MOCK_FAIL_RESTARTALLWAN=1
    rc=0; run_sandbox || rc=$?
    [ "$rc" -eq 1 ] && [ "$(xsel '//system/hostname' "$xml_file")" = "saved-reload-fail-18" ] \
        && [ "$(iface_primary_ip re0)" = "198.51.100.18" ] \
        && [ "$(cur_hostname)" = "saved-reload-fail-18" ] \
        && grep -qi 'restartallwan failed' "$LOG" && [ -f "$PID" ]
}

# ---------------------------------------------------------------- 19
# Default gateway disappears during restartallwan (real context.tar scenario) -> reconciled from saved XML
t19() {
    # (a) Static WAN gateway dropped by interface_bring_down during restartallwan -> reconciled once cleanly
    setup_sandbox t19a
    add_iface vtnet0 "02:00:00:00:4f:83" UP "WAN" "198.18.79.131" "255.255.255.0"
    add_iface vtnet1 "02:00:00:00:c9:0f" UP "LAN" "10.201.0.15" "255.255.255.0"
    : > "$MOCK_ROUTES_FILE"
    echo "add" > "$PID"
    cat > "$d/mnt/context.sh" <<'EOF'
ETH0_MAC="02:00:00:00:4f:83"
ETH0_IP="198.18.79.131"
ETH0_MASK="255.255.255.0"
ETH0_GATEWAY="198.18.79.1"
ETH0_TYPE="wan"
ETH1_MAC="02:00:00:00:c9:0f"
ETH1_IP="10.201.0.15"
ETH1_MASK="255.255.255.0"
ETH1_TYPE="lan"
EOF
    export MOCK_DROP_GW_ON_RESTART=1
    run_sandbox || return 1
    [ "$(cur_default_gw)" = "198.18.79.1" ] \
        && [ "$(count_lines "$ROUTE_DUP_LOG")" -eq 0 ] \
        && grep -qi 'reconcil' "$LOG" && [ ! -f "$PID" ] || return 1

    # (b) DHCP WAN gateway in config.xml must NEVER be touched by static reconciliation
    setup_sandbox t19b
    add_iface vtnet0 "02:00:00:00:4f:83" UP "WAN" "198.18.79.131" "255.255.255.0"
    seed_wan_lan_xml "dhcp" "vtnet0" "02:00:00:00:4f:83"
    "$REAL_XMLSTARLET" ed -L -s "//pfsense" -t elem -n gateways -v "" \
        -s "//gateways" -t elem -n gateway_item -v "" \
        -s "//gateways/gateway_item[1]" -t elem -n interface -v "wan" \
        -s "//gateways/gateway_item[1]" -t elem -n gateway -v "dynamic" \
        -s "//gateways/gateway_item[1]" -t elem -n name -v "WANGW" \
        -s "//gateways" -t elem -n defaultgw4 -v "WANGW" "$xml_file"
    : > "$MOCK_ROUTES_FILE"
    cat > "$d/mnt/context.sh" <<'EOF'
RC_RELOAD_IFACE="YES"
EOF
    run_sandbox || return 1
    [ "$(count_lines "$ROUTE_LOG")" -eq 0 ]
}

# ---------------------------------------------------------------- 20
# Re-applying identical context with matching live state -> zero redundant OS mutations
t20() {
    setup_sandbox t20
    add_iface re0 "02:00:00:00:00:11" UP "WAN" "10.0.0.10" "255.255.255.0"
    add_iface em0 "02:00:00:00:00:22" UP "LAN" "192.168.10.1" "255.255.255.0"
    echo "add" > "$PID"
    cat > "$d/mnt/context.sh" <<'EOF'
SET_HOSTNAME="idemp-host-20"
ETH0_MAC="02:00:00:00:00:11"
ETH0_IP="203.0.113.20"
ETH0_MASK="255.255.255.0"
ETH0_GATEWAY="203.0.113.1"
ETH0_TYPE="wan"
ETH0_DNS="8.8.8.8 1.1.1.1"
ETH1_MAC="02:00:00:00:00:22"
ETH1_IP="192.168.10.1"
ETH1_MASK="255.255.255.0"
ETH1_TYPE="lan"
EOF
    run_sandbox || return 1
    : > "$IFACE_LOG"; : > "$ROUTE_LOG"; : > "$HOSTNAME_LOG"
    echo 0 > "$MV_COUNT_FILE"; echo 0 > "$RESTART_COUNT_FILE"
    res_md5=$(file_md5 "$d/resolv.conf")
    run_sandbox || return 1
    [ "$(count_lines "$IFACE_LOG")" -eq 0 ] \
        && [ "$(count_lines "$ROUTE_LOG")" -eq 0 ] \
        && [ "$(count_lines "$HOSTNAME_LOG")" -eq 0 ] \
        && [ "$(file_md5 "$d/resolv.conf")" = "$res_md5" ] \
        && [ "$(cat "$MV_COUNT_FILE")" -eq 0 ] \
        && [ "$(cat "$RESTART_COUNT_FILE")" -eq 0 ]
}

# ---------------------------------------------------------------- 21
# NIC detached during contextualization -> clear error, no fabrication, LAN intact
t21() {
    setup_sandbox t21
    add_iface re0 "02:00:00:00:00:11" UP "WAN" "10.0.0.10" "255.255.255.0"
    add_iface em0 "02:00:00:00:00:22" UP "LAN" "192.168.10.1" "255.255.255.0"
    echo "add" > "$PID"
    cat > "$d/mnt/context.sh" <<'EOF'
ETH0_MAC="02:00:00:00:00:22"
ETH0_IP="192.168.10.1"
ETH0_MASK="255.255.255.0"
ETH0_TYPE="lan"
ETH1_MAC="02:00:00:00:00:11"
ETH1_IP="198.51.100.21"
ETH1_MASK="255.255.255.0"
ETH1_TYPE="wan"
EOF
    export MOCK_DETACH_ON_IFACE="re0"
    rc=0; run_sandbox || rc=$?
    [ "$rc" -eq 1 ] && [ ! -f "$d/net/ifaces/re0" ] \
        && [ "$(iface_primary_ip em0)" = "192.168.10.1" ] \
        && grep -qiE 'detach|does not exist' "$LOG" \
        && [ "$(cat "$MV_COUNT_FILE")" -eq 0 ] && [ -f "$PID" ]
}

# ---------------------------------------------------------------- 22
# New devd event arrives during recovery -> queued with 75, next run picks it up cleanly
t22() {
    setup_sandbox t22
    add_iface re0 "02:00:00:00:00:11" UP "WAN" "10.0.0.10" "255.255.255.0"
    seed_wan_lan_xml "10.0.0.10" "re0" "02:00:00:00:00:11"
    echo "add" > "$PID"
    cat > "$d/mnt/context.sh" <<'EOF'
SET_HOSTNAME="fail-during-22"
EOF
    export MOCK_FAIL_MV=1
    # Hold A inside rollback (second call to hostname) while B arrives
    export MOCK_HOSTNAME_HOOK="if [ \"\${1:-}\" = 'old-host' ] && mkdir '$d/rb_once' 2>/dev/null; then : > '$d/rb_held'; while [ ! -e '$d/rb_go' ]; do sleep 0.05; done; fi"
    ( sh "$d/ContextOnly"; echo $? > "$d/a.rc" ) &
    pa=$!
    wait_for_file "$d/rb_held" || { : > "$d/rb_go"; wait "$pa" 2>/dev/null; return 1; }
    printf 'SET_HOSTNAME="recovered-by-rerun-22"\n' > "$d/mnt/context.sh"
    ( PFCTX_EVENT_TYPE=ifattach sh "$d/ContextOnly"; echo $? > "$d/b.rc" ) &
    pb=$!
    wait_for_pid_exit "$pb" || true
    : > "$d/rb_go"
    wait "$pa" 2>/dev/null || true; wait "$pb" 2>/dev/null || true
    ev_cnt=$(find "$PFCTX_EVENT_DIR" -maxdepth 1 -name 'ev.*' | wc -l | awk '{print $1}')
    [ "$(cat "$d/b.rc" 2>/dev/null || echo 1)" -eq 75 ] \
        && [ "$(cat "$d/a.rc" 2>/dev/null || echo 1)" -eq 1 ] \
        && [ "$ev_cnt" -ge 1 ] && [ -f "$PID" ] || return 1

    # Now fault clears -> next ContextOnly run converges and cleans queue
    unset MOCK_FAIL_MV MOCK_HOSTNAME_HOOK
    run_sandbox || return 1
    [ "$(cur_hostname)" = "recovered-by-rerun-22" ] \
        && [ "$(xsel '//system/hostname' "$xml_file")" = "recovered-by-rerun-22" ] \
        && [ ! -f "$PID" ] && run_lock_free
}

# ---------------------------------------------------------------- 23
# Retry after partial/NOT_SAVED failure restores convergence cleanly
t23() {
    setup_sandbox t23
    add_iface re0 "02:00:00:00:00:11" UP "WAN" "10.0.0.10" "255.255.255.0"
    seed_wan_lan_xml "10.0.0.10" "re0" "02:00:00:00:00:11"
    echo "add" > "$PID"
    cat > "$d/mnt/context.sh" <<'EOF'
SET_HOSTNAME="converge-23"
ETH0_MAC="02:00:00:00:00:11"
ETH0_IP="198.51.100.23"
ETH0_MASK="255.255.255.0"
ETH0_GATEWAY="198.51.100.1"
ETH0_TYPE="wan"
EOF
    export MOCK_FAIL_MV=1
    rc=0; run_sandbox || rc=$?
    [ "$rc" -eq 1 ] && [ "$(iface_primary_ip re0)" = "10.0.0.10" ] && [ -f "$PID" ] || return 1
    unset MOCK_FAIL_MV
    run_sandbox || return 1
    [ "$(iface_primary_ip re0)" = "198.51.100.23" ] \
        && [ "$(cur_default_gw)" = "198.51.100.1" ] \
        && [ "$(cur_hostname)" = "converge-23" ] \
        && [ "$(xsel '//interfaces/wan/ipaddr' "$xml_file")" = "198.51.100.23" ] \
        && [ ! -f "$PID" ]
}

# ---------------------------------------------------------------- 24
# New password saved via ChangePassTool stays valid when network rollback runs
t24() {
    setup_sandbox t24
    add_iface re0 "02:00:00:00:00:11" UP "WAN" "10.0.0.10" "255.255.255.0"
    seed_wan_lan_xml "10.0.0.10" "re0" "02:00:00:00:00:11"
    echo "add" > "$PID"
    cat > "$d/mnt/context.sh" <<'EOF'
PASSWORD="NewStrong!Pass24"
SET_HOSTNAME="net-fail-pw-kept"
ETH0_MAC="02:00:00:00:00:11"
ETH0_IP="198.51.100.24"
ETH0_MASK="255.255.255.0"
ETH0_TYPE="wan"
EOF
    export MOCK_FAIL_MV=1
    rc=0; run_sandbox || rc=$?
    h=$(admin_hash "$xml_file")
    [ "$rc" -eq 1 ] && [ "$(iface_primary_ip re0)" = "10.0.0.10" ] \
        && [ "$(cur_hostname)" = "old-host" ] \
        && verify_pw "NewStrong!Pass24" "$h"
}

# ---------------------------------------------------------------- 25
# PF must NEVER be disabled or touched during network failure/recovery
t25() {
    setup_sandbox t25
    add_iface re0 "02:00:00:00:00:11" UP "WAN" "10.0.0.10" "255.255.255.0"
    seed_wan_lan_xml "10.0.0.10" "re0" "02:00:00:00:00:11"
    cat > "$d/mnt/context.sh" <<'EOF'
PFCTL="YES"
ETH0_MAC="02:00:00:00:00:11"
ETH0_IP="198.51.100.25"
ETH0_MASK="255.255.255.0"
ETH0_TYPE="wan"
EOF
    export MOCK_FAIL_MV=1
    rc=0; run_sandbox || rc=$?
    [ "$rc" -eq 1 ] && grep -q '^ifconfig re0 inet 198.51.100.25 netmask' "$IFACE_LOG" && ! grep -q -- '-d' "$PFCTL_LOG" && ! grep -q -- '-e' "$PFCTL_LOG"
}

# ---------------------------------------------------------------- 26 (Section 2 event queue audit)
# Reaching PFCTX_MAX_RERUNS must NOT silently delete unconsumed ev.* files
t26() {
    setup_sandbox t26
    add_iface re0 "02:00:00:00:00:11" UP "WAN" "10.0.0.10" "255.255.255.0"
    cat > "$d/mnt/context.sh" <<'EOF'
SET_HOSTNAME="max-rerun-preserve"
EOF
    export PFCTX_MAX_RERUNS=1
    export MOCK_HOSTNAME_HOOK="n=0; [ -f '$d/hn.cnt' ] && n=\$(cat '$d/hn.cnt'); n=\$((n+1)); echo \$n > '$d/hn.cnt'; printf 'SET_HOSTNAME=\"max-rerun-%s\"\n' \"\$n\" > '$d/mnt/context.sh'; printf 'type=late\npid=777\n' > '$PFCTX_EVENT_DIR/ev.test.'\$n"
    run_sandbox || return 1
    ev_left=$(find "$PFCTX_EVENT_DIR" -maxdepth 1 -name 'ev.*' | wc -l | awk '{print $1}')
    [ "$(cat "$d/hn.cnt")" -eq 2 ] && [ "$ev_left" -ge 1 ]
}

# ---------------------------------------------------------------- 27 (Section 2 event queue audit)
# Crash (SIGKILL) after claiming events before rerun exec finishes preserves inflight.* for next run
t27() {
    setup_sandbox t27
    add_iface re0 "02:00:00:00:00:11" UP "WAN" "10.0.0.10" "255.255.255.0"
    printf 'type=ifattach\npid=888\n' > "$PFCTX_EVENT_DIR/inflight.99999.ev.888"
    cat > "$d/mnt/context.sh" <<'EOF'
SET_HOSTNAME="recovered-inflight-27"
EOF
    run_sandbox || return 1
    rem=$(find "$PFCTX_EVENT_DIR" -maxdepth 1 \( -name 'ev.*' -o -name 'inflight.*' \) | wc -l | awk '{print $1}')
    [ "$(cur_hostname)" = "recovered-inflight-27" ] && [ "$rem" -eq 0 ]
}

# ---------------------------------------------------------------- 28 (Section 2 event queue audit)
# Self-enqueued event cleaned up if lock conflict re-check succeeds (no spurious self-rerun)
t28() {
    setup_sandbox t28
    add_iface re0 "02:00:00:00:00:11" UP "WAN" "10.0.0.10" "255.255.255.0"
    cat > "$d/mnt/context.sh" <<'EOF'
SET_HOSTNAME="no-spurious-rerun-28"
EOF
    export MOCK_FLOCK_CONFLICT_ONCE_DIR="$d/flock_first_done"
    run_sandbox || return 1
    rem=$(find "$PFCTX_EVENT_DIR" -maxdepth 1 \( -name 'ev.*' -o -name 'inflight.*' \) | wc -l | awk '{print $1}')
    [ "$(cur_hostname)" = "no-spurious-rerun-28" ] && [ "$rem" -eq 0 ] \
        && grep -q 'Acquired run lock.*after conflict re-check' "$LOG" \
        && ! grep -q 'Re-running ContextOnly' "$LOG"
}

# ---------------------------------------------------------------- 29
# D-07 RED/GREEN: restartallwan failure persists PFCTX_APPLY_PENDING_FILE; next UNCHANGED run retries
# restartallwan and clears marker; stale config.cache older than config.xml is removed before reload
t29() {
    setup_sandbox t29
    add_iface vtnet0 "02:00:00:00:00:11" UP "WAN" "10.0.0.10" "255.255.255.0"
    cat > "$d/mnt/context.sh" <<'EOF'
ETH0_MAC="02:00:00:00:00:11"
ETH0_IP="10.0.0.29"
ETH0_MASK="255.255.255.0"
ETH0_TYPE="wan"
EOF
    export PFCTX_APPLY_PENDING_FILE="$d/apply.pending"
    export MOCK_FAIL_RESTARTALLWAN=1
    rc=0; run_sandbox || rc=$?
    unset MOCK_FAIL_RESTARTALLWAN
    [ "$rc" -eq 1 ] && [ -f "$PFCTX_APPLY_PENDING_FILE" ] || return 1

    # Simulate stale config.cache older than config.xml (CE 2.8.1 window)
    printf 'stale-cache\n' > "$PFCTX_CONFIG_CACHE"
    touch -t 202001010000 "$PFCTX_CONFIG_CACHE"

    # Next run sees XML UNCHANGED + runtime IP already 10.0.0.29, yet MUST complete pending restartallwan
    mv_before=$(cat "$MV_COUNT_FILE")
    rst_before=$(cat "$RESTART_COUNT_FILE")
    run_sandbox || return 1
    [ "$(cat "$MV_COUNT_FILE")" -eq "$mv_before" ] \
        && [ "$(cat "$RESTART_COUNT_FILE")" -eq $((rst_before + 1)) ] \
        && [ ! -e "$PFCTX_APPLY_PENDING_FILE" ] \
        && [ ! -e "$PFCTX_CONFIG_CACHE" ]
}

# ---------------------------------------------------------------- 30
# D-08 RED/GREEN: (a) failed resolv.conf snapshot aborts fail-closed before OS/XML mutations;
# (b) SIGTERM before config.xml commit rolls back uncommitted runtime changes
t30() {
    # (a) Unreadable resolv.conf fails pfctx_net_snapshot_init (never fabricates empty resolv.orig)
    setup_sandbox t30a
    printf 'nameserver 8.8.8.8\n' > "$d/resolv.conf"
    # Wrap cp to fail specifically on resolv.conf (root-safe)
    mkdir -p "$d/fail_cp"
    cat > "$d/fail_cp/cp" <<EOF
#!/bin/sh
for _a in "\$@"; do
    case "\$_a" in
        *resolv.conf) exit 1 ;;
    esac
done
exec /bin/cp "\$@"
EOF
    chmod +x "$d/fail_cp/cp"
    cat > "$d/mnt/context.sh" <<'EOF'
SET_HOSTNAME="should-not-apply-30a"
EOF
    sed "s|^PATH=|PATH=$d/fail_cp:|" "$d/ContextOnly" > "$d/ContextOnly.failcp"
    chmod +x "$d/ContextOnly.failcp"
    rc=0; sh "$d/ContextOnly.failcp" || rc=$?
    [ "$rc" -eq 1 ] \
        && [ "$(count_lines "$HOSTNAME_LOG")" -eq 0 ] \
        && [ "$(cat "$MV_COUNT_FILE")" -eq 0 ] \
        && [ "$(cat "$d/resolv.conf")" = "nameserver 8.8.8.8" ] || return 1

    # (b) SIGTERM after IFACE runtime mutation and before config.xml commit rolls back IFACE IP cleanly
    setup_sandbox t30b
    add_iface vtnet0 "02:00:00:00:00:11" UP "WAN" "10.0.0.10" "255.255.255.0"
    cat > "$d/mnt/context.sh" <<'EOF'
ETH0_MAC="02:00:00:00:00:11"
ETH0_IP="10.0.0.30"
ETH0_MASK="255.255.255.0"
ETH0_TYPE="wan"
SET_HOSTNAME="midrun-host-30b"
EOF
    export MOCK_HOSTNAME_HOOK="if [ ! -e '$d/term_ready' ]; then : > '$d/term_ready'; _bi=0; while [ ! -e '$d/term_go' ] && [ \"\$_bi\" -lt 100 ]; do sleep 0.05; _bi=\$((\$_bi + 1)); done; fi"
    sh "$d/ContextOnly" &
    ctx_pid=$!
    wait_for_file "$d/term_ready" || { kill -KILL "$ctx_pid" 2>/dev/null || true; return 1; }
    # At this moment IFACE 10.0.0.30 is already applied and recorded in PFCTX_NET_JOURNAL; send SIGTERM
    kill -TERM "$ctx_pid" 2>/dev/null || true
    : > "$d/term_go"
    rc=0; wait "$ctx_pid" || rc=$?
    unset MOCK_HOSTNAME_HOOK
    [ "$rc" -ne 0 ] \
        && iface_has_ip vtnet0 "10.0.0.10" \
        && ! iface_has_ip vtnet0 "10.0.0.30" \
        && [ "$(cur_hostname)" = "old-host" ] \
        && [ "$(cat "$MV_COUNT_FILE")" -eq 0 ]
}

# A signal while waiting for the config lock must use the same network rollback
# as the parent. A signal after rename must never undo the now-saved network.
t31() {
    setup_sandbox t31a
    add_iface vtnet0 "02:00:00:00:00:11" UP "WAN" "10.0.0.10" "255.255.255.0"
    cat > "$d/mnt/context.sh" <<'EOF'
ETH0_MAC="02:00:00:00:00:11"
ETH0_IP="10.0.0.31"
ETH0_MASK="255.255.255.0"
ETH0_TYPE="wan"
EOF
    t_lock_hold "$PFCTX_CONFIG_LOCK" sh -c ': > "$1"; while [ ! -e "$2" ]; do sleep 0.05; done' sh "$d/lock_ready" "$d/lock_go" &
    holder=$!
    wait_for_file "$d/lock_ready" || { : > "$d/lock_go"; wait "$holder"; return 1; }
    export MOCK_CONFIG_LOCK_READY="$d/config_lock_waiting"
    sh "$d/ContextOnly" &
    ctx_pid=$!
    wait_for_file "$d/config_lock_waiting" || { : > "$d/lock_go"; kill "$ctx_pid" 2>/dev/null || true; wait "$ctx_pid" 2>/dev/null || true; wait "$holder"; return 1; }
    kill -TERM "$ctx_pid"
    : > "$d/lock_go"
    wait "$holder"
    rc=0; wait "$ctx_pid" || rc=$?
    unset MOCK_CONFIG_LOCK_READY
    [ "$rc" -ne 0 ] && iface_has_ip vtnet0 "10.0.0.10" \
        && ! iface_has_ip vtnet0 "10.0.0.31" && [ "$(cat "$MV_COUNT_FILE")" -eq 0 ] || return 1

    setup_sandbox t31b
    add_iface vtnet0 "02:00:00:00:00:11" UP "WAN" "10.0.0.10" "255.255.255.0"
    cat > "$d/mnt/context.sh" <<'EOF'
ETH0_MAC="02:00:00:00:00:11"
ETH0_IP="10.0.0.32"
ETH0_MASK="255.255.255.0"
ETH0_TYPE="wan"
EOF
    export MOCK_MV_AFTER_HOOK=": > '$d/moved'; while [ ! -e '$d/move_go' ]; do sleep 0.05; done"
    sh "$d/ContextOnly" &
    ctx_pid=$!
    wait_for_file "$d/moved" || { : > "$d/move_go"; kill "$ctx_pid" 2>/dev/null || true; wait "$ctx_pid" 2>/dev/null || true; return 1; }
    kill -TERM "$ctx_pid"
    : > "$d/move_go"
    rc=0; wait "$ctx_pid" || rc=$?
    unset MOCK_MV_AFTER_HOOK
    [ "$rc" -ne 0 ] && iface_has_ip vtnet0 "10.0.0.32" \
        && [ "$(xsel '//interfaces/wan/ipaddr' "$xml_file")" = "10.0.0.32" ]
}

# The durable apply intent must already exist when rename completes. A failed
# full reload must be retried even if the following context omits that flag.
t32() {
    setup_sandbox t32a
    export PFCTX_APPLY_PENDING_FILE="$d/apply.pending"
    add_iface vtnet0 "02:00:00:00:00:11" UP "WAN" "10.0.0.10" "255.255.255.0"
    cat > "$d/mnt/context.sh" <<'EOF'
ETH0_MAC="02:00:00:00:00:11"
ETH0_IP="10.0.0.33"
ETH0_MASK="255.255.255.0"
ETH0_TYPE="wan"
EOF
    export MOCK_MV_AFTER_HOOK=": > '$d/moved'; while [ ! -e '$d/move_go' ]; do sleep 0.05; done"
    sh "$d/ContextOnly" &
    ctx_pid=$!
    wait_for_file "$d/moved" || { : > "$d/move_go"; kill "$ctx_pid" 2>/dev/null || true; wait "$ctx_pid" 2>/dev/null || true; return 1; }
    marker_ok=0
    if [ -f "$PFCTX_APPLY_PENDING_FILE" ]; then
        marker_hash=$(sed -n 's/^config_hash=//p' "$PFCTX_APPLY_PENDING_FILE")
        actual_hash=$(md5sum "$xml_file" | awk '{print $1}')
        [ "$marker_hash" = "$actual_hash" ] && marker_ok=1
    fi
    kill -KILL "$ctx_pid"
    : > "$d/move_go"
    wait "$ctx_pid" 2>/dev/null || true
    unset MOCK_MV_AFTER_HOOK
    t_lock_wait 5 "$PFCTX_RUN_LOCK" || return 1
    [ "$marker_ok" -eq 1 ] || return 1
    printf 'state=PERMANENT_FAILED\nrun_id=unrelated-old-run\n' > "$PFCTX_EVENT_DIR/failed.old"
    # A marker alone must wake the minute queue runner after SIGKILL.
    sed "s|^PATH=.*|PATH=$MOCK_BIN:$T_SYS_PATH|" "$d/modules/queue-runner.sh" > "$d/queue-runner.sh"
    PFCTX_CONTEXT_BIN="$d/ContextOnly" PFCTX_RESIZE_LOCK="$d/resize.lock" \
        PFCTX_PKG_BUSY_FILE="$d/pkg.busy" PFCTX_DEVD_RELOAD_FILE="$d/devd.reload" \
        PFCTX_LOG="$LOG" sh "$d/queue-runner.sh" || return 1
    [ "$(cat "$RESTART_COUNT_FILE")" -eq 1 ] && [ ! -e "$PFCTX_APPLY_PENDING_FILE" ] || return 1

    setup_sandbox t32b
    export PFCTX_APPLY_PENDING_FILE="$d/apply.pending" PFCTX_RETRY_BASE_DELAY=0
    add_iface vtnet0 "02:00:00:00:00:11" UP "WAN" "10.0.0.10" "255.255.255.0"
    cat > "$d/mnt/context.sh" <<'EOF'
ETH0_MAC="02:00:00:00:00:11"
ETH0_IP="10.0.0.34"
ETH0_MASK="255.255.255.0"
ETH0_TYPE="wan"
RC_RELOAD_ALL="YES"
EOF
    export MOCK_FAIL_RELOAD_ALL=1
    rc=0; run_sandbox || rc=$?
    unset MOCK_FAIL_RELOAD_ALL
    [ "$rc" -ne 0 ] && [ -f "$PFCTX_APPLY_PENDING_FILE" ] || return 1
    sed '/^RC_RELOAD_ALL=/d' "$d/mnt/context.sh" > "$d/ctx.new"
    mv "$d/ctx.new" "$d/mnt/context.sh"
    run_sandbox || return 1
    [ "$(cat "$RELOAD_ALL_COUNT_FILE")" -eq 2 ] && [ "$(cat "$RESTART_COUNT_FILE")" -eq 1 ] \
        && [ ! -e "$PFCTX_APPLY_PENDING_FILE" ]
}

# mv can receive TERM and subsequently fail without replacing XML. In that
# case readback under config.lock must classify it NOT_SAVED and roll back.
t33() {
    setup_sandbox t33
    add_iface vtnet0 "02:00:00:00:00:11" UP "WAN" "10.0.0.10" "255.255.255.0"
    cat > "$d/mnt/context.sh" <<'EOF'
ETH0_MAC="02:00:00:00:00:11"
ETH0_IP="10.0.0.35"
ETH0_MASK="255.255.255.0"
ETH0_TYPE="wan"
EOF
    export MOCK_FAIL_MV=1
    export MOCK_MV_FAIL_HOOK=": > '$d/move_failed_ready'; while [ ! -e '$d/move_failed_go' ]; do sleep 0.05; done"
    sh "$d/ContextOnly" &
    ctx_pid=$!
    wait_for_file "$d/move_failed_ready" || { : > "$d/move_failed_go"; kill "$ctx_pid" 2>/dev/null || true; wait "$ctx_pid" 2>/dev/null || true; return 1; }
    kill -TERM "$ctx_pid"; : > "$d/move_failed_go"
    rc=0; wait "$ctx_pid" || rc=$?
    unset MOCK_FAIL_MV MOCK_MV_FAIL_HOOK
    [ "$rc" -ne 0 ] && iface_has_ip vtnet0 "10.0.0.10" && ! iface_has_ip vtnet0 "10.0.0.35"
}

# Cache may be newer than the staged XML even though it contains old data.
t34() {
    setup_sandbox t34
    export PFCTX_APPLY_PENDING_FILE="$d/apply.pending" PFCTX_RETRY_BASE_DELAY=0
    add_iface vtnet0 "02:00:00:00:00:11" UP "WAN" "10.0.0.10" "255.255.255.0"
    cat > "$d/mnt/context.sh" <<'EOF'
ETH0_MAC="02:00:00:00:00:11"
ETH0_IP="10.0.0.36"
ETH0_MASK="255.255.255.0"
ETH0_TYPE="wan"
EOF
    export MOCK_FAIL_RESTARTALLWAN=1
    rc=0; run_sandbox || rc=$?
    unset MOCK_FAIL_RESTARTALLWAN
    [ "$rc" -ne 0 ] && [ -f "$PFCTX_APPLY_PENDING_FILE" ] || return 1
    printf 'stale-cache\n' > "$PFCTX_CONFIG_CACHE"
    touch -t 203001010000 "$PFCTX_CONFIG_CACHE"
    run_sandbox || return 1
    [ ! -e "$PFCTX_CONFIG_CACHE" ] && [ ! -e "$PFCTX_APPLY_PENDING_FILE" ]
}

# Signals delivered while child mutations finish must roll back the actual
# interface, the deleted default route, and the replaced resolv.conf.
t35() {
    setup_sandbox t35a
    add_iface vtnet0 "02:00:00:00:00:11" UP "WAN" "10.0.0.10" "255.255.255.0"
    cat > "$d/mnt/context.sh" <<'EOF'
ETH0_MAC="02:00:00:00:00:11"
ETH0_IP="10.0.0.37"
ETH0_MASK="255.255.255.0"
ETH0_TYPE="wan"
EOF
    export MOCK_IFACE_WRITE_HOOK="if mkdir '$d/once' 2>/dev/null; then : > '$d/ready'; while [ ! -e '$d/go' ]; do sleep 0.05; done; fi"
    sh "$d/ContextOnly" & ctx_pid=$!
    wait_for_file "$d/ready" || { : > "$d/go"; kill "$ctx_pid" 2>/dev/null || true; wait "$ctx_pid" 2>/dev/null || true; return 1; }
    kill -TERM "$ctx_pid"; : > "$d/go"; wait "$ctx_pid" 2>/dev/null || true
    unset MOCK_IFACE_WRITE_HOOK
    iface_has_ip vtnet0 "10.0.0.10" && ! iface_has_ip vtnet0 "10.0.0.37" || return 1

    setup_sandbox t35b
    add_iface vtnet0 "02:00:00:00:00:11" UP "WAN" "10.0.0.10" "255.255.255.0"
    seed_wan_lan_xml "10.0.0.10" "vtnet0" "02:00:00:00:00:11"
    printf 'WAN_GATEWAY="10.0.0.254"\n' > "$d/mnt/context.sh"
    export MOCK_ROUTE_HOOK="if mkdir '$d/once' 2>/dev/null; then : > '$d/ready'; while [ ! -e '$d/go' ]; do sleep 0.05; done; fi"
    sh "$d/ContextOnly" & ctx_pid=$!
    wait_for_file "$d/ready" || { : > "$d/go"; kill "$ctx_pid" 2>/dev/null || true; wait "$ctx_pid" 2>/dev/null || true; return 1; }
    kill -TERM "$ctx_pid"; : > "$d/go"; wait "$ctx_pid" 2>/dev/null || true
    unset MOCK_ROUTE_HOOK
    [ "$(cur_default_gw)" = "10.0.0.1" ] || return 1

    setup_sandbox t35c
    before=$(file_md5 "$d/resolv.conf")
    printf 'ETH0_DNS="9.9.9.9"\n' > "$d/mnt/context.sh"
    export MOCK_RESOLV_AFTER_HOOK=": > '$d/ready'; while [ ! -e '$d/go' ]; do sleep 0.05; done"
    sh "$d/ContextOnly" & ctx_pid=$!
    wait_for_file "$d/ready" || { : > "$d/go"; kill "$ctx_pid" 2>/dev/null || true; wait "$ctx_pid" 2>/dev/null || true; return 1; }
    kill -TERM "$ctx_pid"; : > "$d/go"; wait "$ctx_pid" 2>/dev/null || true
    unset MOCK_RESOLV_AFTER_HOOK
    [ "$(file_md5 "$d/resolv.conf")" = "$before" ]
}

# A description-only change when the desired IP is an existing alias must not
# make that pre-existing address eligible for rollback deletion.
t36() {
    setup_sandbox t36
    add_iface vtnet0 "02:00:00:00:00:11" UP "OLDWAN" "10.0.0.10" "255.255.255.0" "10.0.0.99" "255.255.255.0"
    seed_wan_lan_xml "10.0.0.10" "vtnet0" "02:00:00:00:00:11"
    . "$d/modules/lock.sh"
    . "$d/modules/net-state.sh"
    pfctx_net_snapshot_init "$xml_file" "$d/resolv.conf" || return 1
    rc=0; pfctx_net_apply_iface vtnet0 "02:00:00:00:00:11" wan "10.0.0.99" "255.255.255.0" WAN || rc=$?
    [ "$rc" -eq 3 ] || return 1
    pfctx_net_recover_not_saved || return 1
    iface_has_ip vtnet0 "10.0.0.10" && iface_has_ip vtnet0 "10.0.0.99" \
        && [ "$(iface_descr vtnet0)" = OLDWAN ]
}

# Even when an interface is DOWN, an already existing target address is not
# owned by this run and must survive a failed ifconfig attempt.
t37() {
    setup_sandbox t37
    add_iface vtnet0 "02:00:00:00:00:11" DOWN "OLDWAN" "10.0.0.10" "255.255.255.0" "10.0.0.99" "255.255.255.0"
    seed_wan_lan_xml "10.0.0.10" "vtnet0" "02:00:00:00:00:11"
    . "$d/modules/lock.sh"
    . "$d/modules/net-state.sh"
    pfctx_net_snapshot_init "$xml_file" "$d/resolv.conf" || return 1
    export MOCK_FAIL_IFACE_IP=10.0.0.99
    rc=0; pfctx_net_apply_iface vtnet0 "02:00:00:00:00:11" wan "10.0.0.99" "255.255.255.0" WAN || rc=$?
    unset MOCK_FAIL_IFACE_IP
    [ "$rc" -eq 1 ] || return 1
    pfctx_net_recover_not_saved || return 1
    iface_has_ip vtnet0 "10.0.0.10" && iface_has_ip vtnet0 "10.0.0.99"
}

# Neither inherited environment nor context.sh may claim this run saved XML.
t38() {
    setup_sandbox t38
    cat > "$d/mnt/context.sh" <<'EOF'
XML_COMMIT_STATE="SAVED"
SET_HOSTNAME="uncommitted-38"
EOF
    export XML_COMMIT_STATE=SAVED
    export MOCK_HOSTNAME_HOOK="if mkdir '$d/once' 2>/dev/null; then : > '$d/ready'; while [ ! -e '$d/go' ]; do sleep 0.05; done; fi"
    sh "$d/ContextOnly" & ctx_pid=$!
    wait_for_file "$d/ready" || { : > "$d/go"; kill "$ctx_pid" 2>/dev/null || true; wait "$ctx_pid" 2>/dev/null || true; return 1; }
    kill -TERM "$ctx_pid"; : > "$d/go"; wait "$ctx_pid" 2>/dev/null || true
    unset XML_COMMIT_STATE MOCK_HOSTNAME_HOOK
    [ "$(cur_hostname)" = old-host ]
}

# A hostname-only commit has no interface/full reload flag, but SIGKILL still
# requires cache invalidation and a wakeup from the pending intent.
t39() {
    setup_sandbox t39
    export PFCTX_APPLY_PENDING_FILE="$d/apply.pending"
    printf 'SET_HOSTNAME="cache-only-39"\n' > "$d/mnt/context.sh"
    export MOCK_MV_AFTER_HOOK=": > '$d/moved'; while [ ! -e '$d/move_go' ]; do sleep 0.05; done"
    sh "$d/ContextOnly" & ctx_pid=$!
    wait_for_file "$d/moved" || { : > "$d/move_go"; kill "$ctx_pid" 2>/dev/null || true; wait "$ctx_pid" 2>/dev/null || true; return 1; }
    present=0; [ -f "$PFCTX_APPLY_PENDING_FILE" ] && present=1
    kill -KILL "$ctx_pid"; : > "$d/move_go"; wait "$ctx_pid" 2>/dev/null || true
    unset MOCK_MV_AFTER_HOOK
    t_lock_wait 5 "$PFCTX_RUN_LOCK" || return 1
    [ "$present" -eq 1 ] || return 1
    printf 'stale-cache\n' > "$PFCTX_CONFIG_CACHE"; touch -t 203001010000 "$PFCTX_CONFIG_CACHE"
    sed "s|^PATH=.*|PATH=$MOCK_BIN:$T_SYS_PATH|" "$d/modules/queue-runner.sh" > "$d/queue-runner.sh"
    PFCTX_CONTEXT_BIN="$d/ContextOnly" PFCTX_RESIZE_LOCK="$d/resize.lock" \
        PFCTX_PKG_BUSY_FILE="$d/pkg.busy" PFCTX_DEVD_RELOAD_FILE="$d/devd.reload" \
        PFCTX_LOG="$LOG" sh "$d/queue-runner.sh" || return 1
    [ ! -e "$PFCTX_APPLY_PENDING_FILE" ] && [ ! -e "$PFCTX_CONFIG_CACHE" ] \
        && [ "$(cat "$RESTART_COUNT_FILE")" -eq 0 ]
}

# A proven NOT_SAVED must cancel only this run's intent and retain any older one.
t40() {
    for kind in none prior; do
        setup_sandbox "t40_$kind"
        export PFCTX_APPLY_PENDING_FILE="$d/apply.pending"
        add_iface vtnet0 "02:00:00:00:00:11" UP "WAN" "10.0.0.10" "255.255.255.0"
        cat > "$d/mnt/context.sh" <<'EOF'
ETH0_MAC="02:00:00:00:00:11"
ETH0_IP="10.0.0.40"
ETH0_MASK="255.255.255.0"
ETH0_TYPE="wan"
EOF
        if [ "$kind" = prior ]; then
            printf 'pending=1\nreload_iface=YES\nconfig_hash=old\nrun_id=prior\n' > "$PFCTX_APPLY_PENDING_FILE"
            cp "$PFCTX_APPLY_PENDING_FILE" "$d/prior"
        fi
        export MOCK_FAIL_MV=1
        rc=0; run_sandbox || rc=$?
        unset MOCK_FAIL_MV
        [ "$rc" -ne 0 ] && grep -q '^ifconfig vtnet0 inet 10.0.0.40 netmask' "$IFACE_LOG" || return 1
        if [ "$kind" = prior ]; then cmp -s "$PFCTX_APPLY_PENDING_FILE" "$d/prior" || return 1
        else [ ! -e "$PFCTX_APPLY_PENDING_FILE" ] || return 1; fi
    done
}

# If a route disappears during ifconfig, its ownership is unknown. Do not
# recreate it blindly; preserve the snapshot for manual recovery.
t41() {
    setup_sandbox t41
    add_iface vtnet0 "02:00:00:00:00:11" UP "WAN" "10.0.0.10" "255.255.255.0"
    cat > "$d/mnt/context.sh" <<'EOF'
ETH0_MAC="02:00:00:00:00:11"
ETH0_IP="10.0.0.41"
ETH0_MASK="255.255.255.0"
ETH0_TYPE="wan"
EOF
    export MOCK_IFACE_DROP_GW_ONCE="$d/route_dropped"
    export MOCK_IFACE_AFTER_HOOK="if mkdir '$d/once' 2>/dev/null; then : > '$d/ready'; while [ ! -e '$d/go' ]; do sleep 0.05; done; fi"
    sh "$d/ContextOnly" & ctx_pid=$!
    wait_for_file "$d/ready" || { : > "$d/go"; kill "$ctx_pid" 2>/dev/null || true; wait "$ctx_pid" 2>/dev/null || true; return 1; }
    kill -TERM "$ctx_pid"; : > "$d/go"; wait "$ctx_pid" 2>/dev/null || true
    unset MOCK_IFACE_DROP_GW_ONCE MOCK_IFACE_AFTER_HOOK
    iface_has_ip vtnet0 "10.0.0.10" && [ -z "$(cur_default_gw)" ] \
        && [ "$(find "$TMPDIR" -name journal -type f | wc -l)" -ge 1 ]
}

# Protect a concurrent primary-IP update and restore the description actually
# present immediately before this run's ifconfig, not the older snapshot.
t42() {
    setup_sandbox t42a
    add_iface vtnet0 "02:00:00:00:00:11" UP "WAN" "10.0.0.10" "255.255.255.0"
    seed_wan_lan_xml "10.0.0.10" "vtnet0" "02:00:00:00:00:11"
    . "$d/modules/lock.sh"; . "$d/modules/net-state.sh"
    pfctx_net_snapshot_init "$xml_file" "$d/resolv.conf" || return 1
    sed 's/10\.0\.0\.10/10.0.0.77/' "$d/net/ifaces/vtnet0" > "$d/ext"; mv "$d/ext" "$d/net/ifaces/vtnet0"
    rc=0; pfctx_net_apply_iface vtnet0 "02:00:00:00:00:11" wan "10.0.0.42" "255.255.255.0" WAN || rc=$?
    [ "$rc" -eq 1 ] && iface_has_ip vtnet0 "10.0.0.77" && ! iface_has_ip vtnet0 "10.0.0.42" || return 1

    setup_sandbox t42b
    add_iface vtnet0 "02:00:00:00:00:11" UP "OLD" "10.0.0.10" "255.255.255.0"
    seed_wan_lan_xml "10.0.0.10" "vtnet0" "02:00:00:00:00:11"
    . "$d/modules/lock.sh"; . "$d/modules/net-state.sh"
    pfctx_net_snapshot_init "$xml_file" "$d/resolv.conf" || return 1
    sed 's/^DESCR=OLD$/DESCR=EXTERNAL/' "$d/net/ifaces/vtnet0" > "$d/ext"; mv "$d/ext" "$d/net/ifaces/vtnet0"
    pfctx_net_apply_iface vtnet0 "02:00:00:00:00:11" wan "10.0.0.42" "255.255.255.0" WAN || return 1
    pfctx_net_recover_not_saved || return 1
    [ "$(iface_descr vtnet0)" = EXTERNAL ]
}

# A failed attempt to recover an older apply intent must obey its retry delay.
t43() {
    setup_sandbox t43
    export PFCTX_APPLY_PENDING_FILE="$d/apply.pending" PFCTX_NOW_EPOCH=1000 PFCTX_RETRY_BASE_DELAY=60
    add_iface vtnet0 "02:00:00:00:00:11" UP "WAN" "10.0.0.10" "255.255.255.0"
    printf 'pending=1\nreload_iface=YES\nconfig_hash=old\nrun_id=prior-run\n' > "$PFCTX_APPLY_PENDING_FILE"
    cat > "$d/mnt/context.sh" <<'EOF'
ETH0_MAC="02:00:00:00:00:11"
ETH0_IP="10.0.0.43"
ETH0_MASK="255.255.255.0"
ETH0_TYPE="wan"
EOF
    export MOCK_FAIL_MV=1
    rc=0; run_sandbox || rc=$?
    unset MOCK_FAIL_MV
    [ "$rc" -ne 0 ] && grep -q 'reason=config_commit_io_error' "$LOG" \
        && [ "$(find "$PFCTX_EVENT_DIR" -name 'retry.*' | wc -l)" -ge 1 ] || return 1
    printf '#!/bin/sh\n: > "%s/context.ran"\n' "$d" > "$d/ctx-stub"; chmod +x "$d/ctx-stub"
    sed "s|^PATH=.*|PATH=$MOCK_BIN:$T_SYS_PATH|" "$d/modules/queue-runner.sh" > "$d/queue-runner.sh"
    PFCTX_NOW_EPOCH=1030 PFCTX_CONTEXT_BIN="$d/ctx-stub" PFCTX_RESIZE_LOCK="$d/resize.lock" \
        PFCTX_PKG_BUSY_FILE="$d/pkg.busy" PFCTX_DEVD_RELOAD_FILE="$d/devd.reload" \
        PFCTX_LOG="$LOG" sh "$d/queue-runner.sh" || return 1
    [ ! -e "$d/context.ran" ]
}

# A WebGUI save between failed sync and recovery makes the old snapshot stale.
t44() {
    setup_sandbox t44
    add_iface vtnet0 "02:00:00:00:00:11" UP "WAN" "10.0.0.10" "255.255.255.0"
    seed_wan_lan_xml "10.0.0.10" "vtnet0" "02:00:00:00:00:11"
    cat > "$d/mnt/context.sh" <<'EOF'
ETH0_MAC="02:00:00:00:00:11"
ETH0_IP="10.0.0.44"
ETH0_MASK="255.255.255.0"
ETH0_TYPE="wan"
EOF
    # Run a controlled external XML edit after sync-conf has released config.lock.
    sed "s|^\. $d/modules/sync-conf.sh$|. $d/modules/sync-conf.sh\n\"$REAL_XMLSTARLET\" ed -L -u //interfaces/wan/ipaddr -v 10.0.0.44 \"\$xml_file\"|" "$d/ContextOnly" > "$d/ContextOnly.race"
    export MOCK_FAIL_MV=1
    rc=0; sh "$d/ContextOnly.race" || rc=$?
    unset MOCK_FAIL_MV
    [ "$rc" -ne 0 ] && [ "$(xsel '//interfaces/wan/ipaddr' "$xml_file")" = 10.0.0.44 ] \
        && iface_has_ip vtnet0 "10.0.0.44" && ! iface_has_ip vtnet0 "10.0.0.10"
}

# ifconfig can report failure after partially changing an address and route.
t45() {
    setup_sandbox t45
    add_iface vtnet0 "02:00:00:00:00:11" UP "WAN" "10.0.0.10" "255.255.255.0"
    cat > "$d/mnt/context.sh" <<'EOF'
ETH0_MAC="02:00:00:00:00:11"
ETH0_IP="10.0.0.45"
ETH0_MASK="255.255.255.0"
ETH0_TYPE="wan"
EOF
    export MOCK_IFACE_DROP_GW_ONCE="$d/route_dropped" MOCK_IFACE_FAIL_AFTER_ONCE="$d/if_failed"
    export MOCK_IFACE_AFTER_HOOK="if mkdir '$d/once' 2>/dev/null; then : > '$d/ready'; while [ ! -e '$d/go' ]; do sleep 0.05; done; fi"
    sh "$d/ContextOnly" & ctx_pid=$!
    wait_for_file "$d/ready" || { : > "$d/go"; kill "$ctx_pid" 2>/dev/null || true; wait "$ctx_pid" 2>/dev/null || true; return 1; }
    kill -TERM "$ctx_pid"; : > "$d/go"; wait "$ctx_pid" 2>/dev/null || true
    unset MOCK_IFACE_DROP_GW_ONCE MOCK_IFACE_FAIL_AFTER_ONCE MOCK_IFACE_AFTER_HOOK
    iface_has_ip vtnet0 "10.0.0.10" && [ -z "$(cur_default_gw)" ] \
        && [ "$(find "$TMPDIR" -name journal -type f | wc -l)" -ge 1 ]
}

# A disappearing WAN route while changing a different interface may be an
# external action and must never be attributed to this run.
t46() {
    setup_sandbox t46
    add_iface vtnet0 "02:00:00:00:00:11" UP WAN 10.0.0.10 255.255.255.0
    add_iface em0 "02:00:00:00:00:22" UP LAN 192.168.10.1 255.255.255.0
    seed_wan_lan_xml 10.0.0.10 vtnet0 "02:00:00:00:00:11"
    . "$d/modules/lock.sh"; . "$d/modules/net-state.sh"
    pfctx_net_snapshot_init "$xml_file" "$d/resolv.conf" || return 1
    export MOCK_IFACE_DROP_GW_ONCE="$d/route_dropped"
    rc=0; pfctx_net_apply_iface em0 "02:00:00:00:00:22" lan 192.168.10.46 255.255.255.0 LAN || rc=$?
    unset MOCK_IFACE_DROP_GW_ONCE
    [ "$rc" -ne 0 ] && [ "${_ctx_keep_snapshot:-0}" -eq 1 ] || return 1
    pfctx_net_recover_not_saved || return 1
    [ -z "$(cur_default_gw)" ] && iface_has_ip em0 192.168.10.1 && [ -s "$PFCTX_NET_JOURNAL" ]
}

# The primary XML address may occur after a VIP in ifconfig output.
t47() {
    setup_sandbox t47
    add_iface vtnet0 "02:00:00:00:00:11" UP WAN 10.0.0.99 255.255.255.0 10.0.0.10 255.255.255.0
    seed_wan_lan_xml 10.0.0.10 vtnet0 "02:00:00:00:00:11"
    . "$d/modules/lock.sh"; . "$d/modules/net-state.sh"
    pfctx_net_snapshot_init "$xml_file" "$d/resolv.conf" || return 1
    pfctx_net_apply_iface vtnet0 "02:00:00:00:00:11" wan 10.0.0.47 255.255.255.0 WAN || return 1
    iface_has_ip vtnet0 10.0.0.99 && iface_has_ip vtnet0 10.0.0.47 && ! iface_has_ip vtnet0 10.0.0.10
}

# TERM during rollback lock acquisition must not undo a concurrent XML save.
t48() {
    setup_sandbox t48
    add_iface vtnet0 "02:00:00:00:00:11" UP WAN 10.0.0.10 255.255.255.0
    seed_wan_lan_xml 10.0.0.10 vtnet0 "02:00:00:00:00:11"
    cat > "$d/mnt/context.sh" <<'EOF'
ETH0_MAC="02:00:00:00:00:11"
ETH0_IP="10.0.0.48"
ETH0_MASK="255.255.255.0"
ETH0_TYPE="wan"
EOF
    sed "s|    _ctx_rb_lock_rc=0|    _ctx_rb_lock_rc=0\n    : > '$d/rb_ready'\n    while [ ! -e '$d/rb_go' ]; do sleep 0.05; done|" "$d/ContextOnly" > "$d/ContextOnly.race"
    export MOCK_FAIL_MV=1 MOCK_CONFIG_LOCK_READY="$d/rb_lock_wait"
    sh "$d/ContextOnly.race" & ctx_pid=$!
    # Each step waits for an explicit sign (rb_ready, holder_ready, rb_lock_wait), never for a fixed
    # time, and every wait is bounded: 1200 polls (60 s or more) for a sign; the holder takes the lock
    # within 120 s and keeps it at most 2400 polls; t48_stop reaps both processes within a bound,
    # killing them (and the holder's command) when they do not end. The holder must end with status 0
    # (released on holder_go, not on its own bound) and be alive, holding the lock, when the signal
    # is sent: rb_lock_wait is written before the real lock call and does not prove that by itself.
    holder=""
    t48_stop() {
        : > "$d/rb_go"; : > "$d/holder_go"
        _t48_ok=0
        t_reap "$ctx_pid" 1200 || _t48_ok=1
        # shellcheck disable=SC2046 # An optional PID.
        if [ -n "$holder" ]; then
            t_reap "$holder" 1200 $(cat "$d/holder_cmd.pid" 2>/dev/null) || _t48_ok=1
            [ "$T_REAP_RC" -eq 0 ] || { echo "config.lock holder exit $T_REAP_RC"; _t48_ok=1; }
        fi
        return "$_t48_ok"
    }
    wait_for_file "$d/rb_ready" 1200 || { echo "no rb_ready"; t48_stop; return 1; }
    rm -f "$d/rb_lock_wait"
    t_lock_hold_to 120 "$PFCTX_CONFIG_LOCK" sh -c 'echo "$$" > "$5"; "$1" ed -L -u //interfaces/wan/ipaddr -v 10.0.0.48 "$2"; : > "$3"; _i=0; while [ ! -e "$4" ] && [ "$_i" -lt 2400 ]; do sleep 0.05; _i=$((_i + 1)); done; [ -e "$4" ]' sh "$REAL_XMLSTARLET" "$xml_file" "$d/holder_ready" "$d/holder_go" "$d/holder_cmd.pid" & holder=$!
    wait_for_file "$d/holder_ready" 1200 || { echo "no holder_ready"; t48_stop; return 1; }
    : > "$d/rb_go"
    wait_for_file "$d/rb_lock_wait" 1200 || { echo "no rb_lock_wait"; t48_stop; return 1; }
    _t48_hp=$(cat "$d/holder_cmd.pid" 2>/dev/null || true)
    if ! t_pid_running "$holder" || [ -z "$_t48_hp" ] || ! t_pid_running "$_t48_hp"; then
        echo "config.lock holder gone before the signal"; t48_stop; return 1
    fi
    kill -TERM "$ctx_pid"
    t48_stop || { echo "ContextOnly or the config.lock holder did not end in time"; return 1; }
    unset MOCK_FAIL_MV MOCK_CONFIG_LOCK_READY
    [ "$(xsel '//interfaces/wan/ipaddr' "$xml_file")" = 10.0.0.48 ] \
        && iface_has_ip vtnet0 10.0.0.48 && ! iface_has_ip vtnet0 10.0.0.10 \
        && [ "$(find "$TMPDIR" -name journal -type f | wc -l)" -ge 1 ]
}

# An unreadable routing table after ifconfig is unknown, not an empty table.
t49() {
    setup_sandbox t49
    add_iface vtnet0 "02:00:00:00:00:11" UP WAN 10.0.0.10 255.255.255.0
    seed_wan_lan_xml 10.0.0.10 vtnet0 "02:00:00:00:00:11"
    . "$d/modules/lock.sh"; . "$d/modules/net-state.sh"
    pfctx_net_snapshot_init "$xml_file" "$d/resolv.conf" || return 1
    export MOCK_NETSTAT_FAIL_WHEN="$d/netstat_fail" MOCK_IFACE_AFTER_HOOK=": > '$d/netstat_fail'"
    rc=0; pfctx_net_apply_iface vtnet0 "02:00:00:00:00:11" wan 10.0.0.49 255.255.255.0 WAN || rc=$?
    unset MOCK_NETSTAT_FAIL_WHEN MOCK_IFACE_AFTER_HOOK
    [ "$rc" -ne 0 ] && [ "${_ctx_keep_snapshot:-0}" -eq 1 ] && [ -s "$PFCTX_NET_JOURNAL" ]
}

# A pending generation must invalidate cache before any password API write.
t50() {
    setup_sandbox t50
    add_iface vtnet0 "02:00:00:00:00:11" UP WAN 10.0.0.10 255.255.255.0
    export PFCTX_APPLY_PENDING_FILE="$d/apply.pending"
    printf 'pending=1\nreload_iface=YES\nconfig_hash=prior\nrun_id=prior-run\n' > "$PFCTX_APPLY_PENDING_FILE"
    printf 'stale cache\n' > "$PFCTX_CONFIG_CACHE"
    cat > "$d/mnt/context.sh" <<'EOF'
PASSWORD="NewStrong!Pass50"
EOF
    export MOCK_ASSERT_PW_CACHE_GONE=1 MOCK_PW_STALE_SEEN="$d/stale_seen"
    rc=0; run_sandbox || rc=$?
    unset MOCK_ASSERT_PW_CACHE_GONE MOCK_PW_STALE_SEEN
    h=$(admin_hash "$xml_file")
    [ "$rc" -eq 0 ] && [ ! -e "$d/stale_seen" ] && verify_pw "NewStrong!Pass50" "$h"
}

# A separate new event must not bypass an apply retry's backoff.
t51() {
    setup_sandbox t51
    add_iface vtnet0 "02:00:00:00:00:11" UP WAN 10.0.0.10 255.255.255.0
    export PFCTX_APPLY_PENDING_FILE="$d/apply.pending" PFCTX_NOW_EPOCH=1000
    printf 'pending=1\nreload_iface=YES\nconfig_hash=prior\nrun_id=prior-run\n' > "$PFCTX_APPLY_PENDING_FILE"
    printf 'state=RETRY_PENDING\ntype=manual\nattempts=1\nnext_retry_at=2000\napply_run_id=prior-run\n' > "$PFCTX_EVENT_DIR/retry.prior"
    printf 'state=PENDING\ntype=manual\nattempts=0\n' > "$PFCTX_EVENT_DIR/ev.new"
    printf '\n' > "$d/mnt/context.sh"
    rc=0; run_sandbox || rc=$?
    [ "$rc" -eq 75 ] && [ "$(cat "$RESTART_COUNT_FILE")" -eq 0 ] \
        && [ -f "$PFCTX_EVENT_DIR/retry.prior" ] && [ -f "$PFCTX_APPLY_PENDING_FILE" ] \
        && [ "$(find "$PFCTX_EVENT_DIR" \( -name 'ev.*' -o -name 'inflight.*' \) -type f | wc -l)" -ge 1 ]
}

# A fresh event after a permanent failure can contain a corrected context.
t52() {
    setup_sandbox t52
    add_iface vtnet0 "02:00:00:00:00:11" UP WAN 10.0.0.10 255.255.255.0
    export PFCTX_APPLY_PENDING_FILE="$d/apply.pending" PFCTX_NOW_EPOCH=1000
    printf 'pending=1\nreload_iface=YES\nconfig_hash=prior\nrun_id=prior-run\n' > "$PFCTX_APPLY_PENDING_FILE"
    printf 'state=PERMANENT_FAILED\nreason=invalid_input\napply_run_id=prior-run\n' > "$PFCTX_EVENT_DIR/failed.prior"
    printf 'state=PENDING\ntype=manual\nattempts=0\n' > "$PFCTX_EVENT_DIR/ev.new"
    printf '\n' > "$d/mnt/context.sh"
    run_sandbox || return 1
    [ "$(cat "$RESTART_COUNT_FILE")" -eq 1 ] && [ ! -e "$PFCTX_APPLY_PENDING_FILE" ]
}

# Empty route after a completed change can be another process's deletion.
t53() {
    setup_sandbox t53
    add_iface vtnet0 "02:00:00:00:00:11" UP WAN 10.0.0.10 255.255.255.0
    . "$d/modules/lock.sh"; . "$d/modules/net-state.sh"
    pfctx_net_snapshot_init "$xml_file" "$d/resolv.conf" || return 1
    pfctx_net_record_change 'ROUTE|10.0.0.1|10.0.0.53' || return 1
    : > "$MOCK_ROUTES_FILE"
    rc=0; pfctx_net_recover_not_saved || rc=$?
    [ "$rc" -ne 0 ] && [ -z "$(cur_default_gw)" ] && [ -s "$PFCTX_NET_JOURNAL" ]
}

# Rollback must not replace an externally changed third mask on the same IP.
t54() {
    setup_sandbox t54
    add_iface vtnet0 "02:00:00:00:00:11" UP WAN 10.0.0.10 255.255.255.0
    seed_wan_lan_xml 10.0.0.10 vtnet0 "02:00:00:00:00:11"
    . "$d/modules/lock.sh"; . "$d/modules/net-state.sh"
    pfctx_net_snapshot_init "$xml_file" "$d/resolv.conf" || return 1
    pfctx_net_apply_iface vtnet0 "02:00:00:00:00:11" wan 10.0.0.10 255.255.0.0 WAN || return 1
    sed 's/255\.255\.0\.0/255.0.0.0/' "$d/net/ifaces/vtnet0" > "$d/ext"; mv "$d/ext" "$d/net/ifaces/vtnet0"
    rc=0; pfctx_net_recover_not_saved || rc=$?
    [ "$rc" -ne 0 ] && grep -Fq 'IP=10.0.0.10|255.0.0.0' "$d/net/ifaces/vtnet0"
}

# ContextOnly and queue-runner derive the same apply path from a DNS override.
t55() {
    setup_sandbox t55
    add_iface vtnet0 "02:00:00:00:00:11" UP WAN 10.0.0.10 255.255.255.0
    mkdir -p "$d/custom"
    unset PFCTX_APPLY_PENDING_FILE
    export PFCTX_DNS_PENDING_FILE="$d/custom/dns.pending"
    cat > "$d/mnt/context.sh" <<'EOF'
ETH0_MAC="02:00:00:00:00:11"
ETH0_IP="10.0.0.55"
ETH0_MASK="255.255.255.0"
ETH0_TYPE="wan"
EOF
    export MOCK_MV_AFTER_HOOK=": > '$d/moved'; while [ ! -e '$d/move_go' ]; do sleep 0.05; done"
    sh "$d/ContextOnly" & ctx_pid=$!
    wait_for_file "$d/moved" || { : > "$d/move_go"; kill "$ctx_pid" 2>/dev/null || true; wait "$ctx_pid" 2>/dev/null || true; return 1; }
    kill -KILL "$ctx_pid"; : > "$d/move_go"; wait "$ctx_pid" 2>/dev/null || true
    unset MOCK_MV_AFTER_HOOK
    t_lock_wait 5 "$PFCTX_RUN_LOCK" || return 1
    [ -f "$d/custom/pfcontext.apply.pending" ] || return 1
    printf '#!/bin/sh\n: > "%s/context.ran"\n' "$d" > "$d/ctx-stub"; chmod +x "$d/ctx-stub"
    sed "s|^PATH=.*|PATH=$MOCK_BIN:$T_SYS_PATH|" "$d/modules/queue-runner.sh" > "$d/queue-runner.sh"
    PFCTX_CONTEXT_BIN="$d/ctx-stub" PFCTX_RESIZE_LOCK="$d/resize.lock" \
        PFCTX_PKG_BUSY_FILE="$d/pkg.busy" PFCTX_DEVD_RELOAD_FILE="$d/devd.reload" \
        PFCTX_LOG="$LOG" sh "$d/queue-runner.sh" || return 1
    [ -e "$d/context.ran" ]
}

# An external description change must survive a mask-only rollback.
t56() {
    setup_sandbox t56
    add_iface vtnet0 "02:00:00:00:00:11" UP WAN 10.0.0.10 255.255.255.0
    seed_wan_lan_xml 10.0.0.10 vtnet0 "02:00:00:00:00:11"
    . "$d/modules/lock.sh"; . "$d/modules/net-state.sh"
    pfctx_net_snapshot_init "$xml_file" "$d/resolv.conf" || return 1
    pfctx_net_apply_iface vtnet0 "02:00:00:00:00:11" wan 10.0.0.10 255.255.0.0 WAN || return 1
    sed 's/^DESCR=WAN$/DESCR=EXTERNAL/' "$d/net/ifaces/vtnet0" > "$d/ext"; mv "$d/ext" "$d/net/ifaces/vtnet0"
    rc=0; pfctx_net_recover_not_saved || rc=$?
    [ "$rc" -ne 0 ] && [ "$(iface_descr vtnet0)" = EXTERNAL ]
}

# An unrelated route installed after the read must survive the rollback delete.
t57() {
    setup_sandbox t57
    add_iface vtnet0 "02:00:00:00:00:11" UP WAN 10.0.0.10 255.255.255.0
    . "$d/modules/lock.sh"; . "$d/modules/net-state.sh"
    pfctx_net_snapshot_init "$xml_file" "$d/resolv.conf" || return 1
    pfctx_net_record_change 'ROUTE|10.0.0.1|10.0.0.53' || return 1
    pfctx_net_record_change 'ROUTE_ID|10.0.0.53|vtnet0' || return 1
    printf 'default\t10.0.0.53\tvtnet0\n' > "$MOCK_ROUTES_FILE"
    export MOCK_ROUTE_HOOK="printf 'default\\t10.0.0.54\\tvtnet0\\n' > '$MOCK_ROUTES_FILE'"
    rc=0; pfctx_net_recover_not_saved || rc=$?
    [ "$rc" -ne 0 ] && [ "$(cur_default_gw)" = "10.0.0.54" ] && [ -s "$PFCTX_NET_JOURNAL" ]
}

# A short-lived route child must still hold the serialization lock after its
# parent is killed and release it when the route operation ends.
t58() {
    setup_sandbox t58
    add_iface vtnet0 "02:00:00:00:00:11" UP WAN 10.0.0.10 255.255.255.0
    seed_wan_lan_xml 10.0.0.10 vtnet0 "02:00:00:00:00:11"
    printf 'WAN_GATEWAY="10.0.0.254"\n' > "$d/mnt/context.sh"
    export MOCK_ROUTE_HOOK=": > '$d/route_ready'; while [ ! -e '$d/route_go' ]; do sleep 0.05; done"
    sh "$d/ContextOnly" & ctx_pid=$!
    wait_for_file "$d/route_ready" || { : > "$d/route_go"; kill "$ctx_pid" 2>/dev/null || true; wait "$ctx_pid" 2>/dev/null || true; return 1; }
    kill -KILL "$ctx_pid"; wait "$ctx_pid" 2>/dev/null || true
    held=0
    t_lock_wait 1 "$PFCTX_RUN_LOCK" || held=1
    : > "$d/route_go"
    t_lock_wait 5 "$PFCTX_RUN_LOCK" || return 1
    [ "$held" -eq 1 ] || return 1
    unset MOCK_ROUTE_HOOK
    run_sandbox || return 1
    [ "$(cur_default_gw)" = "10.0.0.254" ] && run_lock_free
}

# D-08: a default route via the same gateway but on another interface (another
# routing manager) is not the route this run installed and must survive rollback.
t59() {
    setup_sandbox t59
    add_iface vtnet0 "02:00:00:00:00:11" UP WAN 10.0.0.10 255.255.255.0
    . "$d/modules/lock.sh"; . "$d/modules/net-state.sh"
    pfctx_net_snapshot_init "$xml_file" "$d/resolv.conf" || return 1
    pfctx_net_record_change 'ROUTE|10.0.0.1|10.0.0.53' || return 1
    pfctx_net_record_change 'ROUTE_ID|10.0.0.53|vtnet0' || return 1
    printf 'default\t10.0.0.53\tvtnet1\n' > "$MOCK_ROUTES_FILE"
    : > "$ROUTE_LOG"
    rc=0; pfctx_net_recover_not_saved || rc=$?
    [ "$rc" -ne 0 ] && grep -qx 'default	10.0.0.53	vtnet1' "$MOCK_ROUTES_FILE" \
        && ! grep -q '^route delete' "$ROUTE_LOG" && [ -s "$PFCTX_NET_JOURNAL" ]
}

# D-08: the route this run installed (same gateway and interface) is still
# rolled back to the previous default gateway.
t60() {
    setup_sandbox t60
    add_iface vtnet0 "02:00:00:00:00:11" UP WAN 10.0.0.10 255.255.255.0
    . "$d/modules/lock.sh"; . "$d/modules/net-state.sh"
    pfctx_net_snapshot_init "$xml_file" "$d/resolv.conf" || return 1
    pfctx_net_record_change 'ROUTE|10.0.0.1|10.0.0.53' || return 1
    pfctx_net_record_change 'ROUTE_ID|10.0.0.53|vtnet0' || return 1
    printf 'default\t10.0.0.53\tvtnet0\n' > "$MOCK_ROUTES_FILE"
    rc=0; pfctx_net_recover_not_saved || rc=$?
    [ "$rc" -eq 0 ] && [ "$(cur_default_gw)" = "10.0.0.1" ] && [ "$PFCTX_RECOVERY_STATE" = "RECOVERED" ]
}

# D-08: without a journaled identity (add not confirmed) the route is not deleted.
t61() {
    setup_sandbox t61
    add_iface vtnet0 "02:00:00:00:00:11" UP WAN 10.0.0.10 255.255.255.0
    . "$d/modules/lock.sh"; . "$d/modules/net-state.sh"
    pfctx_net_snapshot_init "$xml_file" "$d/resolv.conf" || return 1
    pfctx_net_record_change 'ROUTE|10.0.0.1|10.0.0.53' || return 1
    printf 'default\t10.0.0.53\tvtnet0\n' > "$MOCK_ROUTES_FILE"
    : > "$ROUTE_LOG"
    rc=0; pfctx_net_recover_not_saved || rc=$?
    [ "$rc" -ne 0 ] && [ "$(cur_default_gw)" = "10.0.0.53" ] && ! grep -q '^route delete' "$ROUTE_LOG"
}

# O2 TDD (H4): snapshot_init (mixed DHCP + static + VIP-first NIC) and reconcile_gateway
# (active static WANGW, disabled WANGW, DHCP WAN, and truncated xml sel output).
t62() {
    # (a) snapshot_init: re0 is dhcp (flag=1), em0 has VIP before XML static primary 192.168.10.1 (flag=0)
    setup_sandbox t62a
    add_iface re0 "02:00:00:00:00:11" UP WAN "192.0.2.50" "255.255.255.0"
    add_iface em0 "02:00:00:00:00:22" UP LAN "192.168.10.254" "255.255.255.0" "192.168.10.1" "255.255.255.0"
    seed_wan_lan_xml "dhcp" "re0" "02:00:00:00:00:11"
    # shellcheck source=/dev/null
    . "$d/modules/lock.sh"
    # shellcheck source=/dev/null
    . "$d/modules/net-state.sh"
    pfctx_net_snapshot_init "$xml_file" "$d/resolv.conf" || return 1
    grep -Fxq "re0|02:00:00:00:00:11|UP|WAN|192.0.2.50|255.255.255.0|1" "$PFCTX_NET_SNAPSHOT_DIR/ifaces.snap" \
        && grep -Fxq "em0|02:00:00:00:00:22|UP|LAN|192.168.10.1|255.255.255.0|0" "$PFCTX_NET_SNAPSHOT_DIR/ifaces.snap" || return 1
    pfctx_net_snapshot_cleanup

    # (a2) snapshot_init: truncated xml sel output (rc=0, missing RS+END marker) must NOT accept partial XML record
    # Exported, not "VAR=x func": FreeBSD sh does not pass such assignments to the children of a function,
    # and the xml mock is a child. The function sets PFCTX_NET_SNAPSHOT_DIR here, so no subshell.
    MOCK_XML_SEL_TRUNC_MATCH="count(//interfaces/*)"; MOCK_XML_SEL_TRUNC_OUT="2{RS}re0{FS}dhcp"
    export MOCK_XML_SEL_TRUNC_MATCH MOCK_XML_SEL_TRUNC_OUT
    _t62_rc=0; pfctx_net_snapshot_init "$xml_file" "$d/resolv.conf" || _t62_rc=$?
    unset MOCK_XML_SEL_TRUNC_MATCH MOCK_XML_SEL_TRUNC_OUT
    [ "$_t62_rc" -eq 0 ] || return 1
    grep -Fxq "re0|02:00:00:00:00:11|UP|WAN|192.0.2.50|255.255.255.0|0" "$PFCTX_NET_SNAPSHOT_DIR/ifaces.snap" \
        && grep -Fxq "em0|02:00:00:00:00:22|UP|LAN|192.168.10.254|255.255.255.0|0" "$PFCTX_NET_SNAPSHOT_DIR/ifaces.snap" || return 1
    pfctx_net_snapshot_cleanup

    # (b1) reconcile_gateway: static WAN + active WANGW reconciles missing default route
    setup_sandbox t62b
    add_iface re0 "02:00:00:00:00:11" UP WAN "10.0.0.10" "255.255.255.0"
    seed_wan_lan_xml "10.0.0.10" "re0" "02:00:00:00:00:11"
    "$REAL_XMLSTARLET" ed -L \
        -s "//pfsense" -t elem -n "gateways" -v "" \
        -s "//gateways" -t elem -n "gateway_item" -v "" \
        -s "//gateways/gateway_item[last()]" -t elem -n "interface" -v "wan" \
        -s "//gateways/gateway_item[last()]" -t elem -n "gateway" -v "10.0.0.1" \
        -s "//gateways/gateway_item[last()]" -t elem -n "name" -v "WANGW" \
        -s "//gateways/gateway_item[last()]" -t elem -n "ipprotocol" -v "inet" \
        -s "//gateways" -t elem -n "defaultgw4" -v "WANGW" \
        -s "//interfaces/wan" -t elem -n "gateway" -v "WANGW" \
        "$xml_file" || return 1
    : > "$MOCK_ROUTES_FILE"; : > "$ROUTE_LOG"
    # shellcheck source=/dev/null
    . "$d/modules/lock.sh"
    # shellcheck source=/dev/null
    . "$d/modules/net-state.sh"
    pfctx_net_reconcile_gateway "$xml_file" "10.0.0.1" "10.0.0.1" "0" || return 1
    [ "$(cur_default_gw)" = "10.0.0.1" ] || return 1

    # (b2) reconcile_gateway: disabled WANGW must NOT restore route
    "$REAL_XMLSTARLET" ed -L -s "//gateways/gateway_item[name='WANGW']" -t elem -n "disabled" -v "" "$xml_file" || return 1
    : > "$MOCK_ROUTES_FILE"; : > "$ROUTE_LOG"
    pfctx_net_reconcile_gateway "$xml_file" "10.0.0.1" "10.0.0.1" "0" || return 1
    [ -z "$(cur_default_gw)" ] && ! grep -q '^route add' "$ROUTE_LOG" || return 1

    # (b3) reconcile_gateway: DHCP WAN must NOT restore route
    "$REAL_XMLSTARLET" ed -L -d "//gateways/gateway_item[name='WANGW']/disabled" \
        -u "//interfaces/wan/ipaddr" -v "dhcp" "$xml_file" || return 1
    : > "$MOCK_ROUTES_FILE"; : > "$ROUTE_LOG"
    pfctx_net_reconcile_gateway "$xml_file" "10.0.0.1" "10.0.0.1" "0" || return 1
    [ -z "$(cur_default_gw)" ] && ! grep -q '^route add' "$ROUTE_LOG" || return 1

    # (b4) reconcile_gateway: truncated xml sel output (rc=0) must skip safely without route mutation
    "$REAL_XMLSTARLET" ed -L -u "//interfaces/wan/ipaddr" -v "10.0.0.10" "$xml_file" || return 1
    : > "$MOCK_ROUTES_FILE"; : > "$ROUTE_LOG"
    MOCK_XML_SEL_TRUNC_MATCH="count(//interfaces/wan)"; MOCK_XML_SEL_TRUNC_OUT="1{FS}0"
    export MOCK_XML_SEL_TRUNC_MATCH MOCK_XML_SEL_TRUNC_OUT
    _t62_rc=0; pfctx_net_reconcile_gateway "$xml_file" "10.0.0.1" "10.0.0.1" "0" || _t62_rc=$?
    unset MOCK_XML_SEL_TRUNC_MATCH MOCK_XML_SEL_TRUNC_OUT
    [ "$_t62_rc" -eq 0 ] || return 1
    [ -z "$(cur_default_gw)" ] && ! grep -q '^route add' "$ROUTE_LOG" || return 1

    # (b5) reconcile_gateway: whitespace-padded raw <ipaddr> must stay rejected (no normalize-space)
    "$REAL_XMLSTARLET" ed -L -u "//interfaces/wan/ipaddr" -v " 10.0.0.10 " "$xml_file" || return 1
    : > "$MOCK_ROUTES_FILE"; : > "$ROUTE_LOG"
    pfctx_net_reconcile_gateway "$xml_file" "10.0.0.1" "10.0.0.1" "0" || return 1
    [ -z "$(cur_default_gw)" ] && ! grep -q '^route add' "$ROUTE_LOG" || return 1

    # (b6) reconcile_gateway: former delimiter text + newline inside <wan/ipaddr> is ordinary text (not a valid IPv4)
    # and must NOT spoof WANGW/10.0.0.1 across fields
    _t62_nl='
'
    "$REAL_XMLSTARLET" ed -L -u "//interfaces/wan/ipaddr" -v "10.0.0.10@PFCTX_F@WANGW@PFCTX_F@10.0.0.1${_t62_nl}" \
        -u "//gateways/defaultgw4" -v "OTHER" "$xml_file" || return 1
    : > "$MOCK_ROUTES_FILE"; : > "$ROUTE_LOG"
    pfctx_net_reconcile_gateway "$xml_file" "10.0.0.1" "10.0.0.1" "0" || return 1
    [ -z "$(cur_default_gw)" ] && ! grep -q '^route add' "$ROUTE_LOG"
}

# run_case() and skip_case() come from lib_common.sh. The cases share state, so they run one by one.
# shellcheck disable=SC2034 # Read by run_case() in lib_common.sh.
PFCTX_CASE_JOBS=1

run_case 1  "Успешное применение сетевой конфигурации" t01
run_case 2  "Ошибка XML до изменения сети" t02
run_case 3  "Ошибка после изменения IP-адреса" t03
run_case 4  "Ошибка после изменения маршрута" t04
run_case 5  "Ошибка после изменения hostname" t05
run_case 6  "Ошибка после изменения resolv.conf" t06
run_case 7  "Ошибка атомарного сохранения XML" t07
run_case 8  "Конфликт параллельного изменения config.xml" t08
run_case 9  "Восстановление прежнего статического IP-адреса" t09
run_case 10 "Восстановление прежнего default gateway" t10
run_case 11 "Сохранение дополнительных IP-адресов" t11
run_case 12 "Сохранение независимых маршрутов" t12
run_case 13 "Сохранение LAN при ошибке настройки WAN" t13
run_case 14 "Ошибка самой операции восстановления" t14
run_case 15 "Частично выполненное восстановление" t15
run_case 16 "Отказ при XML_COMMIT_STATE=UNKNOWN" t16
run_case 17 "Обработка SAVED_UNVERIFIED" t17
run_case 18 "Ошибка перезапуска WAN после сохранения XML" t18
run_case 19 "Исчезновение default gateway после restartallwan" t19
run_case 20 "Отсутствие изменений при повторном применении контекста" t20
run_case 21 "Отключение NIC во время контекстуализации" t21
run_case 22 "Появление нового события devd во время восстановления" t22
run_case 23 "Повторный запуск после частичного отказа" t23
run_case 24 "Сохранение нового пароля при восстановлении сети" t24
run_case 25 "Отсутствие необоснованных изменений PF" t25
run_case 26 "Очередь событий: сохранение событий при достижении PFCTX_MAX_RERUNS" t26
run_case 27 "Очередь событий: сохранение inflight-событий при сбое до exec" t27
run_case 28 "Очередь событий: возврат имени файла pfctx_enqueue_event" t28
run_case 29 "D-07: PFCTX_APPLY_PENDING_FILE дожимает restartallwan на UNCHANGED и очищает устаревший config.cache" t29
run_case 30 "D-08: fail-closed при сбое снимка resolv.conf и адресный откат при SIGTERM до коммита XML" t30
run_case 31 "D-08: SIGTERM при ожидании config.lock и после замены XML" t31
run_case 32 "D-07: SIGKILL после commit и повтор RC_RELOAD_ALL" t32
run_case 33 "D-08: SIGTERM во время неуспешного mv" t33
run_case 34 "D-07: pending инвалидирует кэш даже при более новом mtime" t34
run_case 35 "D-08: SIGTERM во время изменения интерфейса, маршрута и DNS" t35
run_case 36 "D-08: откат описания не удаляет существующий alias" t36
run_case 37 "D-08: существующий alias на DOWN интерфейсе не удаляется" t37
run_case 38 "D-08: XML_COMMIT_STATE не наследуется и защищён от context.sh" t38
run_case 39 "D-07: cache-only commit восстанавливается после SIGKILL" t39
run_case 40 "D-07: NOT_SAVED отменяет только новый intent" t40
run_case 41 "D-08: неопределённое изменение маршрута сохраняет snapshot" t41
run_case 42 "D-08: изменение IP/описания извне после снимка" t42
run_case 43 "D-07: старый pending соблюдает backoff новой попытки" t43
run_case 44 "D-08: сохранение WebGUI перед rollback не откатывается" t44
run_case 45 "D-08: частичный ifconfig с ошибкой сохраняет snapshot" t45
run_case 46 "D-08: чужое удаление маршрута не откатывается" t46
run_case 47 "D-08: VIP перед primary не вызывает ложный drift" t47
run_case 48 "D-08: сигнал при ожидании блокировки и чужом XML" t48
run_case 49 "D-08: ошибка чтения routing table сохраняет snapshot" t49
run_case 50 "D-07: cache инвалидируется до ChangePassTool" t50
run_case 51 "D-07: отдельное событие не обходит backoff" t51
run_case 52 "D-07: исправленный контекст после permanent failure" t52
run_case 53 "D-08: пустой маршрут не приписывается автоматически" t53
run_case 54 "D-08: внешняя маска интерфейса не перезаписывается" t54
run_case 55 "D-07: общий путь pending при DNS override" t55
run_case 56 "D-08: внешнее описание интерфейса не перезаписывается" t56
run_case 57 "D-08: замена маршрута между проверкой и удалением сохраняется" t57
run_case 58 "D-08: route удерживает run lock после SIGKILL родителя" t58
run_case 59 "D-08: чужой default через тот же gateway на другом интерфейсе не удаляется" t59
run_case 60 "D-08: собственный маршрут с совпадающей идентичностью откатывается" t60
run_case 61 "D-08: маршрут без журнальной идентичности не удаляется" t61
run_case 62 "O2 (H4): snapshot_init (DHCP+static+VIP) и reconcile_gateway (active/disabled/dhcp/усечённый xml sel)" t62

echo "SUMMARY: PASS=$PASS_COUNT FAIL=$FAIL_COUNT SKIP=$SKIP_COUNT"
[ "$FAIL_COUNT" -eq 0 ]
