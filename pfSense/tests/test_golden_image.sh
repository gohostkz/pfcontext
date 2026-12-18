#!/bin/sh
# Isolated tests of usr/local/sbin/pfcontext-golden-image: everything runs on mocks inside
# one mktemp -d directory; no real pfSense configuration, pkg, locks or power-off is used.
set -u

SCRIPT_DIR=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
# shellcheck source=tests/lib_common.sh
. "$SCRIPT_DIR/lib_common.sh"
REPO_DIR=$(CDPATH='' cd -- "$SCRIPT_DIR/.." && pwd)
GI="$REPO_DIR/usr/local/sbin/pfcontext-golden-image"
MODULES="$REPO_DIR/etc/context.d/modules"
PASS_COUNT=0
FAIL_COUNT=0
SKIP_COUNT=0

PHP_REAL=$(resolve_php_binary_from php php8.3 /opt/pf/php-tools/extracted/usr/bin/php8.3 /opt/pf/php-tools/extracted/usr/bin/php || true)
XML_REAL=$(resolve_xmlstarlet_binary || true)
AWK_REAL=$(command -v awk || true)
if [ -z "$PHP_REAL" ] || [ -z "$XML_REAL" ] || [ -z "$AWK_REAL" ] || [ ! -f "$GI" ]; then
    report_case 0 "Зависимости теста (php, xmlstarlet, awk, скрипт)" FAIL "missing: php=${PHP_REAL:-no} xml=${XML_REAL:-no} awk=${AWK_REAL:-no} gi=$GI"
    echo "SUMMARY: PASS=$PASS_COUNT FAIL=$FAIL_COUNT SKIP=$SKIP_COUNT"
    exit 1
fi

# Cases use separate sandboxes: run up to 4 of them at once (PFCTX_CASE_JOBS=1: one by one).
PFCTX_CASE_JOBS="${PFCTX_CASE_JOBS:-4}"
TMPDIR_ROOT=$(umask 077 && mktemp -d "${TMPDIR:-/tmp}/pfctx_gi.XXXXXX") || exit 1
trap 'rm -rf "${TMPDIR_ROOT:?}"' EXIT
BIN="$TMPDIR_ROOT/bin"
mkdir -p "$BIN"

# Host guard (VM3-b): pfSense files of the host that this suite must never create, remove or modify.
# The listing, the size/mtime/ctime of every path and the entries newer than the suite start are
# compared at the end; a difference is reported as a FAIL instead of a silent host leak. The script
# under test appends /sbin:/usr/sbin:/usr/local/sbin:/usr/local/bin to its PATH (production line 40),
# so every external tool it may call is mocked in $BIN before it runs.
# /tmp/config.cache is deliberately NOT guarded: pfSense itself rewrites it (an open web GUI on a
# public WAN is enough - scanners), so it would fail every run without a test involved.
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

# MOCK_GEN_CHANGE=1: another writer changes config.xml just before an edit that removes a bridge.
cat > "$BIN/xml" <<EOF
#!/bin/sh
if [ "\${MOCK_GEN_CHANGE:-0}" = 1 ] && [ "\$1" = ed ]; then
    case "\$*" in *bridged*) "$XML_REAL" ed -L -s /pfsense/system -t elem -n hostname -v other-writer "\$PFCTX_XML_FILE" ;; esac
fi
exec "$XML_REAL" "\$@"
EOF
printf '#!/bin/sh\nexec "%s" "$@"\n' "$PHP_REAL" > "$BIN/php"
# The script reads the MAC of a bridge member when its role has no spoofmac (golden-image:494) and its
# own PATH adds /sbin:/usr/sbin:/usr/local/sbin:/usr/local/bin: never the host ifconfig, and a fixed MAC
# keeps the "MAC pair does not match" refusals deterministic. Calls are recorded for the audit.
cat > "$BIN/ifconfig" <<'EOF'
#!/bin/sh
echo "ifconfig $*" >> "${MOCK_DIR:-/dev/null}/ifconfig.calls"
case "${1:-}" in
    ""|-l) exit 0 ;;
esac
printf '\tether 02:00:00:00:00:aa\n'
exit 0
EOF
chmod 0755 "$BIN/ifconfig"
# Hash tools of the host by absolute path (pfSense keeps md5/sha256 in /sbin). Read-only wrappers.
t_hash_tools_install "$BIN" || exit 1
cat > "$BIN/pkg" <<'EOF'
#!/bin/sh
echo "$*" >> "$MOCK_DIR/pkg.calls"
[ "${MOCK_PKG_FAIL:-0}" != "1" ] || exit 1
exit 0
EOF
cat > "$BIN/shutdown" <<'EOF'
#!/bin/sh
echo "$*" >> "$MOCK_DIR/shutdown.calls"
{ [ -s "$PFCTX_LOG" ] && echo logfull || echo logempty; ls "$(dirname "$PFCTX_XML_FILE")/backup" | grep -c 'config-' ; } > "$MOCK_DIR/shutdown.state"
find "$TMPDIR" -mindepth 1 -maxdepth 1 \( -name 'pfctx_lock.*' -o -name 'pfctx_gi.*' \) | wc -l | tr -d ' ' > "$MOCK_DIR/shutdown.leftovers"
exit 0
EOF
# ChangePassTool mock: reads the password from stdin (never stores it), writes a new hash and a
# console-style revision like write_config() does.
cat > "$BIN/pfSsh.php" <<'EOF'
#!/bin/sh
pw=$(cat)
echo "${#pw}" >> "$MOCK_DIR/cp.pwlen"
case "${MOCK_CP_MODE:-ok}" in
    fail) echo "Failed to write configuration."; exit 1 ;;
    slow) : > "$MOCK_DIR/cp.started"; sleep 3; exit 1 ;;
esac
[ -n "$pw" ] || exit 1
xml sel -t -v "count(//bridges/bridged)" "$PFCTX_XML_FILE" > "$MOCK_DIR/cp.bridges"
xml sel -t -v "count(//sysctl/item)" "$PFCTX_XML_FILE" > "$MOCK_DIR/cp.items"
xml sel -t -v "count(//virtualip/vip)" "$PFCTX_XML_FILE" > "$MOCK_DIR/cp.vips"
cp "$PFCTX_XML_FILE" "$(dirname "$PFCTX_XML_FILE")/backup/config-cp.xml"
xml ed -L -u "//user[name='admin']/bcrypt-hash" -v '$2y$10$ZZZZZZZZZZZZZZZZZZZZZuK5Rr4mAmKQmTfBu1eQXqJ0nYKPyU2eO' "$PFCTX_XML_FILE" || exit 1
xml ed -L -u "/pfsense/revision/username" -v "(system)" -u "/pfsense/revision/description" -v "password changed" "$PFCTX_XML_FILE" || exit 1
echo "Changing password for 'admin'."
EOF
cat > "$BIN/rm" <<'EOF'
#!/bin/sh
if [ "${MOCK_RM_FAIL:-0}" = "1" ]; then
    for _a in "$@"; do case "$_a" in */config-1796462493.xml|*/system.log.0|*/vtnet0_ip) exit 1 ;; esac; done
fi
exec /bin/rm "$@"
EOF
# Emulate FreeBSD awk (20250804): reject any literal newline in -v / var=val assignments (rc=2).
cat > "$BIN/awk" <<EOF
#!/bin/sh
_nl='
'
_saw_f=0
_mode=opts
for _a in "\$@"; do
    case "\$_mode" in
        need_v)
            case "\$_a" in *"\$_nl"*) printf 'awk: newline in string %s...\n' "\${_a%%"\$_nl"*}" >&2; exit 2 ;; esac
            _mode=opts
            continue ;;
        skip_next)
            _mode=opts
            continue ;;
        opts)
            case "\$_a" in
                --) _mode=after_opts; continue ;;
                -v) _mode=need_v; continue ;;
                -v?*)
                    _v="\${_a#-v}"
                    case "\$_v" in *"\$_nl"*) printf 'awk: newline in string %s...\n' "\${_v%%"\$_nl"*}" >&2; exit 2 ;; esac
                    continue ;;
                -f) _saw_f=1; _mode=skip_next; continue ;;
                -f?*) _saw_f=1; continue ;;
                -F) _mode=skip_next; continue ;;
                -F?*) continue ;;
                -?*) continue ;;
                *)
                    if [ "\$_saw_f" -eq 0 ]; then
                        _mode=files
                        continue
                    fi
                    _mode=files ;;
            esac ;;
        after_opts)
            if [ "\$_saw_f" -eq 0 ]; then
                _mode=files
                continue
            fi
            _mode=files ;;
    esac
    if [ "\$_mode" = files ]; then
        case "\$_a" in
            [A-Za-z_]*=*)
                _k="\${_a%%=*}"
                case "\$_k" in
                    *[!A-Za-z0-9_]*) ;;
                    *) case "\$_a" in *"\$_nl"*) printf 'awk: newline in string %s...\n' "\${_a%%"\$_nl"*}" >&2; exit 2 ;; esac ;;
                esac ;;
        esac
    fi
done
exec "$AWK_REAL" "\$@"
EOF
chmod 755 "$BIN/rm" "$BIN/awk" "$BIN/xml" "$BIN/php" "$BIN/pkg" "$BIN/shutdown" "$BIN/pfSsh.php"

OLD_HASH='$2y$10$abcdefghijklmnopqrstuuK5Rr4mAmKQmTfBu1eQXqJ0nYKPyU2eO'
CRT_B64=$(printf '%s' "-----BEGIN CERTIFICATE-----TESTCRT-----END CERTIFICATE-----" | base64 | tr -d '\n')

# Write a prepared-template config.xml. Args: $1 - file. Returns: 0.
mk_conf() {
    cat > "$1" <<EOF
<?xml version="1.0"?>
<pfsense>
  <system>
    <user>
      <name>admin</name>
      <bcrypt-hash>${OLD_HASH}</bcrypt-hash>
      <authorizedkeys>c3NoLWtleQ==</authorizedkeys>
      <uid>0</uid>
    </user>
    <webgui><ssl-certref>abc123</ssl-certref></webgui>
  </system>
  <interfaces><wan><if>vtnet0</if></wan><lan><if>vtnet1</if></lan></interfaces>
  <snmpd><rocommunity>secretcomm</rocommunity></snmpd>
  <revision><time>1</time><description>admin@10.0.0.1 (Local Database)</description><username>admin@10.0.0.1</username></revision>
  <cert><refid>abc123</refid><descr><![CDATA[GUI default (5f1)]]></descr><crt>${CRT_B64}</crt><prv>PRIVATEKEYVALUE</prv></cert>
</pfsense>
EOF
}

# Build a sandbox of a freshly installed template and export the PFCTX_* overrides.
# Args: $1 - name. Sets S, OUT. Returns: 0.
mk_sandbox() {
    S="$TMPDIR_ROOT/$1"
    mkdir -p "$S/state" "$S/ev" "$S/ssh" "$S/root/.ssh" "$S/conf/backup" "$S/run" "$S/tmp" "$S/mock" "$S/vardb"
    OUT="$TMPDIR_ROOT/$1.out"
    mk_conf "$S/conf/config.xml"
    # The wrapper is called by path: PATH gets $BIN only below, so a host without `xml` in PATH works too.
    _crt=$("$BIN/xml" sel -t -v "/pfsense/cert[refid='abc123']/crt" "$S/conf/config.xml")
    printf '%s' "$_crt" | sha256sum | awk '{print $1}' > "$S/state/webgui.cert.installed"
    : > "$S/state/sshkeys.installed"
    : > "$S/run/hold"
    : > "$S/cp"
    echo ssh > "$S/root/.ssh/authorized_keys"
    echo history > "$S/root/.history"
    echo history > "$S/root/.sh_history"
    : > "$S/state/firstboot"
    : > "$S/state/net.pid"
    : > "$S/ev/ev.1"
    : > "$S/ev/failed.2"
    : > "$S/run/ap"
    : > "$S/run/dp"
    echo oldlog > "$S/log"
    echo keep > "$S/conf/backup/config-1.xml"
    echo other > "$S/other.log"
    mkdir -p "$S/logs/nginx"
    for _lf in system.log auth.log filter.log userlog utx.log utx.lastlogin nginx/nginx.log nginx/access.log; do
        echo "template-trace" > "$S/logs/$_lf"
    done
    echo old > "$S/logs/system.log.0"
    echo old > "$S/logs/filter.log.1.bz2"
    echo old > "$S/log.0"
    echo notalog > "$S/logs/dmesg.boot"
    echo cache > "$S/conf/backup/backup.cache"
    echo old > "$S/conf/backup/config-1796462493.xml"
    echo old > "$S/conf/backup/config.xml.2026-12-05_09-41-04.549"
    export PATH="$BIN:$PATH" MOCK_DIR="$S/mock" TMPDIR="$S/tmp"
    export PFCTX_MODULES_DIR="$MODULES" PFCTX_STATE_DIR="$S/state" PFCTX_XML_FILE="$S/conf/config.xml"
    export PFCTX_VARDB_DIR="$S/vardb" PFCTX_RULES_DEBUG_OLD="$S/conf/rules.debug.old" PFCTX_VIP_PENDING_FILE="$S/run/vp" PFCTX_VIP_FILTER_FILE="$S/run/vf"
    export PFCTX_LOG="$S/log" PFCTX_LOG_DIR="$S/logs" PFCTX_EVENT_DIR="$S/ev" PFCTX_SSH_DIR="$S/ssh" PFCTX_CERT_HOLD="$S/run/hold"
    export PFCTX_RUN_LOCK="$S/run/l1" PFCTX_RESIZE_LOCK="$S/run/l2" PFCTX_CONFIG_LOCK="$S/run/cl"
    export PFCTX_ROOT_HOME="$S/root" PFCTX_PKG_BUSY_FILE="$S/run/busy" PFCTX_GI_ALLOW_NONROOT=1
    export PFCTX_APPLY_PENDING_FILE="$S/run/ap" PFCTX_DNS_PENDING_FILE="$S/run/dp" PFCTX_CHANGEPASS="$S/cp"
    export PFCTX_CERT_STATE="$S/state/webgui.cert.installed" PFCTX_SSHKEY_STATE="$S/state/sshkeys.installed"
    export PFCTX_FIRSTBOOT_FLAG="$S/state/firstboot" PFCTX_LOGLEVEL_FILE="$S/state/loglevel"
    # Paths the audited modules read (iface-remap.sh: PFCTX_CONFIG_XML/PFCTX_BACKUP_DIR;
    # net-state/reload-iface: PFCTX_RESOLV_CONF). The golden image sources only lock.sh and sync-conf.sh,
    # so nothing reads them today; they are pinned to the sandbox so a later module cannot reach the host.
    export PFCTX_CONFIG_XML="$S/conf/config.xml" PFCTX_BACKUP_DIR="$S/conf/backup" PFCTX_RESOLV_CONF="$S/resolv.conf"
    # sync-conf.sh removes a stale config cache after an atomic replace: keep it in the sandbox.
    export PFCTX_CONFIG_CACHE="$S/run/config.cache" PFCTX_VAR_ETC_DIR="$S/var_etc"
    : > "$S/resolv.conf"
    mkdir -p "$S/var_etc"
}

# Run the script with arguments. Sets RC; output in $OUT. Args: script arguments.
gi() {
    RC=0
    sh "$GI" "$@" > "$OUT" 2>&1 < /dev/null || RC=$?
}

# Checksum of every file of the sandbox that a read-only run must not change.
tree_sum() {
    (cd "$S" && find . -type f ! -path './tmp/*' ! -path './mock/*' | sort | while read -r _f; do
        printf '%s %s\n' "$_f" "$(md5sum < "$_f" | awk '{print $1}')"
    done | md5sum | awk '{print $1}')
}

admin_hash() { xml sel -t -v "//user[name='admin']/bcrypt-hash" "$S/conf/config.xml"; }
file_mode() { stat -c '%a' "$1" 2>/dev/null || stat -f '%Lp' "$1" 2>/dev/null; }

# ---------------------------------------------------------------- 1
t1() {
    mk_sandbox t1
    _before=$(tree_sum)
    gi
    [ "$RC" -eq 0 ] && grep -q 'Usage:' "$OUT" && grep -q -- '--all' "$OUT" && grep -q 'admin password' "$OUT" && grep -q 'power' "$OUT" || return 1
    for _a in -h --help; do
        gi "$_a"
        [ "$RC" -eq 0 ] && grep -q 'Usage:' "$OUT" || return 1
    done
    [ "$_before" = "$(tree_sum)" ]
}

# ---------------------------------------------------------------- 2
t2() {
    mk_sandbox t2
    gi --bogus; [ "$RC" -eq 2 ] || return 1
    gi --check --all; [ "$RC" -eq 2 ] || return 1
    gi --check --yes; [ "$RC" -eq 2 ] || return 1
    gi --verify-clone --dry-run; [ "$RC" -eq 2 ] || return 1
    gi --yes; [ "$RC" -eq 2 ] || return 1
    gi --all extra; [ "$RC" -eq 2 ] || return 1
    gi --reset-admin-password; [ "$RC" -eq 2 ] || return 1
    [ ! -e "$S/mock/shutdown.calls" ] && grep -q 'unknown argument' "$OUT"
}

# ---------------------------------------------------------------- 3
t3() {
    mk_sandbox t3
    _before=$(tree_sum)
    gi --check
    [ "$RC" -eq 0 ] && grep -q 'Ready' "$OUT" && grep -q 'replaces the admin password' "$OUT" \
        && ! grep -Eq 'secretcomm|PRIVATEKEYVALUE' "$OUT" || return 1
    [ "$_before" = "$(tree_sum)" ] && [ ! -e "$S/mock/pkg.calls" ] && [ ! -e "$S/mock/shutdown.calls" ]
}

# ---------------------------------------------------------------- 4
t4() {
    mk_sandbox t4
    rm -f "$S/run/hold"
    gi --check
    [ "$RC" -eq 1 ] && grep -q 'reinstall the package' "$OUT" && grep -q 'rebooted after the installation' "$OUT" || return 1
    mk_sandbox t4b
    printf 'deadbeef\n' > "$S/state/webgui.cert.installed"
    gi --check
    [ "$RC" -eq 1 ] && grep -q 'differs from the one recorded' "$OUT" || return 1
    mk_sandbox t4c
    rm -f "$S/state/webgui.cert.installed"
    gi --check
    [ "$RC" -eq 1 ] && grep -q 'no web GUI certificate record' "$OUT" || return 1
    mk_sandbox t4e
    rm -f "$S/run/hold"
    ln -s "$S/state/firstboot" "$S/run/hold"
    gi --check
    [ "$RC" -eq 1 ] && grep -q 'installation marker' "$OUT" || return 1
    mk_sandbox t4d
    rm -f "$S/state/sshkeys.installed"
    gi --check
    [ "$RC" -eq 1 ] && grep -q 'no SSH host key record' "$OUT"
}

# ---------------------------------------------------------------- 5
t5() {
    mk_sandbox t5
    xml ed -L -u "/pfsense/cert/descr" -v "My own certificate" "$S/conf/config.xml"
    gi --check
    [ "$RC" -eq 1 ] && grep -q "not a pfSense 'GUI default'" "$OUT" || return 1
    # SSH: a recorded key must match; the placeholder "unknown" and a changed key are refused.
    mk_sandbox t5b
    printf 'ssh-ed25519 AAAA host\n' > "$S/ssh/ssh_host_ed25519_key.pub"
    printf 'ed25519 %s\n' "$(sha256sum < "$S/ssh/ssh_host_ed25519_key.pub" | awk '{print $1}')" > "$S/state/sshkeys.installed"
    gi --check
    [ "$RC" -eq 0 ] && grep -q '1 recorded' "$OUT" || return 1
    printf 'ssh-ed25519 BBBB other\n' > "$S/ssh/ssh_host_ed25519_key.pub"
    gi --check
    [ "$RC" -eq 1 ] && grep -q 'SSH host keys differ' "$OUT" || return 1
    printf 'ed25519 unknown\n' > "$S/state/sshkeys.installed"
    gi --check
    [ "$RC" -eq 1 ] && grep -q 'SSH host keys differ' "$OUT" || return 1
    # a damaged record without a checksum, without a final newline, is refused as well
    printf 'rsa' > "$S/state/sshkeys.installed"
    gi --check
    [ "$RC" -eq 1 ] && grep -q 'SSH host keys differ' "$OUT"
}

# ---------------------------------------------------------------- 6
# Secrets and extra accounts are only reported, by XML path, never by value, and never removed.
t6() {
    _n=0
    for _case in \
        "openvpn|<openvpn><openvpn-server><shared_key>SECRETVAL1</shared_key></openvpn-server></openvpn>|/pfsense/openvpn/openvpn-server/shared_key" \
        "ldap|<system2><authserver><ldap_bindpw>SECRETVAL2</ldap_bindpw></authserver></system2>|ldap_bindpw" \
        "ipsec|<ipsec><phase1><pre-shared-key>SECRETVAL3</pre-shared-key></phase1></ipsec>|pre-shared-key" \
        "wg|<installedpackages><wireguard><privatekey>SECRETVAL4</privatekey></wireguard></installedpackages>|privatekey" \
        "apikey|<apikeys><item><key>SECRETVAL5</key></item></apikeys>|/pfsense/apikeys" \
        "ca|<ca><refid>x</refid><descr>CA</descr></ca>|/pfsense/ca" \
        "autobackup|<installedpackages><autoconfigbackup><encryption_password>SECRETVAL6</encryption_password></autoconfigbackup></installedpackages>|encryption_password" \
        "ovpn|<openvpn><openvpn-client><auth_pass>SECRETVAL7</auth_pass></openvpn-client></openvpn>|auth_pass" \
        "proxy|<system2><proxypass>SECRETVAL8</proxypass></system2>|proxypass" \
        "snmp|<snmpd><enable/></snmpd>|SNMP is enabled"; do
        _n=$((_n + 1))
        mk_sandbox "t6_$_n"
        _frag=${_case#*|}; _frag=${_frag%|*}; _want=${_case##*|}
        sed "s|</pfsense>|${_frag}</pfsense>|" "$S/conf/config.xml" > "$S/conf/new.xml" && mv "$S/conf/new.xml" "$S/conf/config.xml"
        _before=$(tree_sum)
        gi --check
        [ "$RC" -eq 1 ] && grep -q -- "$_want" "$OUT" && ! grep -q 'SECRETVAL' "$OUT" || return 1
        gi --all --yes --keep-admin-password
        [ "$RC" -eq 1 ] && [ "$_before" = "$(tree_sum)" ] && [ ! -e "$S/mock/shutdown.calls" ] || return 1
    done
    # An extra user and an extra certificate are refused too.
    mk_sandbox t6_user
    sed "s|</system>|<user><name>bob</name><bcrypt-hash>x</bcrypt-hash></user></system>|" "$S/conf/config.xml" > "$S/conf/new.xml" && mv "$S/conf/new.xml" "$S/conf/config.xml"
    gi --check
    [ "$RC" -eq 1 ] && grep -q 'besides admin' "$OUT" || return 1
    mk_sandbox t6_cert
    sed "s|</pfsense>|<cert><refid>zzz</refid><descr>other</descr><crt>QQ</crt></cert></pfsense>|" "$S/conf/config.xml" > "$S/conf/new.xml" && mv "$S/conf/new.xml" "$S/conf/config.xml"
    gi --check
    [ "$RC" -eq 1 ] && grep -q 'pfsense/cert\[' "$OUT"
}

# ---------------------------------------------------------------- 7
# --check: ChangePassTool dependencies are required only when the password is replaced.
t7() {
    mk_sandbox t7
    rm -f "$S/cp"
    gi --check
    [ "$RC" -eq 1 ] && grep -q 'is not readable (needed to replace the admin password)' "$OUT" || return 1
    gi --all --dry-run
    [ "$RC" -eq 1 ] || return 1
    gi --all --dry-run --keep-admin-password
    [ "$RC" -eq 0 ] && grep -q 'dry-run' "$OUT" && grep -q 'password is kept' "$OUT" || return 1
    # an invalid admin hash is refused only when the password is kept
    mk_sandbox t7b
    xml ed -L -u "//user[name='admin']/bcrypt-hash" -v "plain" "$S/conf/config.xml"
    gi --all --dry-run --keep-admin-password
    [ "$RC" -eq 1 ] && grep -q 'bcrypt-hash is missing or invalid' "$OUT" || return 1
    gi --all --dry-run
    [ "$RC" -eq 0 ]
}

# ---------------------------------------------------------------- 8
t8() {
    mk_sandbox t8
    _before=$(tree_sum)
    gi --all --dry-run
    [ "$RC" -eq 0 ] && grep -q 'WARNING: admin password will be replaced with an unstored random password (irreversible)' "$OUT" \
        && grep -q 'PASSWORD, PASSWORD_ROOT, or SSH_PUBLIC_KEY' "$OUT" && grep -q 'nothing was changed' "$OUT" || return 1
    [ "$_before" = "$(tree_sum)" ] && [ ! -e "$S/mock/cp.pwlen" ] && [ ! -e "$S/run/l1" ] && [ ! -e "$S/mock/shutdown.calls" ] || return 1
    gi --all --dry-run --no-poweroff
    [ "$RC" -eq 0 ] && grep -q 'stays running' "$OUT"
}

# ---------------------------------------------------------------- 9
# Without a terminal and without --yes nothing is changed; with a terminal the phrase is required.
t9() {
    mk_sandbox t9
    _before=$(tree_sum)
    gi --all
    [ "$RC" -eq 1 ] && grep -q 'no terminal: add --yes' "$OUT" && [ "$_before" = "$(tree_sum)" ] || return 1
    RC=0
    printf 'yes\n' | PFCTX_GI_ASSUME_TTY=1 sh "$GI" --all > "$OUT" 2>&1 || RC=$?
    [ "$RC" -eq 1 ] && grep -q 'Type RESET' "$OUT" && grep -q 'not confirmed' "$OUT" && [ "$_before" = "$(tree_sum)" ] || return 1
    RC=0
    printf 'RESET\n' | PFCTX_GI_ASSUME_TTY=1 sh "$GI" --all --no-poweroff > "$OUT" 2>&1 || RC=$?
    [ "$RC" -eq 0 ] && [ "$(admin_hash)" != "$OLD_HASH" ] || return 1
    mk_sandbox t9b
    RC=0
    printf 'RESET\n' | PFCTX_GI_ASSUME_TTY=1 sh "$GI" --all --keep-admin-password > "$OUT" 2>&1 || RC=$?
    [ "$RC" -eq 1 ] && grep -q 'Type YES' "$OUT" || return 1
    RC=0
    printf 'YES\n' | PFCTX_GI_ASSUME_TTY=1 sh "$GI" --all --keep-admin-password --no-poweroff > "$OUT" 2>&1 || RC=$?
    [ "$RC" -eq 0 ] && [ "$(admin_hash)" = "$OLD_HASH" ]
}

# ---------------------------------------------------------------- 10
# The default --all: password replaced, config.xml sanitized, one-time state cleaned, manifest written.
t10() {
    mk_sandbox t10
    gi --all --yes --no-poweroff
    [ "$RC" -eq 0 ] || return 1
    _new=$(admin_hash)
    [ "$_new" != "$OLD_HASH" ] && printf '%s\n' "$_new" | grep -Eq '^[$]2y[$]10[$]' || return 1
    [ "$(cat "$S/mock/cp.pwlen")" = "48" ] || return 1
    [ "$(xml sel -t -v 'count(//authorizedkeys)' "$S/conf/config.xml")" = "0" ] \
        && [ "$(xml sel -t -v '/pfsense/revision/username' "$S/conf/config.xml")" = "pfcontext-golden-image" ] \
        && [ "$(xml sel -t -v '/pfsense/revision/description' "$S/conf/config.xml")" = "pfcontext-golden-image" ] \
        && [ "$(xml sel -t -v '/pfsense/snmpd/rocommunity' "$S/conf/config.xml")" = "public" ] || return 1
    # the rest of config.xml is kept
    [ "$(xml sel -t -v '/pfsense/interfaces/wan/if' "$S/conf/config.xml")" = "vtnet0" ] \
        && [ "$(xml sel -t -v '/pfsense/cert/prv' "$S/conf/config.xml")" = "PRIVATEKEYVALUE" ] || return 1
    for _gone in "$S/root/.ssh/authorized_keys" "$S/state/firstboot" "$S/state/net.pid" "$S/ev/ev.1" "$S/ev/failed.2" \
        "$S/run/ap" "$S/run/dp" "$S/root/.history" "$S/root/.sh_history"; do
        [ ! -e "$_gone" ] || return 1
    done
    [ ! -s "$S/log" ] || return 1
    grep -q '^clean -a -y$' "$S/mock/pkg.calls" || return 1
    # kept: records, hold, locks, backups, unrelated logs
    [ -f "$S/state/webgui.cert.installed" ] && [ -f "$S/state/sshkeys.installed" ] && [ -e "$S/run/hold" ] \
        && [ -f "$S/run/l1" ] && [ -f "$S/run/l2" ] && [ "$(cat "$S/conf/backup/config-1.xml")" = "keep" ] \
        && [ "$(cat "$S/other.log")" = "other" ] || return 1
    # manifest: 0600, no secrets
    _m="$S/state/golden-image.manifest"
    [ -f "$_m" ] && [ "$(file_mode "$_m")" = "600" ] \
        && grep -q '^version=' "$_m" && grep -q '^cert_sha256=[0-9a-f]\{64\}$' "$_m" \
        && grep -q '^admin_password_reset=yes$' "$_m" && grep -q '^ssh_keys_count=0$' "$_m" \
        && ! grep -Eq 'PRIVATEKEYVALUE|2y|BEGIN' "$_m" || return 1
    [ ! -e "$S/mock/shutdown.calls" ] && grep -q 'NOT powered off' "$OUT" || return 1
    [ -z "$(find "$S/tmp" -mindepth 1 2>/dev/null)" ]
}

# ---------------------------------------------------------------- 11
# --all powers the VM off once, after the locks and the temporary directory were released.
t11() {
    mk_sandbox t11
    gi --all --yes
    [ "$RC" -eq 0 ] && [ "$(cat "$S/mock/shutdown.calls")" = "-p now" ] && [ "$(cat "$S/mock/shutdown.leftovers")" = "0" ] || return 1
    grep -q 'Powering off' "$OUT"
}

# ---------------------------------------------------------------- 12
t12() {
    mk_sandbox t12
    gi --all --yes --keep-admin-password --no-poweroff
    [ "$RC" -eq 0 ] && [ "$(admin_hash)" = "$OLD_HASH" ] && [ ! -e "$S/mock/cp.pwlen" ] \
        && grep -q '^admin_password_reset=no$' "$S/state/golden-image.manifest" || return 1
    [ "$(xml sel -t -v 'count(//authorizedkeys)' "$S/conf/config.xml")" = "0" ] && [ ! -e "$S/root/.ssh/authorized_keys" ]
}

# ---------------------------------------------------------------- 13
# A repeated run is idempotent: config.xml is not rewritten, the manifest is replaced.
t13() {
    mk_sandbox t13
    gi --all --yes --keep-admin-password --no-poweroff
    [ "$RC" -eq 0 ] || return 1
    _cfg=$(md5sum < "$S/conf/config.xml" | awk '{print $1}')
    _man=$(cat "$S/state/golden-image.manifest")
    gi --all --yes --keep-admin-password --no-poweroff
    [ "$RC" -eq 0 ] && grep -q 'already clean' "$OUT" && [ "$_cfg" = "$(md5sum < "$S/conf/config.xml" | awk '{print $1}')" ] || return 1
    gi --check
    [ "$RC" -eq 0 ] || return 1
    # a second default run replaces the password again; the revision written by ChangePassTool is anonymized again
    gi --all --yes --no-poweroff
    [ "$RC" -eq 0 ] && grep -q '^admin_password_reset=yes$' "$S/state/golden-image.manifest" && [ -n "$_man" ] \
        && [ "$(admin_hash)" != "$OLD_HASH" ] \
        && [ "$(xml sel -t -v '/pfsense/revision/username' "$S/conf/config.xml")" = "pfcontext-golden-image" ]
}

# ---------------------------------------------------------------- 14
# ChangePassTool fails: nothing else is touched and the old password stays.
t14() {
    mk_sandbox t14
    _hash_cfg=$(md5sum < "$S/conf/config.xml" | awk '{print $1}')
    MOCK_CP_MODE=fail
    export MOCK_CP_MODE
    gi --all --yes
    [ "$RC" -eq 1 ] && grep -q 'ChangePassTool failed' "$OUT" && ! grep -q 'already replaced' "$OUT" || return 1
    [ "$_hash_cfg" = "$(md5sum < "$S/conf/config.xml" | awk '{print $1}')" ] && [ -e "$S/state/firstboot" ] \
        && [ -e "$S/root/.ssh/authorized_keys" ] && [ ! -e "$S/state/golden-image.manifest" ] && [ ! -e "$S/mock/shutdown.calls" ] || return 1
    # locks are released: the same locks can be taken again
    ( . "$MODULES/lock.sh"; pfctx_flock_acquire "$S/run/l1" 0 9 _t 0644 && pfctx_flock_acquire "$S/run/l2" 0 7 _u 0644 ) || return 1
    [ -z "$(find "$S/tmp" -mindepth 1 -maxdepth 1 -name 'pfctx_gi.*' 2>/dev/null)" ]
}

# ---------------------------------------------------------------- 15
# The config.xml commit fails after the password was replaced: the operator is told how to continue.
t15() {
    mk_sandbox t15
    export PFCTX_CONFIG_LOCK="$S/no-such-dir/config.lock"
    gi --all --yes
    [ "$RC" -eq 1 ] && grep -q 'config.xml update failed' "$OUT" && grep -q 'already replaced' "$OUT" \
        && grep -q -- '--all --keep-admin-password' "$OUT" || return 1
    [ "$(xml sel -t -v 'count(//authorizedkeys)' "$S/conf/config.xml")" = "1" ] && [ -e "$S/state/firstboot" ] \
        && [ ! -e "$S/state/golden-image.manifest" ] && [ ! -e "$S/mock/shutdown.calls" ] || return 1
    # --no-poweroff is repeated in the hint when it was given
    mk_sandbox t15b
    export PFCTX_CONFIG_LOCK="$S/no-such-dir/config.lock"
    gi --all --yes --no-poweroff
    [ "$RC" -eq 1 ] && grep -q -- '--all --keep-admin-password --no-poweroff' "$OUT"
}

# ---------------------------------------------------------------- 16
# Busy run lock, resize lock or package transaction: exit 75/1 and nothing is changed.
# The holder stays locked until the test kills it (upper bound 120 s); exec sleep leaves no
# child sleep holding the lock descriptor after the kill.
t16_hp=""
t16_cleanup() {
    if [ -n "${t16_hp:-}" ]; then
        kill "$t16_hp" 2>/dev/null || true
        wait "$t16_hp" 2>/dev/null || true
        t16_hp=""
    fi
}
t16_start_holder() {
    # Args: lock file, fd, ready marker. Returns: 0 once the lock is held.
    ( . "$MODULES/lock.sh"
      pfctx_flock_acquire "$1" 0 "$2" _hold 0644 || exit 1
      : > "$3"
      exec sleep 120 ) &
    t16_hp=$!
    _w=0
    while [ ! -e "$3" ] && [ "$_w" -lt 100 ]; do _w=$((_w + 1)); sleep 0.1 2>/dev/null || sleep 1; done
    [ -e "$3" ]
}
t16_stop_holder() {
    t16_cleanup
}
t16() {
    trap 't16_cleanup' EXIT
    mk_sandbox t16
    t16_start_holder "$S/run/l1" 9 "$S/mock/held" || return 1
    # Taken after the holder created its lock file: only what the refused run itself changes counts.
    _before=$(tree_sum)
    gi --all --yes --keep-admin-password
    _rc_run=$RC
    _after=$(tree_sum)
    t16_stop_holder
    [ "$_rc_run" -eq 75 ] && grep -q 'run lock' "$OUT" && [ "$_before" = "$_after" ] || return 1
    mk_sandbox t16b
    t16_start_holder "$S/run/l2" 7 "$S/mock/held" || return 1
    # The refused run takes and releases the run lock first, which creates its (empty) file: not a state change.
    : > "$S/run/l1"
    _before=$(tree_sum)
    gi --all --yes --keep-admin-password
    _rc_rs=$RC
    _after=$(tree_sum)
    t16_stop_holder
    [ "$_rc_rs" -eq 75 ] && grep -q 'resize lock' "$OUT" && [ -e "$S/state/firstboot" ] && [ "$(admin_hash)" = "$OLD_HASH" ] \
        && [ "$_before" = "$_after" ] || return 1
    # the run lock taken first was released again
    ( . "$MODULES/lock.sh"; pfctx_flock_acquire "$S/run/l1" 0 9 _t 0644 ) || return 1
    # a live package transaction refuses too
    mk_sandbox t16c
    printf 'created_at=%s\n' "$(date +%s)" > "$S/run/busy"
    _before=$(tree_sum)
    gi --all --yes --keep-admin-password
    [ "$RC" -eq 1 ] && grep -q 'package transaction' "$OUT" && [ ! -e "$S/mock/shutdown.calls" ] && [ -e "$S/state/firstboot" ] \
        && [ ! -e "$S/mock/cp.pwlen" ] && [ "$_before" = "$(tree_sum)" ]
}

# ---------------------------------------------------------------- 17
# Symlinks are never followed or removed.
t17() {
    mk_sandbox t17
    rm -f "$S/root/.history" "$S/root/.ssh/authorized_keys"
    echo target > "$S/target.txt"
    ln -s "$S/target.txt" "$S/root/.history"
    ln -s "$S/target.txt" "$S/root/.ssh/authorized_keys"
    ln -s "$S/target.txt" "$S/ev/ev.9"
    gi --all --yes --keep-admin-password --no-poweroff
    [ "$RC" -eq 0 ] && [ -L "$S/root/.history" ] && [ -L "$S/root/.ssh/authorized_keys" ] && [ -L "$S/ev/ev.9" ] \
        && [ "$(cat "$S/target.txt")" = "target" ] && grep -q 'skipped symlink' "$OUT"
}

# ---------------------------------------------------------------- 18
# A failing pkg clean is only a warning; the log symlink is not truncated.
t18() {
    mk_sandbox t18
    export MOCK_PKG_FAIL=1
    gi --all --yes --keep-admin-password --no-poweroff
    [ "$RC" -eq 0 ] && grep -q 'pkg clean -a -y failed' "$OUT" || return 1
    mk_sandbox t18b
    echo logtarget > "$S/logtarget"
    rm -f "$S/log"
    ln -s "$S/logtarget" "$S/log"
    gi --all --yes --keep-admin-password --no-poweroff
    [ "$RC" -eq 0 ] && [ "$(cat "$S/logtarget")" = "logtarget" ] && [ -L "$S/log" ] && grep -q 'skipped symlink' "$OUT"
}

# ---------------------------------------------------------------- 19
# SIGTERM during the password step: exit 130, locks and the temporary directory are released.
t19() {
    mk_sandbox t19
    MOCK_CP_MODE=slow
    export MOCK_CP_MODE
    sh "$GI" --all --yes > "$OUT" 2>&1 < /dev/null &
    _gp=$!
    _w=0
    while [ ! -e "$S/mock/cp.started" ] && [ "$_w" -lt 100 ]; do _w=$((_w + 1)); sleep 0.1 2>/dev/null || sleep 1; done
    [ -e "$S/mock/cp.started" ] || { kill "$_gp" 2>/dev/null; return 1; }
    kill -TERM "$_gp"
    RC=0
    wait "$_gp" || RC=$?
    [ "$RC" -eq 130 ] || return 1
    [ -z "$(find "$S/tmp" -mindepth 1 -maxdepth 1 -name 'pfctx_gi.*' 2>/dev/null)" ] && [ ! -e "$S/mock/shutdown.calls" ] || return 1
    ( . "$MODULES/lock.sh"; pfctx_flock_acquire "$S/run/l1" 0 9 _t 0644 && pfctx_flock_acquire "$S/run/l2" 0 7 _u 0644 )
}

# ---------------------------------------------------------------- 20
# --verify-clone: refuses the template, accepts a clone whose certificate and keys were replaced.
t20() {
    mk_sandbox t20
    printf 'ssh-ed25519 AAAA host\n' > "$S/ssh/ssh_host_ed25519_key.pub"
    printf 'ed25519 %s\n' "$(sha256sum < "$S/ssh/ssh_host_ed25519_key.pub" | awk '{print $1}')" > "$S/state/sshkeys.installed"
    gi --all --yes --no-poweroff
    [ "$RC" -eq 0 ] && grep -q '^ssh_ed25519_sha256=' "$S/state/golden-image.manifest" && grep -q '^ssh_keys_count=1$' "$S/state/golden-image.manifest" || return 1
    cp "$S/conf/config.xml" "$S/conf/template.xml"
    # on the template itself the certificate and the keys are the same: refused
    gi --verify-clone
    [ "$RC" -eq 1 ] && grep -q 'same as in the template' "$OUT" || return 1
    # the clone: records and hold gone, new certificate and key, firstboot present
    rm -f "$S/state/webgui.cert.installed" "$S/state/sshkeys.installed" "$S/run/hold"
    xml ed -L -u "/pfsense/cert/crt" -v "TkVXQ0VSVA==" "$S/conf/config.xml"
    printf 'ssh-ed25519 CCCC newhost\n' > "$S/ssh/ssh_host_ed25519_key.pub"
    : > "$S/state/firstboot"
    _before=$(tree_sum)
    gi --verify-clone
    [ "$RC" -eq 0 ] && grep -q 'certificate differs from the template' "$OUT" && grep -q 'key ed25519 differs' "$OUT" \
        && grep -q 'needs PASSWORD, PASSWORD_ROOT or SSH_PUBLIC_KEY' "$OUT" && [ "$_before" = "$(tree_sum)" ] || return 1
    # failures: a failed event, a duplicated role, a missing manifest, the record still present
    : > "$S/ev/failed.1.0"
    gi --verify-clone; [ "$RC" -eq 1 ] && grep -q 'failed, retried or running event' "$OUT" || return 1
    rm -f "$S/ev/failed.1.0"
    : > "$S/ev/resize.failed.3.0"
    gi --verify-clone; [ "$RC" -eq 1 ] && grep -q 'failed, retried or running event' "$OUT" || return 1
    rm -f "$S/ev/resize.failed.3.0"
    cp "$S/state/golden-image.manifest" "$S/manifest.keep"
    grep -v '^cert_sha256=' "$S/manifest.keep" > "$S/state/golden-image.manifest"
    gi --verify-clone; [ "$RC" -eq 1 ] && grep -q 'manifest has no certificate checksum' "$OUT" || return 1
    cp "$S/manifest.keep" "$S/state/golden-image.manifest"
    xml ed -L -s /pfsense/interfaces -t elem -n wan -v "" "$S/conf/config.xml"
    gi --verify-clone; [ "$RC" -eq 1 ] && grep -q 'duplicated interface role: wan' "$OUT" || return 1
    cp "$S/conf/template.xml" "$S/conf/config.xml"
    xml ed -L -u "/pfsense/cert/crt" -v "TkVXQ0VSVA==" "$S/conf/config.xml"
    : > "$S/state/webgui.cert.installed"
    gi --verify-clone; [ "$RC" -eq 1 ] && grep -q 'replacement is not finished' "$OUT" || return 1
    rm -f "$S/state/webgui.cert.installed" "$S/state/golden-image.manifest"
    gi --verify-clone; [ "$RC" -eq 1 ] && grep -q 'manifest' "$OUT"
}

# ---------------------------------------------------------------- 21
# The script never uses eval, the shared modules are not duplicated, and the syntax is portable.
t21() {
    ! grep -v '^[[:space:]]*#' "$GI" | grep -Eq '(^|[^A-Za-z_])eval[[:space:]]' || return 1
    sh -n "$GI" || return 1
    if command -v dash >/dev/null 2>&1; then dash -n "$GI" || return 1; fi
    if command -v shellcheck >/dev/null 2>&1; then shellcheck -s sh "$GI" || return 1; fi
    # the commit helper of sync-conf.sh does not run its synchronization body for this script name
    grep -q 'iface-remap.sh|pfcontext-golden-image) return 0' "$MODULES/sync-conf.sh" || return 1
    # the script is a regular executable file with a shebang
    [ -x "$GI" ] && [ ! -L "$GI" ] && head -n 1 "$GI" | grep -q '^#!/bin/sh$'
}

# ---------------------------------------------------------------- 22
# 0.5.02: --all removes addresses, MAC spoofing, gateways, static routes and DNS servers of
# physical roles in the same commit; the roles themselves and virtual devices stay.
t22() {
    mk_sandbox t22
    xml ed -L \
        -s "//interfaces/wan" -t elem -n ipaddr -v "109.248.231.28" \
        -s "//interfaces/wan" -t elem -n subnet -v "24" \
        -s "//interfaces/wan" -t elem -n gateway -v "WANGW" \
        -s "//interfaces/wan" -t elem -n spoofmac -v "02:00:2e:08:4f:83" \
        -s "//interfaces/wan" -t elem -n ipaddrv6 -v "dhcp6" \
        -s "//interfaces/wan" -t elem -n descr -v "WAN" \
        -s "//interfaces/lan" -t elem -n ipaddr -v "192.168.1.1" \
        -s "//interfaces/lan" -t elem -n subnet -v "24" \
        -s "//interfaces/lan" -t elem -n enable -v "" \
        -s "/pfsense" -t elem -n vlanif -v "" \
        -s "//interfaces" -t elem -n opt1 -v "" \
        -s "//interfaces/opt1" -t elem -n if -v "vtnet0.10" \
        -s "//interfaces/opt1" -t elem -n ipaddr -v "10.10.0.1" \
        -s "/pfsense" -t elem -n gateways -v "" \
        -s "//gateways" -t elem -n gateway_item -v "" \
        -s "//gateways/gateway_item" -t elem -n name -v "WANGW" \
        -s "//gateways" -t elem -n defaultgw4 -v "WANGW" \
        -s "/pfsense" -t elem -n staticroutes -v "" \
        -s "//staticroutes" -t elem -n route -v "" \
        -s "//system" -t elem -n dnsserver -v "9.9.9.9" \
        "$S/conf/config.xml"
    gi --check
    [ "$RC" -eq 0 ] && grep -q 'interface addresses, MAC spoofing, gateways, static routes and DNS servers will be removed' "$OUT" || return 1
    gi --all --yes --no-poweroff
    [ "$RC" -eq 0 ] || return 1
    _x="$S/conf/config.xml"
    [ "$(xml sel -t -v "count(//interfaces/wan/*[self::ipaddr or self::subnet or self::gateway or self::ipaddrv6 or self::spoofmac])" "$_x")" = 0 ] \
        && [ "$(xml sel -t -v "count(//interfaces/lan/*[self::ipaddr or self::subnet])" "$_x")" = 0 ] \
        && [ "$(xml sel -t -v "//interfaces/wan/if" "$_x")" = vtnet0 ] \
        && [ "$(xml sel -t -v "//interfaces/wan/descr" "$_x")" = WAN ] \
        && [ "$(xml sel -t -v "count(//interfaces/lan/enable)" "$_x")" = 1 ] \
        && [ "$(xml sel -t -v "//interfaces/opt1/ipaddr" "$_x")" = 10.10.0.1 ] \
        && [ "$(xml sel -t -v "count(//gateways/*) + count(//staticroutes/*) + count(//system/dnsserver)" "$_x")" = 0 ] || return 1
    # A second pass finds nothing more to remove.
    _t22_md5=$(md5sum < "$_x" | awk '{print $1}')
    gi --all --yes --no-poweroff --keep-admin-password
    [ "$RC" -eq 0 ] && [ "$_t22_md5" = "$(md5sum < "$_x" | awk '{print $1}')" ]
}

# ---------------------------------------------------------------- 23
# 0.5.02: what cannot be removed safely refuses the run before any change; the rest only warns.
t23() {
    for _t23_c in \
        'gateways|gateway_group|' \
        'virtualip|vip|' \
        'dhcpd|lan|enable' \
        'dhcpdv6|lan|enable' \
        'dhcpdv6|lan|ramode=assist'; do
        mk_sandbox t23
        _t23_p="${_t23_c%%|*}"; _t23_r="${_t23_c#*|}"
        _t23_n="${_t23_r%%|*}"; _t23_ch="${_t23_r#*|}"
        xml ed -L -s "/pfsense" -t elem -n "$_t23_p" -v "" -s "//$_t23_p" -t elem -n "$_t23_n" -v "" "$S/conf/config.xml"
        case "$_t23_ch" in
            '') ;;
            *=*) xml ed -L -s "//$_t23_p/$_t23_n" -t elem -n "${_t23_ch%%=*}" -v "${_t23_ch#*=}" "$S/conf/config.xml" ;;
            *) xml ed -L -s "//$_t23_p/$_t23_n" -t elem -n "$_t23_ch" -v "" "$S/conf/config.xml" ;;
        esac
        _before=$(tree_sum)
        gi --all --yes --no-poweroff
        [ "$RC" -eq 1 ] && grep -q 'handle it first' "$OUT" && [ "$_before" = "$(tree_sum)" ] && [ ! -e "$S/mock/cp.pwlen" ] || return 1
    done
    mk_sandbox t23w
    xml ed -L -s "//interfaces/wan" -t elem -n ipaddr -v "pppoe" "$S/conf/config.xml"
    gi --check
    [ "$RC" -eq 1 ] && grep -q 'PPP-type' "$OUT" || return 1
    # A real PPPoE role has if=pppoe0 and ipaddr=pppoe.
    mk_sandbox t23p
    xml ed -L -u "//interfaces/wan/if" -v "pppoe0" -s "//interfaces/wan" -t elem -n ipaddr -v "pppoe" "$S/conf/config.xml"
    gi --check
    [ "$RC" -eq 1 ] && grep -q 'PPP-type' "$OUT" || return 1
    # Empty containers and an empty gateway tag are not findings.
    mk_sandbox t23e
    xml ed -L -s "/pfsense" -t elem -n virtualip -v "" -s "/pfsense" -t elem -n filter -v "" -s "//filter" -t elem -n rule -v "" -s "//filter/rule" -t elem -n gateway -v "" "$S/conf/config.xml"
    gi --check
    [ "$RC" -eq 0 ] || return 1
    mk_sandbox t23x
    xml ed -L -s "/pfsense" -t elem -n aliases -v "" -s "//aliases" -t elem -n alias -v "" "$S/conf/config.xml"
    gi --check
    [ "$RC" -eq 0 ] && grep -q 'can hold addresses of this template' "$OUT"
}


# ---------------------------------------------------------------- 24
# 0.5.04: --all empties the logs of the log directory (also nginx/), the login records and the
# context log (the last step, so no "prepared" line is left), deletes rotated copies and keeps
# what is not a log; symlinks are neither followed nor removed.
t24() {
    mk_sandbox t24
    ln -s "$S/other.log" "$S/logs/evil.log"
    gi --all --yes --keep-admin-password --no-poweroff
    [ "$RC" -eq 0 ] || return 1
    for _lf in system.log auth.log filter.log userlog utx.log utx.lastlogin nginx/nginx.log nginx/access.log; do
        [ -f "$S/logs/$_lf" ] && [ ! -s "$S/logs/$_lf" ] || return 1
    done
    [ ! -e "$S/logs/system.log.0" ] && [ ! -e "$S/logs/filter.log.1.bz2" ] && [ ! -e "$S/log.0" ] || return 1
    [ ! -s "$S/log" ] || return 1
    [ "$(cat "$S/logs/dmesg.boot")" = "notalog" ] && [ "$(cat "$S/other.log")" = "other" ] || return 1
    [ -L "$S/logs/evil.log" ] && grep -q 'skipped symlink' "$OUT" || return 1
    # --check only reports and does not touch the logs
    mk_sandbox t24c
    gi --check
    [ "$RC" -eq 0 ] && [ "$(cat "$S/logs/system.log")" = "template-trace" ] && [ "$(cat "$S/log.0")" = "old" ]
}

# ---------------------------------------------------------------- 25
# 0.5.04: configuration backups stay by default (with a note) and are deleted only with
# --clean-backups, after the last write to config.xml; --dry-run deletes nothing; the option is
# --all only; a symlink in the backup directory is refused (see t26).
t25() {
    mk_sandbox t25
    gi --all --yes --keep-admin-password --no-poweroff
    [ "$RC" -eq 0 ] && grep -q 'add --clean-backups' "$OUT" || return 1
    [ -f "$S/conf/backup/config-1796462493.xml" ] && [ -f "$S/conf/backup/backup.cache" ] || return 1
    mk_sandbox t25d
    gi --all --yes --clean-backups --dry-run
    [ "$RC" -eq 0 ] && grep -q 'delete the configuration backups' "$OUT" && [ -f "$S/conf/backup/config-1.xml" ] || return 1
    mk_sandbox t25b
    echo secret > "$S/keepme"
    mkdir -p "$S/conf/backup/sub"
    echo sub > "$S/conf/backup/sub/config-3.xml"
    gi --all --yes --clean-backups --no-poweroff
    [ "$RC" -eq 0 ] || return 1
    for _bf in config-1.xml config-1796462493.xml config.xml.2026-12-05_09-41-04.549 backup.cache; do
        [ ! -e "$S/conf/backup/$_bf" ] || return 1
    done
    [ "$(cat "$S/keepme")" = "secret" ] && [ -f "$S/conf/backup/sub/config-3.xml" ] || return 1
    # the password step wrote a backup-style change last: config.xml itself is kept and valid
    [ -s "$S/conf/config.xml" ] && grep -q 'removed' "$OUT" && grep -q 'configuration backups removed' "$OUT" || return 1
    # only with --all
    gi --check --clean-backups
    [ "$RC" -eq 2 ]
}

# ---------------------------------------------------------------- 26
# 0.5.04 review: a failed removal stops --all before the power-off; the shutdown starts with
# empty logs and without backups; hard links, a symlinked log directory and look-alike names
# are left alone; only real rotations are deleted.
t26() {
    mk_sandbox t26
    echo keepme > "$S/hard.txt"
    ln "$S/hard.txt" "$S/logs/hardlink.log"
    echo n > "$S/logs/system.log.manual.gz"
    echo n > "$S/logs/system.log.1.notes"
    echo r > "$S/logs/system.log.12.xz"
    gi --all --yes --clean-backups
    [ "$RC" -eq 0 ] || return 1
    [ "$(sed -n 1p "$S/mock/shutdown.state")" = "logempty" ] && [ "$(sed -n 2p "$S/mock/shutdown.state")" = "0" ] || return 1
    [ "$(cat "$S/hard.txt")" = "keepme" ] && grep -q 'several hard links' "$OUT" || return 1
    [ -f "$S/logs/system.log.manual.gz" ] && [ -f "$S/logs/system.log.1.notes" ] && [ ! -e "$S/logs/system.log.12.xz" ] || return 1
    # failure of a removal: error, no power-off
    mk_sandbox t26b
    export MOCK_RM_FAIL=1
    gi --all --yes --clean-backups
    unset MOCK_RM_FAIL
    [ "$RC" -eq 1 ] && [ ! -e "$S/mock/shutdown.calls" ] && grep -q 'cleanup incomplete' "$OUT" || return 1
    # a symlinked log directory is skipped
    mk_sandbox t26c
    mv "$S/logs" "$S/reallogs"
    ln -s "$S/reallogs" "$S/logs"
    gi --all --yes --keep-admin-password --no-poweroff
    [ "$RC" -eq 1 ] && grep -q 'is a symlink' "$OUT" && [ ! -e "$S/mock/shutdown.calls" ] \
        && [ "$(cat "$S/reallogs/system.log")" = "template-trace" ] && [ "$(cat "$S/reallogs/nginx/nginx.log")" = "template-trace" ] || return 1
    # refused before any write: password, log and config stay as they were
    [ "$(admin_hash)" = "$OLD_HASH" ] && [ ! -e "$S/mock/cp.pwlen" ] || return 1
    mk_sandbox t26g
    mv "$S/logs" "$S/reallogs"
    ln -s "$S/reallogs" "$S/logs"
    export PFCTX_LOG="$S/logs/context.log"
    echo ctxold > "$S/reallogs/context.log"
    gi --all --yes
    [ "$RC" -eq 1 ] && [ "$(cat "$S/reallogs/context.log")" = "ctxold" ] && [ "$(admin_hash)" = "$OLD_HASH" ] || return 1
    gi --check
    [ "$RC" -eq 1 ] || return 1
    # a hard-linked context log
    mk_sandbox t26h
    echo ctxold > "$S/log"
    ln "$S/log" "$S/log.hard"
    gi --all --yes
    [ "$RC" -eq 1 ] && [ "$(cat "$S/log.hard")" = "ctxold" ] && grep -q 'several hard links' "$OUT" || return 1
    # a symlinked backup directory or a symlink inside it is refused also without --clean-backups
    mk_sandbox t26k
    rm -f "$S/conf/backup/backup.cache"
    echo t > "$S/keepme2"
    ln -s "$S/keepme2" "$S/conf/backup/backup.cache"
    gi --check
    [ "$RC" -eq 1 ] && grep -q 'contains a symlink' "$OUT" || return 1
    gi --all --yes
    [ "$RC" -eq 1 ] && [ "$(admin_hash)" = "$OLD_HASH" ] && [ "$(cat "$S/keepme2")" = "t" ] || return 1
    # a hard-linked backup file is refused as well
    mk_sandbox t26l
    echo t > "$S/keepme3"
    rm -f "$S/conf/backup/backup.cache"
    ln "$S/keepme3" "$S/conf/backup/backup.cache"
    gi --all --yes
    [ "$RC" -eq 1 ] && grep -q 'several hard links' "$OUT" && [ "$(admin_hash)" = "$OLD_HASH" ] && [ "$(cat "$S/keepme3")" = "t" ] || return 1
    # the same for a symlink instead of the backup directory, and an orphan rotation
    mk_sandbox t26d
    mv "$S/conf/backup" "$S/conf/realbackup"
    ln -s "$S/conf/realbackup" "$S/conf/backup"
    gi --all --yes --clean-backups --keep-admin-password
    [ "$RC" -eq 1 ] && grep -q 'is a symlink' "$OUT" && [ ! -e "$S/mock/shutdown.calls" ] && [ -f "$S/conf/realbackup/config-1.xml" ] || return 1
    mk_sandbox t26e
    echo o > "$S/logs/nginx/error.log.0.bz2"
    echo o > "$S/logs/dhcpd.log.3"
    gi --all --yes --keep-admin-password --no-poweroff
    [ "$RC" -eq 0 ] && [ ! -e "$S/logs/nginx/error.log.0.bz2" ] && [ ! -e "$S/logs/dhcpd.log.3" ] || return 1
    # a repeat with --keep-admin-password keeps the fact that the password was replaced
    mk_sandbox t26i
    gi --all --yes --no-poweroff
    [ "$RC" -eq 0 ] && grep -q '^admin_password_reset=yes$' "$S/state/golden-image.manifest" || return 1
    gi --all --yes --keep-admin-password --no-poweroff
    [ "$RC" -eq 0 ] && grep -q '^admin_password_reset=yes$' "$S/state/golden-image.manifest" || return 1
    # a log named with glob characters is rotated literally
    mk_sandbox t26j
    mkdir -p "$S/other"
    export PFCTX_LOG="$S/other/a b*.log"
    echo x > "$S/other/a b*.log"
    echo keep > "$S/other/a bc.log.1"
    echo gone > "$S/other/a b*.log.1"
    gi --all --yes --keep-admin-password --no-poweroff
    [ "$RC" -eq 0 ] && [ ! -e "$S/other/a b*.log.1" ] && [ ! -s "$S/other/a b*.log" ] && [ "$(cat "$S/other/a bc.log.1")" = "keep" ] || return 1
}

# ---------------------------------------------------------------- 27
# 0.5.04: a failing truncation is an error, not a silent exit of the shell.
# Two ways to make the truncation fail:
#   (a) not root: the log file is read-only (as root the permission bits do not stop it);
#   (b) any user, root included: the log file is a program that is running. open(2) for writing gives
#       ETXTBSY on FreeBSD and Linux on any file system (chflags uchg is not supported on ZFS /tmp).
# The case fails when (b) cannot be set up (no copy of sleep(1) can run in the sandbox) for non-root
# users, and skips with that reason only for root, where (a) does not exist.
# Succeeds when the run reports the failed truncation and stops before the shutdown. Returns: 0/1.
t27_failed_cleanup() {
    [ "$RC" -eq 1 ] && grep -q 'cannot empty' "$OUT" && grep -q 'cleanup incomplete' "$OUT" && [ ! -e "$S/mock/shutdown.calls" ]
}

t27() {
    if [ "$(id -u)" != "0" ]; then
        mk_sandbox t26f
        chmod 444 "$S/logs/auth.log"
        gi --all --yes --keep-admin-password
        chmod 644 "$S/logs/auth.log"
        t27_failed_cleanup || { echo "(a) read-only log"; return 1; }
    fi
    mk_sandbox t27b
    _t27_sleep=$(command -v sleep) && cp "$_t27_sleep" "$S/logs/auth.log" && chmod 0755 "$S/logs/auth.log" || return 1
    "$S/logs/auth.log" 60 &
    _t27_pid=$!
    # Wait for execve to complete via ps (never open auth.log for writing while
    # the child is starting, or execve itself fails with ETXTBSY under load).
    wait_for_process_comm "$_t27_pid" "auth.log" 150 || {
        kill "$_t27_pid" 2>/dev/null; wait "$_t27_pid" 2>/dev/null
        echo "(b) auth.log helper did not start"; return 1
    }
    if ( : >> "$S/logs/auth.log" ) 2>/dev/null; then
        kill "$_t27_pid" 2>/dev/null; wait "$_t27_pid" 2>/dev/null
        if [ "$(id -u)" = "0" ]; then
            skip_case "a running copy of sleep(1) in the sandbox is still writable (no ETXTBSY): nothing makes the truncation fail as root"
            return
        fi
        echo "(b) the running log file is writable"; return 1
    fi
    gi --all --yes --keep-admin-password
    kill "$_t27_pid" 2>/dev/null; wait "$_t27_pid" 2>/dev/null
    t27_failed_cleanup || { echo "(b) running log"; return 1; }
}

# ---------------------------------------------------------------- 28-31: bridges BRIDGEn
BR_LABEL='pfcontext BRIDGE0 #0123abcd'
BR_REC='confirmed|0|0123abcd|bridge0|02:00:00:00:00:0c|02:00:00:00:00:0d'
BR_OTHER='confirmed|1|89abcdef|bridge1|02:00:00:00:00:0e|02:00:00:00:00:0f'
# Add two member roles, the bridge role opt3 and the bridge of pfcontext; write the records.
# Args: $1 - descr of the bridge (default: the pfcontext label). Returns: 0.
br_add() {
    xml ed -L \
        -s "//interfaces" -t elem -n opt1 -v "" -s "//interfaces/opt1" -t elem -n descr -v OPT1 \
        -s "//interfaces/opt1" -t elem -n if -v vtnet2 -s "//interfaces/opt1" -t elem -n enable -v "" \
        -s "//interfaces/opt1" -t elem -n spoofmac -v "02:00:00:00:00:0C" \
        -s "//interfaces" -t elem -n opt2 -v "" -s "//interfaces/opt2" -t elem -n descr -v OPT2 \
        -s "//interfaces/opt2" -t elem -n if -v vtnet3 -s "//interfaces/opt2" -t elem -n enable -v "" \
        -s "//interfaces/opt2" -t elem -n spoofmac -v "02:00:00:00:00:0d" \
        -s "//interfaces" -t elem -n opt3 -v "" -s "//interfaces/opt3" -t elem -n descr -v BRIDGE0 \
        -s "//interfaces/opt3" -t elem -n if -v bridge0 -s "//interfaces/opt3" -t elem -n enable -v "" \
        -s "/pfsense" -t elem -n bridges -v "" -s "//bridges" -t elem -n bridged -v "" \
        -s "//bridges/bridged" -t elem -n members -v "opt1,opt2" \
        -s "//bridges/bridged" -t elem -n descr -v "${1:-$BR_LABEL}" \
        -s "//bridges/bridged" -t elem -n bridgeif -v bridge0 \
        -s "//bridges/bridged" -t elem -n enablestp -v "" \
        -s "//bridges/bridged" -t elem -n proto -v rstp \
        -s "//bridges/bridged" -t elem -n stp -v "opt1,opt2" \
        "$S/conf/config.xml"
    printf '%s\n%s\n' "$BR_REC" "$BR_OTHER" > "$S/state/bridges"
    chmod 0644 "$S/state/bridges"
}
br_md5() { md5sum < "$1" | awk '{print $1}'; }
br_count() { xml sel -t -v "count($1)" "$S/conf/config.xml"; }

# 28: own bridge: --check reports it, --all removes it as the first changing step (before the
# password), the member roles stay, only its record line goes, a repeat finds nothing.
t28() {
    mk_sandbox t28
    br_add
    _before=$(tree_sum)
    gi --check
    [ "$RC" -eq 0 ] && grep -q "own bridge BRIDGE0 (bridge0, role opt3) will be removed" "$OUT" \
        && [ "$_before" = "$(tree_sum)" ] || { echo "check"; return 1; }
    gi --all --yes --dry-run
    [ "$RC" -eq 0 ] && grep -q 'remove the own bridges BRIDGE0' "$OUT" && [ "$_before" = "$(tree_sum)" ] || { echo "dry"; return 1; }
    gi --all --yes --no-poweroff
    [ "$RC" -eq 0 ] || { echo "all rc=$RC"; cat "$OUT"; return 1; }
    # shellcheck disable=SC2015 # the echo only names the failed step before return 1.
    [ "$(br_count '//bridges/bridged')" = 0 ] && [ "$(br_count '//interfaces/opt3')" = 0 ] \
        && [ "$(br_count '//interfaces/opt1/enable') $(br_count '//interfaces/opt2/enable')" = "1 1" ] \
        && [ "$(cat "$S/state/bridges")" = "$BR_OTHER" ] \
        && [ "$(file_mode "$S/state/bridges")" = "644" ] \
        && [ "$(cat "$S/mock/cp.bridges")" = 0 ] && [ "$(admin_hash)" != "$OLD_HASH" ] \
        && grep -q 'removed own bridge BRIDGE0' "$OUT" || { echo "removed"; return 1; }
    gi --all --yes --no-poweroff --keep-admin-password
    [ "$RC" -eq 0 ] && ! grep -q 'own bridge' "$OUT" && [ "$(cat "$S/state/bridges")" = "$BR_OTHER" ]
}

# Expect a refusal before any change: exit 1, the message, config.xml, the records and the password
# as they were. Args: $1 - message (grep). Returns: 0 or 1.
br_refused() {
    _brr_x=$(br_md5 "$S/conf/config.xml")
    _brr_r=$(br_md5 "$S/state/bridges")
    gi --check
    # shellcheck disable=SC2015 # the echo only names the failed step before return 1.
    [ "$RC" -eq 1 ] && grep -q "$1" "$OUT" || { echo "check: $1"; return 1; }
    gi --all --yes --no-poweroff
    [ "$RC" -eq 1 ] && grep -q "$1" "$OUT" && [ "$_brr_x" = "$(br_md5 "$S/conf/config.xml")" ] \
        && [ "$_brr_r" = "$(br_md5 "$S/state/bridges")" ] && [ ! -e "$S/mock/cp.pwlen" ] \
        && [ "$(admin_hash)" = "$OLD_HASH" ] && [ -e "$S/state/firstboot" ] || { echo "all: $1"; return 1; }
}

# 29: a reference to the bridge role or device anywhere in config.xml refuses the run, with the list.
t29() {
    for _t29_c in \
        'filter|rule|interface|opt3' \
        'filter|rule|interface|lan,opt3' \
        'filter|rule|source|opt3ip' \
        'nat|rule|interface|opt3' \
        'vlans|vlan|if|bridge0' \
        'ifgroups|ifgroupentry|members|lan opt3' \
        'gifs|gif|if|opt3' \
        'dhcpd|opt3|enable|' \
        'bridges|bridged|members|opt3,lan'; do
        mk_sandbox t29
        br_add
        _t29_p="${_t29_c%%|*}"; _t29_r="${_t29_c#*|}"
        _t29_e="${_t29_r%%|*}"; _t29_r="${_t29_r#*|}"
        _t29_l="${_t29_r%%|*}"; _t29_v="${_t29_r#*|}"
        if [ "$(br_count "/pfsense/$_t29_p")" = 0 ]; then
            xml ed -L -s /pfsense -t elem -n "$_t29_p" -v "" "$S/conf/config.xml"
        fi
        xml ed -L -s "/pfsense/$_t29_p" -t elem -n "$_t29_e" -v "" \
            -s "/pfsense/$_t29_p/${_t29_e}[last()]" -t elem -n "$_t29_l" -v "$_t29_v" "$S/conf/config.xml"
        br_refused "BRIDGE0.*still referenced.*${_t29_p}/${_t29_e}" || { echo "case: $_t29_c"; return 1; }
    done
}

# 30: what is not provably own is never removed: a bridge without the label, the label without a
# record (or with another id or device), and a record that is only an intent.
t30() {
    for _t30_c in foreign norecord otherid otherif; do
        mk_sandbox t30
        case "$_t30_c" in
            foreign) br_add "my bridge" ;;
            *) br_add ;;
        esac
        case "$_t30_c" in
            norecord) printf '%s\n' "$BR_OTHER" > "$S/state/bridges" ;;
            otherid) printf '%s\n' "confirmed|0|0123abce|bridge0|02:00:00:00:00:0c|02:00:00:00:00:0d" > "$S/state/bridges" ;;
            otherif) printf '%s\n' "confirmed|0|0123abcd|bridge5|02:00:00:00:00:0c|02:00:00:00:00:0d" > "$S/state/bridges" ;;
        esac
        _t30_r=$(br_md5 "$S/state/bridges")
        gi --check
        # shellcheck disable=SC2015 # the echo only names the failed step before return 1.
        [ "$RC" -eq 0 ] && ! grep -q 'own bridge.*will be removed' "$OUT" || { echo "check: $_t30_c"; return 1; }
        [ "$_t30_c" = foreign ] || grep -q 'WARN.*pfcontext label but no matching record' "$OUT" || { echo "warn: $_t30_c"; return 1; }
        gi --all --yes --no-poweroff
        [ "$RC" -eq 0 ] && [ "$(br_count '//bridges/bridged')" = 1 ] && [ "$(br_count '//interfaces/opt3')" = 1 ] \
            && [ "$_t30_r" = "$(br_md5 "$S/state/bridges")" ] || { echo "all: $_t30_c"; return 1; }
    done
    mk_sandbox t30i
    br_add
    printf '%s\n' "intent|0|0123abcd|bridge0|02:00:00:00:00:0c|02:00:00:00:00:0d" > "$S/state/bridges"
    br_refused 'BRIDGE0.*not confirmed' || return 1
    # The MAC pair of the record differs from the members (a card was swapped): refused.
    mk_sandbox t30m
    br_add
    xml ed -L -u "//interfaces/opt2/spoofmac" -v "02:00:00:00:00:99" "$S/conf/config.xml"
    br_refused 'BRIDGE0.*MAC pair.*does not match' || return 1
    # A member without a known MAC (no spoofmac, no such device here): refused.
    mk_sandbox t30u
    br_add
    xml ed -L -d "//interfaces/opt2/spoofmac" -u "//interfaces/opt2/if" -v pfctxnone9 "$S/conf/config.xml"
    br_refused 'BRIDGE0.*MAC pair.*does not match' || return 1
    # LAN or WAN assigned to the bridge device by hand: never removed, refused.
    for _t30_r in lan wan; do
        mk_sandbox "t30$_t30_r"
        br_add
        xml ed -L -d "//interfaces/opt3" -u "//interfaces/$_t30_r/if" -v bridge0 "$S/conf/config.xml"
        br_refused "BRIDGE0.*bridge0 is assigned to $_t30_r" || return 1
    done
    # The records cannot be rewritten safely: refused before any change.
    mk_sandbox t30l
    br_add
    mv "$S/state/bridges" "$S/state/bridges.real"
    ln -s bridges.real "$S/state/bridges"
    br_refused 'bridges is not a regular file' || return 1
}

# 31: config.xml changes between the copy that was checked and the commit: refused, the bridge is
# kept, the records and the password are as they were.
t31() {
    mk_sandbox t31
    br_add
    _t31_r=$(br_md5 "$S/state/bridges")
    MOCK_GEN_CHANGE=1
    export MOCK_GEN_CHANGE
    gi --all --yes --no-poweroff
    [ "$RC" -eq 1 ] && grep -q 'config.xml changed' "$OUT" && grep -q 'admin password is unchanged' "$OUT" \
        && [ "$(br_count '//bridges/bridged')" = 1 ] && [ "$(br_count '//interfaces/opt3')" = 1 ] \
        && [ "$(xml sel -t -v '/pfsense/system/hostname' "$S/conf/config.xml")" = other-writer ] \
        && [ "$_t31_r" = "$(br_md5 "$S/state/bridges")" ] && [ ! -e "$S/mock/cp.pwlen" ] \
        && [ "$(admin_hash)" = "$OLD_HASH" ] && [ -e "$S/state/firstboot" ]
}

# 32: BSD awk rejects multiline -v/var=val (rc=2); removing multiple own bridges works without -v
# newlines, drops all their state lines, keeps unrelated records with mode 0644 and no temp files.
t32() {
    mk_sandbox t32
    _nl_val="line1
line2"
    _err=""
    _rc=0; _err=$(awk -v x="$_nl_val" 'BEGIN { print x }' 2>&1) || _rc=$?
    if [ "$_rc" -ne 2 ] || ! printf '%s' "$_err" | grep -q 'awk: newline in string'; then echo "awk -v"; return 1; fi
    _rc=0; _err=$(awk -vx="$_nl_val" 'BEGIN { print x }' 2>&1) || _rc=$?
    if [ "$_rc" -ne 2 ] || ! printf '%s' "$_err" | grep -q 'awk: newline in string'; then echo "awk -v attached"; return 1; fi
    _rc=0; _err=$(awk 'BEGIN { print x }' x="$_nl_val" /dev/null 2>&1) || _rc=$?
    if [ "$_rc" -ne 2 ] || ! printf '%s' "$_err" | grep -q 'awk: newline in string'; then echo "awk var=val"; return 1; fi
    [ "$(awk -v x="ok" 'BEGIN { print x }')" = "ok" ] || { echo "awk ok"; return 1; }

    br_add
    _br2_keep='confirmed|2|fedcba98|bridge2|02:00:00:00:00:1a|02:00:00:00:00:1b'
    xml ed -L \
        -s "//interfaces" -t elem -n opt4 -v "" -s "//interfaces/opt4" -t elem -n descr -v OPT4 \
        -s "//interfaces/opt4" -t elem -n if -v vtnet4 -s "//interfaces/opt4" -t elem -n enable -v "" \
        -s "//interfaces/opt4" -t elem -n spoofmac -v "02:00:00:00:00:0e" \
        -s "//interfaces" -t elem -n opt5 -v "" -s "//interfaces/opt5" -t elem -n descr -v OPT5 \
        -s "//interfaces/opt5" -t elem -n if -v vtnet5 -s "//interfaces/opt5" -t elem -n enable -v "" \
        -s "//interfaces/opt5" -t elem -n spoofmac -v "02:00:00:00:00:0f" \
        -s "//interfaces" -t elem -n opt6 -v "" -s "//interfaces/opt6" -t elem -n descr -v BRIDGE1 \
        -s "//interfaces/opt6" -t elem -n if -v bridge1 -s "//interfaces/opt6" -t elem -n enable -v "" \
        -s "//bridges" -t elem -n bridged -v "" \
        -s "//bridges/bridged[last()]" -t elem -n members -v "opt4,opt5" \
        -s "//bridges/bridged[last()]" -t elem -n descr -v "pfcontext BRIDGE1 #89abcdef" \
        -s "//bridges/bridged[last()]" -t elem -n bridgeif -v bridge1 \
        -s "//bridges/bridged[last()]" -t elem -n enablestp -v "" \
        -s "//bridges/bridged[last()]" -t elem -n proto -v rstp \
        -s "//bridges/bridged[last()]" -t elem -n stp -v "opt4,opt5" \
        "$S/conf/config.xml"
    printf '%s\n%s\n%s\n' "$BR_REC" "$BR_OTHER" "$_br2_keep" > "$S/state/bridges"
    chmod 0644 "$S/state/bridges"

    gi --all --yes --no-poweroff
    [ "$RC" -eq 0 ] || { echo "all rc=$RC"; cat "$OUT"; return 1; }
    # shellcheck disable=SC2015 # the echo only names the failed step before return 1.
    [ "$(br_count '//bridges/bridged')" = 0 ] \
        && [ "$(br_count '//interfaces/opt3') $(br_count '//interfaces/opt6')" = "0 0" ] \
        && [ "$(br_count '//interfaces/opt1/enable') $(br_count '//interfaces/opt2/enable') $(br_count '//interfaces/opt4/enable') $(br_count '//interfaces/opt5/enable')" = "1 1 1 1" ] \
        && [ "$(cat "$S/state/bridges")" = "$_br2_keep" ] \
        && [ "$(file_mode "$S/state/bridges")" = "644" ] \
        && grep -q 'removed own bridge BRIDGE0 BRIDGE1' "$OUT" \
        && [ -z "$(find "$S/tmp" -mindepth 1 2>/dev/null)" ] || { echo "multi"; return 1; }
}

# ---------------------------------------------------------------- 33-35: bridge filtering tunables
BRF_DESCR='pfcontext bridge filtering'
# Add sysctl items. Args: "tunable|value|descr" each; descr "-" adds an extra child. Returns: 0.
brf_add() {
    [ "$(br_count '/pfsense/sysctl')" != 0 ] || xml ed -L -s /pfsense -t elem -n sysctl -v "" "$S/conf/config.xml"
    for _ba in "$@"; do
        _ba_t="${_ba%%|*}"; _ba_r="${_ba#*|}"; _ba_v="${_ba_r%%|*}"; _ba_d="${_ba_r#*|}"
        set -- -s /pfsense/sysctl -t elem -n item -v "" \
            -s '/pfsense/sysctl/item[last()]' -t elem -n tunable -v "$_ba_t" \
            -s '/pfsense/sysctl/item[last()]' -t elem -n value -v "$_ba_v"
        if [ "$_ba_d" = "-" ]; then
            set -- "$@" -s '/pfsense/sysctl/item[last()]' -t elem -n descr -v "$BRF_DESCR" \
                -s '/pfsense/sysctl/item[last()]' -t elem -n extra -v x
        else
            set -- "$@" -s '/pfsense/sysctl/item[last()]' -t elem -n descr -v "$_ba_d"
        fi
        xml ed -L "$@" "$S/conf/config.xml"
    done
}
BRF_OWN1="net.link.bridge.pfil_bridge|1|$BRF_DESCR"
BRF_OWN2="net.link.bridge.pfil_member|0|$BRF_DESCR"
# Admin items: other value, other descr, other tunable with the own descr, an extra child, descr with spaces.
BRF_ADMIN1="net.link.bridge.pfil_member|1|$BRF_DESCR"
BRF_ADMIN2="net.link.bridge.pfil_bridge|1|my filtering"
BRF_ADMIN3="net.inet.ip.forwarding|1|$BRF_DESCR"
BRF_ADMIN4="net.link.bridge.pfil_bridge|1|-"
BRF_ADMIN5="net.link.bridge.pfil_member|0| $BRF_DESCR"
brf_own() { br_count "/pfsense/sysctl/item[descr='$BRF_DESCR' and ((tunable='net.link.bridge.pfil_bridge' and value='1') or (tunable='net.link.bridge.pfil_member' and value='0')) and not(extra)]"; }

# 33: own bridge with own items and admin items: --check and dry-run report and change nothing;
# --all removes the own items in the bridge write (before the password step), admin items stay.
t33() {
    mk_sandbox t33
    br_add
    brf_add "$BRF_OWN1" "$BRF_ADMIN1" "$BRF_ADMIN2" "$BRF_OWN2" "$BRF_ADMIN3" "$BRF_ADMIN4" "$BRF_ADMIN5"
    _before=$(tree_sum)
    gi --check
    # shellcheck disable=SC2015 # the echo only names the failed step before return 1.
    [ "$RC" -eq 0 ] && grep -q "own bridge filtering tunables (2 item(s) '$BRF_DESCR') will be removed" "$OUT" \
        && [ "$(grep -c 'bridge filtering' "$OUT")" = 1 ] && [ "$_before" = "$(tree_sum)" ] || { echo "check"; return 1; }
    gi --all --yes --dry-run
    [ "$RC" -eq 0 ] && grep -q "Plan: remove the own bridge filtering tunables" "$OUT" \
        && [ "$_before" = "$(tree_sum)" ] || { echo "dry"; return 1; }
    gi --all --yes --no-poweroff
    [ "$RC" -eq 0 ] || { echo "all rc=$RC"; cat "$OUT"; return 1; }
    # shellcheck disable=SC2015 # the echo only names the failed step before return 1.
    [ "$(brf_own)" = 0 ] && [ "$(br_count '//sysctl/item')" = 5 ] && [ "$(br_count '//bridges/bridged')" = 0 ] \
        && [ "$(cat "$S/mock/cp.items")" = 5 ] && [ "$(cat "$S/mock/cp.bridges")" = 0 ] \
        && [ "$(br_count "//sysctl/item[tunable='net.link.bridge.pfil_member' and value='1']")" = 1 ] \
        && [ "$(br_count "//sysctl/item[descr='my filtering']")" = 1 ] \
        && [ "$(br_count "//sysctl/item[tunable='net.inet.ip.forwarding']")" = 1 ] \
        && [ "$(br_count '//sysctl/item[extra]')" = 1 ] \
        && [ "$(br_count "//sysctl/item[descr=' $BRF_DESCR']")" = 1 ] \
        && grep -q "removed 2 own bridge filtering tunable item(s)" "$OUT" || { echo "removed"; return 1; }
    gi --all --yes --no-poweroff --keep-admin-password
    [ "$RC" -eq 0 ] && ! grep -q 'bridge filtering' "$OUT" && [ "$(br_count '//sysctl/item')" = 5 ]
}

# 34: orphans (own items without an own bridge) are removed; admin items alone are not mentioned;
# a refused bridge run keeps the own items too.
t34() {
    mk_sandbox t34
    brf_add "$BRF_OWN2" "$BRF_ADMIN2"
    _before=$(tree_sum)
    gi --check
    # shellcheck disable=SC2015 # the echo only names the failed step before return 1.
    [ "$RC" -eq 0 ] && grep -q "own bridge filtering tunables (1 item(s)" "$OUT" && [ "$_before" = "$(tree_sum)" ] || { echo "check"; return 1; }
    gi --all --yes --dry-run
    [ "$RC" -eq 0 ] && grep -q "Plan: remove the own bridge filtering tunables" "$OUT" && [ "$_before" = "$(tree_sum)" ] || { echo "dry"; return 1; }
    gi --all --yes --no-poweroff
    # shellcheck disable=SC2015 # the echo only names the failed step before return 1.
    [ "$RC" -eq 0 ] && [ "$(brf_own)" = 0 ] && [ "$(br_count '//sysctl/item')" = 1 ] \
        && [ "$(br_count "//sysctl/item[descr='my filtering']")" = 1 ] && [ "$(cat "$S/mock/cp.items")" = 1 ] \
        && grep -q "removed 1 own bridge filtering tunable item(s)" "$OUT" && ! grep -q 'removed own bridge' "$OUT" || { echo "orphan"; cat "$OUT"; return 1; }
    # Admin items only: nothing reported, nothing removed.
    mk_sandbox t34a
    brf_add "$BRF_ADMIN1" "$BRF_ADMIN2" "$BRF_ADMIN4"
    gi --check
    # shellcheck disable=SC2015 # the echo only names the failed step before return 1.
    [ "$RC" -eq 0 ] && ! grep -q 'bridge filtering' "$OUT" || { echo "admin check"; return 1; }
    gi --all --yes --no-poweroff --keep-admin-password
    [ "$RC" -eq 0 ] && ! grep -q 'bridge filtering' "$OUT" && [ "$(br_count '//sysctl/item')" = 3 ] || { echo "admin all"; return 1; }
    # A refused bridge run removes nothing, the own items included.
    mk_sandbox t34r
    br_add
    brf_add "$BRF_OWN1" "$BRF_OWN2"
    printf '%s\n' "intent|0|0123abcd|bridge0|02:00:00:00:00:0c|02:00:00:00:00:0d" > "$S/state/bridges"
    br_refused 'BRIDGE0.*not confirmed' && [ "$(brf_own)" = 2 ]
}

# 35: the descr literal of the own items is the same in ContextOnly and pfcontext-golden-image.
t35() {
    _co="$REPO_DIR/etc/context.d/ContextOnly"
    grep -qxF "_GI_BRF_DESCR=\"$BRF_DESCR\"" "$GI" || { echo "golden-image literal"; return 1; }
    grep -qF "$BRF_DESCR" "$_co" || { echo "ContextOnly has no '$BRF_DESCR'"; return 1; }
    [ "$(grep -o 'pfcontext bridge filter[a-z]*' "$GI" "$_co" | cut -d: -f2- | sort -u)" = "$BRF_DESCR" ] || { echo "other variants"; return 1; }
}

# 36 (stage 7): a removing line (bridge removal not finished, with or without the bridge still in
# config.xml) or a transit line (member swap not finished) refuses --all: let pfcontext run once.
t36() {
    for _t36_c in removing_gone removing_kept transit; do
        mk_sandbox "t36_$_t36_c"
        case "$_t36_c" in
            removing_gone)
                printf '%s\n%s\n' "removing|0|0123abcd|bridge0|02:00:00:00:00:0c|02:00:00:00:00:0d" "$BR_OTHER" > "$S/state/bridges" ;;
            removing_kept)
                br_add
                printf '%s\n%s\n' "removing|0|0123abcd|bridge0|02:00:00:00:00:0c|02:00:00:00:00:0d" "$BR_OTHER" > "$S/state/bridges" ;;
            transit)
                br_add
                printf '%s\n%s\n' "$BR_REC" "transit|0|0123abcd|bridge0|02:00:00:00:00:0c|02:00:00:00:00:0e" > "$S/state/bridges" ;;
        esac
        chmod 0644 "$S/state/bridges"
        br_refused 'BRIDGE0 (bridge0).*not finished.*let pfcontext run once' || { echo "case: $_t36_c"; return 1; }
    done
}

# ---------------------------------------------------------------- 37-40: own virtual IPs (stage 10)
V_OWN_DESCR='pfcontext ETH1_ALIAS0 #0123abcd'
V_OWN_UNIQ='abcdef0123456'
vip_count() { xml sel -t -v "count(//virtualip/vip)" "$S/conf/config.xml"; }
vip_add_own() {
    # Args: interface descr uniqid address subnet_bits (defaults: literal own IPv4 VIP).
    _v_if="${1:-lan}"; _v_d="${2:-$V_OWN_DESCR}"; _v_u="${3:-$V_OWN_UNIQ}"
    _v_ip="${4:-192.0.2.10}"; _v_b="${5:-24}"
    [ "$(xml sel -t -v "count(/pfsense/virtualip)" "$S/conf/config.xml")" != 0 ] \
        || xml ed -L -s /pfsense -t elem -n virtualip -v "" "$S/conf/config.xml"
    xml ed -L -s /pfsense/virtualip -t elem -n vip -v "" \
        -s '/pfsense/virtualip/vip[last()]' -t elem -n mode -v ipalias \
        -s '/pfsense/virtualip/vip[last()]' -t elem -n interface -v "$_v_if" \
        -s '/pfsense/virtualip/vip[last()]' -t elem -n uniqid -v "$_v_u" \
        -s '/pfsense/virtualip/vip[last()]' -t elem -n descr -v "$_v_d" \
        -s '/pfsense/virtualip/vip[last()]' -t elem -n type -v single \
        -s '/pfsense/virtualip/vip[last()]' -t elem -n subnet -v "$_v_ip" \
        -s '/pfsense/virtualip/vip[last()]' -t elem -n subnet_bits -v "$_v_b" "$S/conf/config.xml"
}
vip_add_foreign() {
    # Args: variant: carp (wrong mode) or extra (own label but an extra <vhid> child).
    [ "$(xml sel -t -v "count(/pfsense/virtualip)" "$S/conf/config.xml")" != 0 ] \
        || xml ed -L -s /pfsense -t elem -n virtualip -v "" "$S/conf/config.xml"
    _v_mode=ipalias; _v_descr=$V_OWN_DESCR; _v_uniq=$V_OWN_UNIQ; _v_extra=""
    [ "${1:-carp}" = carp ] && { _v_mode=carp; _v_descr='my VIP'; }
    if [ "${1:-carp}" = extra ]; then
        _v_extra="-s /pfsense/virtualip/vip[last()] -t elem -n vhid -v 1"
    fi
    # shellcheck disable=SC2086 # _v_extra is an empty or fixed xml ed argument list.
    xml ed -L -s /pfsense/virtualip -t elem -n vip -v "" \
        -s '/pfsense/virtualip/vip[last()]' -t elem -n mode -v "$_v_mode" \
        -s '/pfsense/virtualip/vip[last()]' -t elem -n interface -v lan \
        -s '/pfsense/virtualip/vip[last()]' -t elem -n uniqid -v "$_v_uniq" \
        -s '/pfsense/virtualip/vip[last()]' -t elem -n descr -v "$_v_descr" \
        -s '/pfsense/virtualip/vip[last()]' -t elem -n type -v single \
        -s '/pfsense/virtualip/vip[last()]' -t elem -n subnet -v 192.0.2.10 \
        -s '/pfsense/virtualip/vip[last()]' -t elem -n subnet_bits -v 24 \
        $_v_extra "$S/conf/config.xml"
}
vip_add_ref() {
    case "$1" in
        uniqid)
            [ "$(xml sel -t -v "count(/pfsense/gateways)" "$S/conf/config.xml")" != 0 ] \
                || xml ed -L -s /pfsense -t elem -n gateways -v "" "$S/conf/config.xml"
            xml ed -L -s /pfsense/gateways -t elem -n gateway_group -v "" \
                -s '/pfsense/gateways/gateway_group[last()]' -t elem -n item -v "gw|1|_vip$V_OWN_UNIQ" "$S/conf/config.xml" ;;
        address)
            [ "$(xml sel -t -v "count(/pfsense/filter)" "$S/conf/config.xml")" != 0 ] \
                || xml ed -L -s /pfsense -t elem -n filter -v "" "$S/conf/config.xml"
            xml ed -L -s /pfsense/filter -t elem -n rule -v "" \
                -s '/pfsense/filter/rule[last()]' -t elem -n destination -v "" \
                -s '/pfsense/filter/rule[last()]/destination' -t elem -n network -v 192.0.2.10 "$S/conf/config.xml" ;;
    esac
}

# 37: own VIPs (IPv4 and IPv6) are reported as removable by --check and removed before the password.
t37() {
    mk_sandbox t37
    vip_add_own lan "$V_OWN_DESCR" "$V_OWN_UNIQ" 192.0.2.10 24
    vip_add_own wan 'pfcontext ETH2_ALIAS5 #89abcdef' 123456789abcd 2001:db8::10 64
    _before=$(tree_sum)
    gi --check
    [ "$RC" -eq 0 ] && [ "$(grep -c 'own virtual IP' "$OUT")" = 2 ] \
        && grep -q 'own virtual IP ETH1_ALIAS0.*will be removed' "$OUT" \
        && grep -q 'own virtual IP ETH2_ALIAS5.*will be removed' "$OUT" \
        && [ "$_before" = "$(tree_sum)" ] || { echo "check"; return 1; }
    gi --all --yes --dry-run
    [ "$RC" -eq 0 ] && grep -q 'Plan: remove the own virtual IP' "$OUT" \
        && [ "$_before" = "$(tree_sum)" ] || { echo "dry"; return 1; }
    gi --all --yes --no-poweroff
    [ "$RC" -eq 0 ] || { echo "all rc=$RC"; cat "$OUT"; return 1; }
    [ "$(vip_count)" = 0 ] && [ "$(cat "$S/mock/cp.vips")" = 0 ] \
        && [ "$(xml sel -t -v "count(//interfaces/wan)" "$S/conf/config.xml")" = 1 ] \
        && [ "$(admin_hash)" != "$OLD_HASH" ] \
        && grep -q 'removed 2 own virtual IP' "$OUT" || { echo "removed"; return 1; }
    gi --all --yes --no-poweroff --keep-admin-password
    [ "$RC" -eq 0 ] && ! grep -q 'own virtual IP' "$OUT" && [ "$(vip_count)" = 0 ] || return 1
}

# 38: a foreign VIP (alone or next to an own VIP) refuses --check and --all before any change.
t38() {
    for _t38_c in carp extra mixed; do
        mk_sandbox "t38_$_t38_c"
        if [ "$_t38_c" = mixed ]; then
            vip_add_own
            vip_add_foreign carp
        else
            vip_add_foreign "$_t38_c"
        fi
        _before=$(tree_sum)
        gi --check
        [ "$RC" -eq 1 ] && grep -q 'handle it first' "$OUT" && [ "$_before" = "$(tree_sum)" ] || { echo "check: $_t38_c"; return 1; }
        gi --all --yes --no-poweroff
        [ "$RC" -eq 1 ] && grep -q 'handle it first' "$OUT" && [ "$_before" = "$(tree_sum)" ] \
            && [ ! -e "$S/mock/cp.pwlen" ] && [ "$(admin_hash)" = "$OLD_HASH" ] || { echo "all: $_t38_c"; return 1; }
    done
}

# 39: an own VIP with a uniqid or address reference refuses with paths and changes nothing.
t39() {
    for _t39_c in uniqid address; do
        mk_sandbox "t39_$_t39_c"
        vip_add_own
        vip_add_ref "$_t39_c"
        _before=$(tree_sum)
        gi --check
        [ "$RC" -eq 1 ] && grep -q 'own virtual IP ETH1_ALIAS0' "$OUT" \
            && grep -q 'still referenced' "$OUT" && [ "$_before" = "$(tree_sum)" ] || { echo "check: $_t39_c"; return 1; }
        case "$_t39_c" in
            uniqid) grep -q 'gateway_group' "$OUT" || { echo "path: $_t39_c"; return 1; } ;;
            address) grep -q 'destination.*network' "$OUT" || { echo "path: $_t39_c"; return 1; } ;;
        esac
        gi --all --yes --no-poweroff
        [ "$RC" -eq 1 ] && grep -q 'still referenced' "$OUT" && [ "$_before" = "$(tree_sum)" ] \
            && [ "$(vip_count)" = 1 ] && [ ! -e "$S/mock/cp.pwlen" ] \
            && [ "$(admin_hash)" = "$OLD_HASH" ] || { echo "all: $_t39_c"; return 1; }
    done
}

# 40: an error or a missing shared VIP function refuses --check and --all before any change.
t40() {
    for _t40_c in own_error refs_error missing_func; do
        mk_sandbox "t40_$_t40_c"
        mkdir -p "$S/modules"
        cp "$MODULES/lock.sh" "$MODULES/sync-conf.sh" "$S/modules/"
        case "$_t40_c" in
            own_error)
                printf 'pfctx_own_vips() { return 1; }\n' >> "$S/modules/lock.sh" ;;
            refs_error)
                vip_add_own
                printf 'pfctx_vip_find_refs() { return 2; }\n' >> "$S/modules/lock.sh" ;;
            missing_func)
                printf 'unset -f pfctx_own_vips 2>/dev/null || true\n' >> "$S/modules/lock.sh" ;;
        esac
        export PFCTX_MODULES_DIR="$S/modules"
        _before=$(tree_sum)
        gi --check
        [ "$RC" -eq 1 ] && [ "$_before" = "$(tree_sum)" ] || { echo "check: $_t40_c"; return 1; }
        if [ "$_t40_c" = refs_error ]; then
            grep -q 'cannot check references' "$OUT" || { echo "msg: $_t40_c"; return 1; }
        else
            grep -q 'cannot read virtual IPs' "$OUT" || { echo "msg: $_t40_c"; return 1; }
        fi
        gi --all --yes --no-poweroff
        [ "$RC" -eq 1 ] && [ "$_before" = "$(tree_sum)" ] \
            && [ ! -e "$S/mock/cp.pwlen" ] && [ "$(admin_hash)" = "$OLD_HASH" ] || { echo "all: $_t40_c"; return 1; }
    done
}

run_case 1  "Без параметров и -h/--help: справка, код 0, ничего не меняется" t1
run_case 2  "Неизвестные и конфликтующие параметры, модификаторы без --all: код 2" t2
run_case 3  "--check на готовом шаблоне: код 0, только чтение, без секретов в выводе" t3
run_case 4  "--check: нет маркера установки, запись сертификата или ключей SSH: отказ с подсказкой переустановки" t4
run_case 5  "--check: сертификат не GUI default, изменённый ключ SSH, placeholder unknown, пустая запись без ключей" t5
run_case 6  "--check и --all: секреты, лишние учётные записи, CA, SNMP только по XML-путям, без значений и без изменений" t6
run_case 7  "Зависимости ChangePassTool нужны только при сбросе пароля; невалидный хэш важен при --keep-admin-password" t7
run_case 8  "--all --dry-run: предупреждение о сбросе пароля, ничего не меняется, блокировки не берутся" t8
run_case 9  "Подтверждение: без терминала нужен --yes; RESET для сброса пароля, YES для --keep-admin-password" t9
run_case 10 "--all: пароль заменён, config.xml очищен точечно, одноразовые состояния и логи убраны, манифест 0600" t10
run_case 11 "--all выключает ВМ один раз после освобождения блокировок и временных каталогов" t11
run_case 12 "--all --keep-admin-password: пароль не меняется, ключи очищаются, admin_password_reset=no" t12
run_case 13 "Повторный запуск идемпотентен: config.xml не переписывается, манифест обновляется" t13
run_case 14 "Сбой ChangePassTool: ничего не изменено, блокировки и временный каталог освобождены" t14
run_case 15 "Сбой коммита config.xml после сброса пароля: подсказка --all --keep-admin-password" t15
run_case 16 "Занятые блокировки run/resize и транзакция pkg: код 75/1 без изменений" t16
run_case 17 "Символические ссылки не удаляются и не разыменовываются" t17
run_case 18 "Сбой pkg clean — предупреждение; ссылка вместо лога не усекается" t18
run_case 19 "SIGTERM во время сброса пароля: код 130, блокировки и временный каталог освобождены" t19
run_case 20 "--verify-clone: шаблон отклонён, клон принят; событие, дубль роли, запись и манифест" t20
run_case 21 "Без eval, sh -n/dash -n/shellcheck, имя скрипта в защите sync-conf.sh" t21
run_case 22 "0.5.02: --all убирает адреса, spoofmac, шлюзы, маршруты и DNS физических ролей одним коммитом" t22
run_case 23 "0.5.02: PPP, группы шлюзов, VIP и DHCP-сервер отклоняют запуск; остальное только предупреждает" t23
run_case 24 "0.5.04: --all опустошает журналы /var/log и nginx, записи входов и context.log последним шагом; ротации удаляются" t24
run_case 25 "0.5.04: --clean-backups удаляет копии конфигурации, по умолчанию они остаются с пометкой; только с --all" t25
run_case 26 "0.5.04: сбой очистки не выключает ВМ; жёсткие ссылки, ссылка вместо каталога и похожие имена не трогаются; состояние на входе в shutdown" t26
run_case 27 "0.5.04: сбой усечения лога (только чтение; выполняемый файл, в том числе под root) даёт ошибку" t27
run_case 28 "Мосты: свой мост удаляется первым шагом до смены пароля, роли участников и чужие записи остаются" t28
run_case 29 "Мосты: ссылки на optM/bridgeN (правила, NAT, VLAN, группы, туннели, DHCP, другой мост) - отказ с перечнем без изменений" t29
run_case 30 "Мосты: чужой мост, метка без записи, другой id или bridgeif не удаляются; намерение и ссылка вместо записи - отказ" t30
run_case 31 "Мосты: смена поколения config.xml между проверкой и записью - отказ, пароль прежний" t31
run_case 32 "Мосты: BSD awk отклоняет перенос строки в -v (rc=2); удаление нескольких своих мостов сохраняет чужие записи (0644)" t32
run_case 33 "Фильтрация моста: свои tunables удаляются в той же записи, что и свой мост; чужие остаются; --check и dry-run" t33
run_case 34 "Фильтрация моста: сироты без своего моста удаляются; только чужие - тишина; отказ по мосту ничего не меняет" t34
run_case 35 "Фильтрация моста: строка descr одинакова в ContextOnly и pfcontext-golden-image" t35
run_case 36 "Мосты: строка removing (удаление не закончено) или transit (замена карты не закончена) - отказ, запустить pfcontext один раз" t36
run_case 37 "VIP: свои VIP удаляются до смены пароля; --check и dry-run показывают удаление, повтор идемпотентен" t37
run_case 38 "VIP: чужой VIP (в том числе вместе со своим) - отказ, ничего не изменено" t38
run_case 39 "VIP: свой VIP со ссылкой (uniqid или адрес) - отказ со списком путей, ничего не изменено" t39
run_case 40 "VIP: ошибка или отсутствие общих функций - отказ, ничего не изменено" t40

# 41. issue #7: rotated utx.lastlogin, /var/db/<if>_{ip,cacheip,ipv6,cacheipv6} (physical only),
#     /cf/conf/rules.debug.old; symlinks not dereferenced; WARN on rm fail; --check/--dry-run leave intact.
t41() {
    mk_sandbox t41
    # Add a virtual interface opt1 (vlan10) to config.xml so we verify its /var/db files are untouched.
    "$XML_REAL" ed -L \
        -s /pfsense/interfaces -t elem -n opt1 -v "" \
        -s /pfsense/interfaces/opt1 -t elem -n if -v "vlan10" \
        "$S/conf/config.xml" || return 1
    echo rot0 > "$S/logs/utx.lastlogin.0"
    echo rot1 > "$S/logs/utx.lastlogin.1.bz2"
    for _f in vtnet0_ip vtnet0_cacheip vtnet0_ipv6 vtnet0_cacheipv6 \
              vtnet1_ip vtnet1_cacheip vtnet1_ipv6 vtnet1_cacheipv6 \
              vlan10_ip vlan10_cacheip vtnet2_ip unrelated_db; do
        echo "192.0.2.1" > "$S/vardb/$_f"
    done
    echo "old rules" > "$S/conf/rules.debug.old"

    # --check and --all --dry-run must NOT delete any of these files.
    gi --check
    [ "$RC" -eq 0 ] || { echo "check rc=$RC"; return 1; }
    gi --all --dry-run --keep-admin-password --no-poweroff --yes
    [ "$RC" -eq 0 ] || { echo "dry-run rc=$RC"; return 1; }
    [ -f "$S/logs/utx.lastlogin.0" ] && [ -f "$S/vardb/vtnet0_ip" ] && [ -f "$S/conf/rules.debug.old" ] \
        || { echo "check/dry-run deleted files"; return 1; }

    # Real --all deletes rotated utx.lastlogin, physical /var/db/<if>_* and rules.debug.old,
    # keeping virtual (vlan10_*) and unrelated (vtnet2_ip, unrelated_db) files untouched.
    gi --all --keep-admin-password --no-poweroff --yes
    [ "$RC" -eq 0 ] || { echo "all rc=$RC"; return 1; }
    [ ! -e "$S/logs/utx.lastlogin.0" ] && [ ! -e "$S/logs/utx.lastlogin.1.bz2" ] \
        || { echo "rotated utx.lastlogin remained"; return 1; }
    for _f in vtnet0_ip vtnet0_cacheip vtnet0_ipv6 vtnet0_cacheipv6 \
              vtnet1_ip vtnet1_cacheip vtnet1_ipv6 vtnet1_cacheipv6; do
        [ ! -e "$S/vardb/$_f" ] || { echo "remained: $_f"; return 1; }
    done
    [ ! -e "$S/conf/rules.debug.old" ] || { echo "rules.debug.old remained"; return 1; }
    for _f in vlan10_ip vlan10_cacheip vtnet2_ip unrelated_db; do
        [ -f "$S/vardb/$_f" ] || { echo "unexpectedly deleted: $_f"; return 1; }
    done

    # Symlinks are skipped with WARN and targets untouched; failed rm gives WARN without failing --all.
    mk_sandbox t41b
    echo "secret-target" > "$S/target1"
    echo "secret-target2" > "$S/target2"
    ln -s "$S/target1" "$S/vardb/vtnet0_cacheip"
    ln -s "$S/target2" "$S/conf/rules.debug.old"
    echo "192.0.2.2" > "$S/vardb/vtnet0_ip"
    MOCK_RM_FAIL=1 gi --all --keep-admin-password --no-poweroff --yes
    # Note: system.log.0 also triggers MOCK_RM_FAIL (fatal log cleanup), so test vtnet0_ip rm fail without system.log.0.
    rm -f "$S/logs/system.log.0"
    MOCK_RM_FAIL=1 gi --all --keep-admin-password --no-poweroff --yes
    [ "$RC" -eq 0 ] \
        && [ -L "$S/vardb/vtnet0_cacheip" ] && [ "$(cat "$S/target1")" = "secret-target" ] \
        && [ -L "$S/conf/rules.debug.old" ] && [ "$(cat "$S/target2")" = "secret-target2" ] \
        && [ -f "$S/vardb/vtnet0_ip" ] \
        && grep -q '\[WARN\].*skipped symlink.*vtnet0_cacheip' "$OUT" \
        && grep -q '\[WARN\].*skipped symlink.*rules\.debug\.old' "$OUT" \
        && grep -q '\[WARN\].*cannot remove.*vtnet0_ip' "$OUT" \
        || { echo "symlink or rm-fail check failed: rc=$RC"; return 1; }
}

run_case 41 "issue #7: ротации utx.lastlogin, /var/db/<if>_{ip,cacheip,ipv6,cacheipv6} и rules.debug.old" t41

run_cases_wait

host_guard_fp "$TMPDIR_ROOT/host.guard.start" > "$TMPDIR_ROOT/host.guard.after"
if ! cmp -s "$TMPDIR_ROOT/host.guard.before" "$TMPDIR_ROOT/host.guard.after"; then
    _hg_chg=$(diff "$TMPDIR_ROOT/host.guard.before" "$TMPDIR_ROOT/host.guard.after" | sed -n 's/^[<>] //p' | tr '\n' ' ')
    report_case 0 "HOST GUARD: pfSense paths of the host changed" FAIL "$_hg_chg"
fi

echo "SUMMARY: PASS=$PASS_COUNT FAIL=$FAIL_COUNT SKIP=$SKIP_COUNT"
[ "$FAIL_COUNT" -eq 0 ]
