#!/bin/sh
# =============================================================================
# Suite: tests/test_interface_alias.sh
# Purpose: Stage 10 interface aliases (ETHx_ALIASy_* -> pfSense IP Alias VIP).
#   Step 1 unit tests for shared VIP XML helpers in modules/lock.sh (pfctx_own_vips,
#   pfctx_vip_find_refs) and alias slot/address validators in modules/net-state.sh
#   (pfctx_ctx_alias_slots, pfctx_net_valid_alias_ipv4, pfctx_net_ipv4_in_subnet,
#   pfctx_net_valid_alias_ipv6).
# Inputs: PFCTX_SRC_DIR (default: this repository), PHP_BINARY, XMLSTARLET_BINARY,
#   PFCTX_CASE_JOBS.
# Outputs: one result row per case and "SUMMARY: PASS=n FAIL=n SKIP=n"; exit 1 on FAIL.
# Dependencies: tests/lib_common.sh, php, xmlstarlet.
# Modified files: only its own mktemp directory (removed on exit).
# Side effects: none outside the sandbox.
# FreeBSD / pfSense specifics: exercises xml pyx + php CLI without php-dom.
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
FIXTURE_XML="$SCRIPT_DIR/fixtures/config.xml"
LOCK_MOD="$SRC_DIR/etc/context.d/modules/lock.sh"
NET_MOD="$SRC_DIR/etc/context.d/modules/net-state.sh"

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
for _req in "$CONTEXT_ONLY" "$FIXTURE_XML" "$LOCK_MOD" "$NET_MOD"; do
    if [ ! -f "$_req" ]; then
        report_case "0" "Project file $_req" "FAIL" "missing_required_file"
        echo "SUMMARY: PASS=$PASS_COUNT FAIL=1 SKIP=$SKIP_COUNT"
        exit 1
    fi
done

PFCTX_CASE_JOBS="${PFCTX_CASE_JOBS:-4}"
TMPDIR_ROOT=$(umask 077 && mktemp -d "${TMPDIR:-/tmp}/pfctx_alias.XXXXXX")
trap 'rm -rf "$TMPDIR_ROOT"' EXIT
TOOL_BIN="$TMPDIR_ROOT/bin"
mkdir -p "$TOOL_BIN"
netmock_install "$TOOL_BIN"
cat > "$TOOL_BIN/php" <<EOF
#!/bin/sh
echo "php \$*" >> "\${PHP_LOG:-/dev/null}"
[ ! -e "\${MOCK_PHP_FAIL:-/nonexistent}" ] || exit 1
if [ -n "\${MOCK_PHP_FAIL_PAT:-}" ]; then
    case "\$*" in
        *"\$MOCK_PHP_FAIL_PAT"*)
            if [ -n "\${MOCK_PHP_FAIL_AFTER:-}" ] && [ -n "\${MOCK_PHP_FAIL_CNT_FILE:-}" ]; then
                _pc=\$(cat "\$MOCK_PHP_FAIL_CNT_FILE" 2>/dev/null || echo 0)
                _pc=\$((_pc + 1))
                printf '%s\n' "\$_pc" > "\$MOCK_PHP_FAIL_CNT_FILE"
                [ "\$_pc" -gt "\$MOCK_PHP_FAIL_AFTER" ] && exit 1
            else
                exit 1
            fi
            ;;
    esac
fi
exec "$PHP_REAL" "\$@"
EOF
cat > "$TOOL_BIN/xml" <<EOF
#!/bin/sh
if [ "\${1:-}" = "ed" ]; then
    echo "xml \$*" >> "\${XML_ED_LOG:-/dev/null}"
    [ ! -e "\${MOCK_XML_ED_FAIL:-/nonexistent}" ] || exit 1
    if [ -n "\${MOCK_XML_ED_FAIL_PAT:-}" ]; then
        case "\$*" in
            *"\$MOCK_XML_ED_FAIL_PAT"*) exit 1 ;;
        esac
    fi
elif [ "\${1:-}" = "sel" ]; then
    if [ -n "\${MOCK_XML_SEL_FAIL_PAT:-}" ]; then
        case "\$*" in
            *"\$MOCK_XML_SEL_FAIL_PAT"*) exit 1 ;;
        esac
    fi
fi
exec "$REAL_XMLSTARLET" "\$@"
EOF
cat > "$TOOL_BIN/$T_LOCK_TOOL" <<EOF
#!/bin/sh
exec "$T_LOCK_BIN" "\$@"
EOF
cat > "$TOOL_BIN/pfSsh.php" <<'EOF'
#!/bin/sh
echo "pfSsh.php $*" >> "${PFSSH_LOG:-/dev/null}"
if [ "${1:-}" = "playback" ] && [ "${2:-}" = "pfctxVipApply" ]; then
    echo "PFCTX_VIP:ok changed=0 added=0 removed=0 skipped=0 filter=0"
fi
exit 0
EOF
cat > "$TOOL_BIN/pfSctl" <<'EOF'
#!/bin/sh
echo "pfSctl $*" >> "${PFSSH_LOG:-/dev/null}"
exit 0
EOF
chmod +x "$TOOL_BIN"/*
PATH="$TOOL_BIN:$PATH"
export PATH

file_md5() { "$REAL_MD5SUM" "$1" | awk '{print $1}'; }
xsel() { "$REAL_XMLSTARLET" sel -t -v "$1" "$2" 2>/dev/null; }
count_lines() { if [ -f "$1" ]; then wc -l < "$1" | awk '{print $1}'; else echo 0; fi; }

# Prepare an isolated ContextOnly sandbox with two physical NICs (vtnet0=wan, vtnet1=opt1).
# Args: $1 - sandbox name. Sets d, xml_file, LOG and exports all ContextOnly mock overrides.
alias_sandbox() {
    d="$TMPDIR_ROOT/$1"
    mkdir -p "$d/backup" "$d/tmp" "$d/mnt" "$d/modules" "$d/events" "$d/net/ifaces" "$d/var_etc" "$d/ssh"
    for _v in PFCTX_EVENT_TYPE PFCTX_RERUN_COUNT PFCTX_LOCK_INHERITED _pfctx_rl_dir _pfctx_rl_pid \
              PFCTX_CLAIMED_EVENTS PFCTX_ERROR_CLASS PFCTX_ERROR_REASON PF_CONTEXT PFCTX_CTX_POLICY; do
        unset "$_v" 2>/dev/null || true
    done
    xml_file="$d/config.xml"
    LOG="$d/ctx.log"
    netmock_fixture_xml "$xml_file" "$PHP_REAL" "$FIXTURE_XML" old || return 1
    : > "$LOG"
    printf 'nameserver 1.1.1.1\n' > "$d/resolv.conf"
    : > "$d/net/if_order"
    printf 'alias-host\n' > "$d/net/hostname"
    printf 'default\t192.0.2.1\tvtnet0\n' > "$d/net/routes"
    echo "Enabled" > "$d/pfctl.state"
    netmock_add_iface "$d/net" vtnet0 "02:00:00:00:00:10" UP "" "192.0.2.10" "255.255.255.0"
    netmock_add_iface "$d/net" vtnet1 "02:00:00:00:00:20" UP "" "198.51.100.10" "255.255.255.0"
    export TMPDIR="$d/tmp" PFCTX_LOG="$LOG" PFCTX_LOGLEVEL_FILE="$d/loglevel" PFCTX_CONFIG_LOCK="$d/config.lock" PFCTX_CONFIG_CACHE="$d/config.cache" \
        PFCTX_RUN_LOCK="$d/pfcontext.lock" PFCTX_EVENT_DIR="$d/events" PFCTX_LOCK_TIMEOUT=5 \
        PFCTX_MODULES_DIR="$d/modules" PFCTX_CONTEXT_BIN="$d/ContextOnly" PFCTX_FIRSTBOOT_FLAG="$d/firstboot" \
        PFCTX_VAR_ETC_DIR="$d/var_etc" PFCTX_DNS_PENDING_FILE="$d/pfcontext.dns.pending" \
        PFCTX_APPLY_PENDING_FILE="$d/pfcontext.apply.pending" PFCTX_PF_PID_FILE="$d/pfctlcontext.pid" \
        PFCTX_BRIDGES_FILE="$d/bridges" PFCTX_SSH_DIR="$d/ssh" AUTHORIZED_KEYS_FILE="$d/authorized_keys" \
        MOCK_XML_FILE="$xml_file" MOCK_NET_DIR="$d/net" MOCK_HOSTNAME_FILE="$d/net/hostname" \
        MOCK_ROUTES_FILE="$d/net/routes" MOCK_PFCTL_STATE_FILE="$d/pfctl.state" \
        IFACE_LOG="$d/iface.log" ROUTE_LOG="$d/route.log" HOSTNAME_LOG="$d/hostname.log" PFCTL_LOG="$d/pfctl.log" \
        XML_ED_LOG="$d/xmled.log" PHP_LOG="$d/php.log" PFSSH_LOG="$d/pfssh.log" \
        MOCK_PHP_FAIL="$d/php.fail" MOCK_XML_ED_FAIL="$d/xmled.fail"
    netmock_patch_tree "$d" "$SRC_DIR" "$CONTEXT_ONLY" "$TOOL_BIN" "$TOOL_BIN:$T_SYS_PATH" || return 1
    : > "$d/firstboot"
    : > "$d/cd0"
}

run_ctx() { sh "$d/ContextOnly" "$@"; }

# Write base 2-NIC context.sh plus extra lines from $1.
write_ctx() {
    {
        cat <<'EOF'
PF_CONTEXT='YES'
NETWORK='YES'
ETH0_MAC='02:00:00:00:00:10'
ETH0_IP='192.0.2.10'
ETH0_MASK='255.255.255.0'
ETH0_TYPE='wan'
ETH1_MAC='02:00:00:00:00:20'
ETH1_IP='198.51.100.10'
ETH1_MASK='255.255.255.0'
ETH1_TYPE='opt1'
EOF
        [ -z "${1:-}" ] || printf '%s\n' "$1"
    } > "$d/mnt/context.sh"
}

# Load lock.sh and net-state.sh for direct unit testing.
# shellcheck source=/dev/null
. "$LOCK_MOD" || { echo "cannot source lock.sh"; exit 1; }
# shellcheck source=/dev/null
. "$NET_MOD" || { echo "cannot source net-state.sh"; exit 1; }

# ---------------------------------------------------------------- 1
# pfctx_own_vips: recognizes valid own IPv4, IPv6 global, IPv6 ULA VIPs and rejects
# foreign VIPs (bad descr, mode, type, uniqid, extra tags, control chars, link-local,
# out-of-range x/y/bits). Fails closed (rc=1) on missing/symlink/broken XML or missing tools.
t01() {
    d="$TMPDIR_ROOT/t01"
    mkdir -p "$d"
    cat > "$d/vips.xml" <<'EOF'
<pfsense>
  <virtualip>
    <vip>
      <mode>ipalias</mode><interface>opt1</interface><uniqid>68a1b2c3d4e51</uniqid>
      <descr>pfcontext ETH1_ALIAS0 #a1b2c3d4</descr><type>single</type>
      <subnet_bits>24</subnet_bits><subnet>192.0.2.10</subnet>
    </vip>
    <vip>
      <mode>ipalias</mode><interface>wan</interface><uniqid>68a1b2c3d4e52</uniqid>
      <descr>pfcontext ETH0_ALIAS5 #00ff12ab</descr><type>single</type>
      <subnet_bits>64</subnet_bits><subnet>2001:0db8::0010</subnet>
    </vip>
    <vip>
      <mode>ipalias</mode><interface>lan</interface><uniqid>68a1b2c3d4e53</uniqid>
      <descr>pfcontext ETH50_ALIAS63 #deadbeef</descr><type>single</type>
      <subnet_bits>64</subnet_bits><subnet>fd00:0:0::10</subnet>
    </vip>
    <!-- Foreign: wrong mode -->
    <vip>
      <mode>carp</mode><interface>wan</interface><uniqid>68a1b2c3d4e54</uniqid>
      <descr>pfcontext ETH0_ALIAS1 #11111111</descr><type>single</type>
      <subnet_bits>24</subnet_bits><subnet>192.0.2.11</subnet>
    </vip>
    <!-- Foreign: extra tag vhid -->
    <vip>
      <mode>ipalias</mode><interface>wan</interface><uniqid>68a1b2c3d4e55</uniqid>
      <descr>pfcontext ETH0_ALIAS2 #22222222</descr><type>single</type>
      <subnet_bits>24</subnet_bits><subnet>192.0.2.12</subnet><vhid>1</vhid>
    </vip>
    <!-- Foreign: bad descr (leading zero) -->
    <vip>
      <mode>ipalias</mode><interface>wan</interface><uniqid>68a1b2c3d4e56</uniqid>
      <descr>pfcontext ETH01_ALIAS0 #33333333</descr><type>single</type>
      <subnet_bits>24</subnet_bits><subnet>192.0.2.13</subnet>
    </vip>
    <!-- Foreign: x out of range -->
    <vip>
      <mode>ipalias</mode><interface>wan</interface><uniqid>68a1b2c3d4e57</uniqid>
      <descr>pfcontext ETH51_ALIAS0 #44444444</descr><type>single</type>
      <subnet_bits>24</subnet_bits><subnet>192.0.2.14</subnet>
    </vip>
    <!-- Foreign: y out of range -->
    <vip>
      <mode>ipalias</mode><interface>wan</interface><uniqid>68a1b2c3d4e58</uniqid>
      <descr>pfcontext ETH0_ALIAS64 #55555555</descr><type>single</type>
      <subnet_bits>24</subnet_bits><subnet>192.0.2.15</subnet>
    </vip>
    <!-- Foreign: bad uniqid (12 chars) -->
    <vip>
      <mode>ipalias</mode><interface>wan</interface><uniqid>68a1b2c3d4e5</uniqid>
      <descr>pfcontext ETH0_ALIAS3 #66666666</descr><type>single</type>
      <subnet_bits>24</subnet_bits><subnet>192.0.2.16</subnet>
    </vip>
    <!-- Foreign: IPv6 link-local -->
    <vip>
      <mode>ipalias</mode><interface>wan</interface><uniqid>68a1b2c3d4e59</uniqid>
      <descr>pfcontext ETH0_ALIAS4 #77777777</descr><type>single</type>
      <subnet_bits>64</subnet_bits><subnet>fe80::1</subnet>
    </vip>
    <!-- Foreign: tab in field -->
    <vip>
      <mode>ipalias</mode><interface>wan	extra</interface><uniqid>68a1b2c3d4e5a</uniqid>
      <descr>pfcontext ETH0_ALIAS6 #88888888</descr><type>single</type>
      <subnet_bits>24</subnet_bits><subnet>192.0.2.17</subnet>
    </vip>
    <!-- Foreign: admin VIP -->
    <vip>
      <mode>ipalias</mode><interface>wan</interface><uniqid>68a1b2c3d4e5b</uniqid>
      <descr>Admin VIP</descr><type>single</type>
      <subnet_bits>32</subnet_bits><subnet>192.0.2.18</subnet>
    </vip>
    <!-- Foreign: duplicate uniqid (two VIPs share 68a1b2c3d4e5c) -->
    <vip>
      <mode>ipalias</mode><interface>opt2</interface><uniqid>68a1b2c3d4e5c</uniqid>
      <descr>pfcontext ETH2_ALIAS0 #99999991</descr><type>single</type>
      <subnet_bits>24</subnet_bits><subnet>192.0.2.19</subnet>
    </vip>
    <vip>
      <mode>ipalias</mode><interface>opt2</interface><uniqid>68a1b2c3d4e5c</uniqid>
      <descr>pfcontext ETH2_ALIAS1 #99999992</descr><type>single</type>
      <subnet_bits>24</subnet_bits><subnet>192.0.2.20</subnet>
    </vip>
  </virtualip>
</pfsense>
EOF
    _out=$(pfctx_own_vips "$d/vips.xml") || { echo "t01 valid xml rc!=0"; return 1; }
    _exp=$(printf '1\t0\tipv4\topt1\t192.0.2.10\t24\t68a1b2c3d4e51\ta1b2c3d4\n0\t5\tipv6_global\twan\t2001:db8::10\t64\t68a1b2c3d4e52\t00ff12ab\n50\t63\tipv6_ula\tlan\tfd00::10\t64\t68a1b2c3d4e53\tdeadbeef')
    [ "$_out" = "$_exp" ] || { echo "t01 mismatch: got=[$_out]"; return 1; }
    # Empty <pfsense/> -> rc=0, empty stdout.
    printf '<pfsense/>\n' > "$d/empty.xml"
    _out=$(pfctx_own_vips "$d/empty.xml") || { echo "t01 empty xml rc!=0"; return 1; }
    [ -z "$_out" ] || { echo "t01 empty xml non-empty"; return 1; }
    # Symlink, missing, broken XML, wrong root -> rc=1.
    ln -s "$d/vips.xml" "$d/link.xml"
    pfctx_own_vips "$d/link.xml" >/dev/null && { echo "t01 symlink accepted"; return 1; }
    pfctx_own_vips "$d/nope.xml" >/dev/null && { echo "t01 missing accepted"; return 1; }
    printf '<pfsense><broken>' > "$d/bad.xml"
    pfctx_own_vips "$d/bad.xml" >/dev/null && { echo "t01 broken accepted"; return 1; }
    printf '<other/>\n' > "$d/other.xml"
    pfctx_own_vips "$d/other.xml" >/dev/null && { echo "t01 wrong root accepted"; return 1; }
    # Missing php / xml -> rc=1.
    # shellcheck disable=SC2123 # Deliberately clearing PATH in subshell to test missing tools.
    ( PATH=/nonexistent; pfctx_own_vips "$d/vips.xml" >/dev/null ) && { echo "t01 missing tools accepted"; return 1; }
    # PHP exiting with unexpected code 0 or 1 must NOT be treated as rc=0.
    mkdir -p "$d/badphp"
    printf '#!/bin/sh\nexit 0\n' > "$d/badphp/php"
    chmod +x "$d/badphp/php"
    ( PATH="$d/badphp:$PATH"; pfctx_own_vips "$d/vips.xml" >/dev/null ) && { echo "t01 fake php exit 0 accepted"; return 1; }
    return 0
}

# ---------------------------------------------------------------- 2
# pfctx_vip_find_refs: detects _vip<uniqid> (OpenVPN, IPsec, gateway_group, stacked VIP),
# canonical IPv4/IPv6 (NAT, aliases, /prefix, punctuation, custom_options, [IPv6]:port),
# ignores target VIP, descr/revision/secrets, and 10.0.0.10 vs 10.0.0.1; never leaks values;
# returns 1 when unreferenced and 2 on error.
t02() {
    d="$TMPDIR_ROOT/t02"
    mkdir -p "$d"
    cat > "$d/refs.xml" <<'EOF'
<pfsense>
  <virtualip>
    <vip>
      <mode>ipalias</mode><interface>opt1</interface><uniqid>68a1b2c3d4e51</uniqid>
      <descr>pfcontext ETH1_ALIAS0 #a1b2c3d4</descr><type>single</type>
      <subnet_bits>24</subnet_bits><subnet>10.0.0.1</subnet>
    </vip>
    <vip>
      <mode>ipalias</mode><interface>opt1</interface><uniqid>68a1b2c3d4e52</uniqid>
      <descr>pfcontext ETH1_ALIAS1 #b2c3d4e5</descr><type>single</type>
      <subnet_bits>64</subnet_bits><subnet>2001:db8::10</subnet>
    </vip>
    <vip>
      <mode>ipalias</mode><interface>_vip68a1b2c3d4e51</interface><uniqid>68a1b2c3d4e59</uniqid>
      <descr>stacked VIP</descr><type>single</type>
      <subnet_bits>32</subnet_bits><subnet>198.51.100.9</subnet>
    </vip>
  </virtualip>
  <openvpn>
    <openvpn-server><interface>_vip68a1b2c3d4e51</interface></openvpn-server>
  </openvpn>
  <ipsec>
    <phase1><interface>_vip68a1b2c3d4e51</interface></phase1>
  </ipsec>
  <gateways>
    <gateway_group><item>WANGW|1|_vip68a1b2c3d4e51</item></gateway_group>
  </gateways>
  <nat>
    <rule><target>10.0.0.1</target><descr>SECRET_DESC_10.0.0.1</descr></rule>
  </nat>
  <aliases>
    <alias><address>10.0.0.1/32 198.51.100.2</address></alias>
    <alias><address>2001:0db8::0010/64</address></alias>
  </aliases>
  <unbound>
    <custom_options>local-data: "a 'quoted' 10.0.0.1;"&#x09;ctrl&#x0d;
interface: [2001:db8::10]:443</custom_options>
  </unbound>
</pfsense>
EOF
    _out=$(pfctx_vip_find_refs "$d/refs.xml" "68a1b2c3d4e51" "10.0.0.1") || { echo "t02 v4 refs rc!=0"; return 1; }
    printf '%s\n' "$_out" | grep -q '^uniqid	/pfsense/openvpn\[1\]/openvpn-server\[1\]/interface\[1\]$' || { echo "t02 missing openvpn: $_out"; return 1; }
    printf '%s\n' "$_out" | grep -q '^uniqid	/pfsense/ipsec\[1\]/phase1\[1\]/interface\[1\]$' || { echo "t02 missing ipsec: $_out"; return 1; }
    printf '%s\n' "$_out" | grep -q '^uniqid	/pfsense/gateways\[1\]/gateway_group\[1\]/item\[1\]$' || { echo "t02 missing gw_group: $_out"; return 1; }
    printf '%s\n' "$_out" | grep -q '^uniqid	/pfsense/virtualip\[1\]/vip\[3\]/interface\[1\]$' || { echo "t02 missing stacked vip: $_out"; return 1; }
    printf '%s\n' "$_out" | grep -q '^address	/pfsense/nat\[1\]/rule\[1\]/target\[1\]$' || { echo "t02 missing nat: $_out"; return 1; }
    printf '%s\n' "$_out" | grep -q '^address	/pfsense/aliases\[1\]/alias\[1\]/address\[1\]$' || { echo "t02 missing alias: $_out"; return 1; }
    printf '%s\n' "$_out" | grep -q '^address	/pfsense/unbound\[1\]/custom_options\[1\]$' || { echo "t02 missing custom_options: $_out"; return 1; }
    # Must NOT include target vip[1] or descr or any leaked values/quotes.
    ! printf '%s\n' "$_out" | grep -q 'vip\[1\]' || { echo "t02 matched self vip[1]: $_out"; return 1; }
    ! printf '%s\n' "$_out" | grep -q 'SECRET_DESC\|quoted\|10\.0\.0\.1' || { echo "t02 leaked node value: $_out"; return 1; }
    # IPv6 non-canonical + bracketed [IPv6]:443.
    _out6=$(pfctx_vip_find_refs "$d/refs.xml" "68a1b2c3d4e52" "2001:db8::10") || { echo "t02 v6 refs rc!=0"; return 1; }
    printf '%s\n' "$_out6" | grep -q '^address	/pfsense/aliases\[1\]/alias\[2\]/address\[1\]$' || { echo "t02 missing v6 alias: $_out6"; return 1; }
    printf '%s\n' "$_out6" | grep -q '^address	/pfsense/unbound\[1\]/custom_options\[1\]$' || { echo "t02 missing v6 bracket: $_out6"; return 1; }
    # Clean XML: 10.0.0.10, descr, revision, password, and _vip<uid>0 must NOT match 10.0.0.1 / uid.
    cat > "$d/clean.xml" <<'EOF'
<pfsense>
  <virtualip>
    <vip>
      <mode>ipalias</mode><interface>opt1</interface><uniqid>68a1b2c3d4e51</uniqid>
      <descr>pfcontext ETH1_ALIAS0 #a1b2c3d4</descr><type>single</type>
      <subnet_bits>24</subnet_bits><subnet>10.0.0.1</subnet>
    </vip>
  </virtualip>
  <aliases><alias><address>10.0.0.10 10.0.0.10/32 _vip68a1b2c3d4e510</address></alias></aliases>
  <filter><rule><descr>Mentions 10.0.0.1 and _vip68a1b2c3d4e51</descr></rule></filter>
  <revision><description>10.0.0.1 _vip68a1b2c3d4e51</description></revision>
  <system><user><password>10.0.0.1</password></user></system>
</pfsense>
EOF
    _rc=0
    _outc=$(pfctx_vip_find_refs "$d/clean.xml" "68a1b2c3d4e51" "10.0.0.1") || _rc=$?
    [ "$_rc" -eq 1 ] && [ -z "$_outc" ] || { echo "t02 clean false positive: rc=$_rc out=[$_outc]"; return 1; }
    # Errors -> rc=2.
    _rc=0; pfctx_vip_find_refs "$d/nope.xml" "68a1b2c3d4e51" "10.0.0.1" >/dev/null || _rc=$?
    [ "$_rc" -eq 2 ] || { echo "t02 missing file rc=$_rc"; return 1; }
    _rc=0; pfctx_vip_find_refs "$d/clean.xml" "baduid" "10.0.0.1" >/dev/null || _rc=$?
    [ "$_rc" -eq 2 ] || { echo "t02 bad uid rc=$_rc"; return 1; }
    _rc=0; pfctx_vip_find_refs "$d/clean.xml" "68a1b2c3d4e51" "not-an-ip" >/dev/null || _rc=$?
    [ "$_rc" -eq 2 ] || { echo "t02 bad addr rc=$_rc"; return 1; }
    _rc=0
    # shellcheck disable=SC2123 # Deliberately clearing PATH in subshell to test missing tools.
    ( PATH=/nonexistent; pfctx_vip_find_refs "$d/clean.xml" "68a1b2c3d4e51" "10.0.0.1" >/dev/null ) || _rc=$?
    [ "$_rc" -eq 2 ] || { echo "t02 missing tools rc=$_rc"; return 1; }
    # Unexpected PHP exit 1 must become rc=2 (error), never rc=1 (no refs).
    mkdir -p "$d/badphp"
    printf '#!/bin/sh\nexit 1\n' > "$d/badphp/php"
    chmod +x "$d/badphp/php"
    _rc=0
    ( PATH="$d/badphp:$PATH"; pfctx_vip_find_refs "$d/clean.xml" "68a1b2c3d4e51" "10.0.0.1" >/dev/null ) || _rc=$?
    [ "$_rc" -eq 2 ] || { echo "t02 fake php exit 1 became rc=$_rc"; return 1; }
    # Base64-encoded unbound/custom_options, IP ranges (both ends), ip:port, [ipv6]:port.
    _b64=$(printf 'local-data: "x A 10.0.0.1"\ninterface: [2001:db8::10]:853\n' | "$PHP_REAL" -r 'echo base64_encode(stream_get_contents(STDIN));')
    cat > "$d/extra.xml" <<EOF
<pfsense>
  <virtualip>
    <vip>
      <mode>ipalias</mode><interface>opt1</interface><uniqid>68a1b2c3d4e51</uniqid>
      <descr>pfcontext ETH1_ALIAS0 #a1b2c3d4</descr><type>single</type>
      <subnet_bits>24</subnet_bits><subnet>10.0.0.1</subnet>
    </vip>
    <vip>
      <mode>ipalias</mode><interface>opt1</interface><uniqid>68a1b2c3d4e52</uniqid>
      <descr>pfcontext ETH1_ALIAS1 #b2c3d4e5</descr><type>single</type>
      <subnet_bits>64</subnet_bits><subnet>2001:db8::10</subnet>
    </vip>
  </virtualip>
  <unbound><custom_options>${_b64}</custom_options></unbound>
  <aliases>
    <alias><address>10.0.0.1-10.0.0.5</address></alias>
    <alias><address>10.0.0.0-10.0.0.1</address></alias>
    <alias><address>10.0.0.1:8080</address></alias>
  </aliases>
</pfsense>
EOF
    _oute=$(pfctx_vip_find_refs "$d/extra.xml" "68a1b2c3d4e51" "10.0.0.1") || { echo "t02 extra v4 rc!=0"; return 1; }
    printf '%s\n' "$_oute" | grep -q '^address	/pfsense/unbound\[1\]/custom_options\[1\]$' || { echo "t02 missing b64 v4: $_oute"; return 1; }
    printf '%s\n' "$_oute" | grep -q '^address	/pfsense/aliases\[1\]/alias\[1\]/address\[1\]$' || { echo "t02 missing range low: $_oute"; return 1; }
    printf '%s\n' "$_oute" | grep -q '^address	/pfsense/aliases\[1\]/alias\[2\]/address\[1\]$' || { echo "t02 missing range high: $_oute"; return 1; }
    printf '%s\n' "$_oute" | grep -q '^address	/pfsense/aliases\[1\]/alias\[3\]/address\[1\]$' || { echo "t02 missing ip:port: $_oute"; return 1; }
    _oute6=$(pfctx_vip_find_refs "$d/extra.xml" "68a1b2c3d4e52" "2001:db8::10") || { echo "t02 extra v6 rc!=0"; return 1; }
    printf '%s\n' "$_oute6" | grep -q '^address	/pfsense/unbound\[1\]/custom_options\[1\]$' || { echo "t02 missing b64 v6: $_oute6"; return 1; }
    # Duplicate uniqid across two VIPs: find_refs must NOT hide the other VIP.
    cat > "$d/dupuid.xml" <<'EOF'
<pfsense>
  <virtualip>
    <vip>
      <mode>ipalias</mode><interface>opt1</interface><uniqid>68a1b2c3d4e51</uniqid>
      <descr>pfcontext ETH1_ALIAS0 #a1b2c3d4</descr><type>single</type>
      <subnet_bits>24</subnet_bits><subnet>10.0.0.1</subnet>
    </vip>
    <vip>
      <mode>ipalias</mode><interface>wan</interface><uniqid>68a1b2c3d4e51</uniqid>
      <descr>foreign dup uid</descr><type>single</type>
      <subnet_bits>24</subnet_bits><subnet>10.0.0.1</subnet>
    </vip>
  </virtualip>
</pfsense>
EOF
    _outd=$(pfctx_vip_find_refs "$d/dupuid.xml" "68a1b2c3d4e51" "10.0.0.1") || { echo "t02 dup uid hid foreign VIP"; return 1; }
    printf '%s\n' "$_outd" | grep -q '^address	/pfsense/virtualip\[1\]/vip\[2\]/subnet\[1\]$' || { echo "t02 dup uid missing vip[2]: $_outd"; return 1; }
    return 0
}

# ---------------------------------------------------------------- 3
# pfctx_ctx_alias_slots: lists sorted unique (x y) from ETH/ETHERNET vars, preserves gaps,
# ignores leading zeros and out-of-range x (>50) or y (>63).
t03() {
    _out=$(
        export ETH0_ALIAS5_IP="192.0.2.15" \
            ETHERNET0_ALIAS0_IP6="2001:db8::1" \
            ETH2_ALIAS1_MASK="255.255.255.0" \
            ETH0_ALIAS5_MASK="255.255.255.0" \
            ETH01_ALIAS0_IP="192.0.2.99" \
            ETH0_ALIAS01_IP="192.0.2.98" \
            ETH51_ALIAS0_IP="192.0.2.97" \
            ETH0_ALIAS64_IP="192.0.2.96" \
            ETH0_IP="192.0.2.1"
        pfctx_ctx_alias_slots
    ) || { echo "t03 pfctx_ctx_alias_slots failed"; return 1; }
    _exp=$(printf '0 0\n0 5\n2 1')
    [ "$_out" = "$_exp" ] || { echo "t03 slots mismatch: got=[$_out]"; return 1; }
    return 0
}

# ---------------------------------------------------------------- 4
# pfctx_net_valid_alias_ipv4 and pfctx_net_ipv4_in_subnet: strict unicast IPv4 ranges
# and subnet/host checks (/1..30 reject network & broadcast; /31 and /32 allow endpoints).
t04() {
    for _ok in 192.0.2.10 10.0.0.1 172.16.0.1 198.51.100.254 1.1.1.1; do
        pfctx_net_valid_alias_ipv4 "$_ok" || { echo "t04 rejected valid $_ok"; return 1; }
    done
    for _bad in "" 0.0.0.0 0.1.2.3 127.0.0.1 127.255.255.254 169.254.0.1 169.254.255.254 \
        224.0.0.1 239.255.255.255 240.0.0.1 255.255.255.255 010.0.0.1 192.0.2.256 abc; do
        pfctx_net_valid_alias_ipv4 "$_bad" && { echo "t04 accepted bad $_bad"; return 1; }
    done
    # Subnet membership.
    pfctx_net_ipv4_in_subnet 192.0.2.10 192.0.2.1 24 || { echo "t04 in /24 failed"; return 1; }
    pfctx_net_ipv4_in_subnet 192.0.3.10 192.0.2.1 24 && { echo "t04 out of /24 accepted"; return 1; }
    # Host mode: reject network and broadcast for /24, allow /31 and /32.
    pfctx_net_ipv4_in_subnet 192.0.2.10 192.0.2.0 24 host || { echo "t04 host /24 failed"; return 1; }
    pfctx_net_ipv4_in_subnet 192.0.2.0 192.0.2.0 24 host && { echo "t04 net addr accepted"; return 1; }
    pfctx_net_ipv4_in_subnet 192.0.2.255 192.0.2.0 24 host && { echo "t04 bcast accepted"; return 1; }
    pfctx_net_ipv4_in_subnet 192.0.2.0 192.0.2.0 31 host || { echo "t04 /31 low failed"; return 1; }
    pfctx_net_ipv4_in_subnet 192.0.2.1 192.0.2.0 31 host || { echo "t04 /31 high failed"; return 1; }
    pfctx_net_ipv4_in_subnet 192.0.2.10 192.0.2.10 32 host || { echo "t04 /32 failed"; return 1; }
    return 0
}

# ---------------------------------------------------------------- 5
# pfctx_net_valid_alias_ipv6: canonicalizes global (2000::/3) and ULA (fc00::/7),
# rejects non-global/non-ULA scopes, enforces scope filter and optional parent subnet match.
t05() {
    _out=$(pfctx_net_valid_alias_ipv6 "2001:0db8::0010") || { echo "t05 global failed"; return 1; }
    [ "$_out" = "$(printf 'ipv6_global\t2001:db8::10')" ] || { echo "t05 global out=[$_out]"; return 1; }
    _out=$(pfctx_net_valid_alias_ipv6 "fd00:0:0::0010") || { echo "t05 ula failed"; return 1; }
    [ "$_out" = "$(printf 'ipv6_ula\tfd00::10')" ] || { echo "t05 ula out=[$_out]"; return 1; }
    # Scope filter.
    pfctx_net_valid_alias_ipv6 "2001:db8::10" "ula" >/dev/null && { echo "t05 global passed ula filter"; return 1; }
    pfctx_net_valid_alias_ipv6 "fd00::10" "global" >/dev/null && { echo "t05 ula passed global filter"; return 1; }
    pfctx_net_valid_alias_ipv6 "fd00::10" "ula" >/dev/null || { echo "t05 ula failed ula filter"; return 1; }
    # Disallowed scopes.
    for _bad6 in "" "::" "::1" "fe80::1" "febf::1" "ff02::1" "::ffff:192.0.2.1" "::192.0.2.1" "192.0.2.1" "not-v6"; do
        pfctx_net_valid_alias_ipv6 "$_bad6" >/dev/null && { echo "t05 accepted bad $_bad6"; return 1; }
    done
    # Parent subnet containment.
    pfctx_net_valid_alias_ipv6 "2001:db8::20" "any" "2001:db8::1" "64" >/dev/null || { echo "t05 in /64 failed"; return 1; }
    pfctx_net_valid_alias_ipv6 "2001:db8:1::20" "any" "2001:db8::1" "64" >/dev/null && { echo "t05 out /64 accepted"; return 1; }
    pfctx_net_valid_alias_ipv6 "2001:db8::1" "any" "2001:db8::1" "128" >/dev/null || { echo "t05 /128 exact failed"; return 1; }
    pfctx_net_valid_alias_ipv6 "2001:db8::2" "any" "2001:db8::1" "128" >/dev/null && { echo "t05 /128 diff accepted"; return 1; }
    # Missing php -> rc=2.
    _rc=0
    # shellcheck disable=SC2123 # Deliberately clearing PATH in subshell to test missing php.
    ( PATH=/nonexistent; pfctx_net_valid_alias_ipv6 "2001:db8::10" >/dev/null ) || _rc=$?
    [ "$_rc" -eq 2 ] || { echo "t05 missing php rc=$_rc"; return 1; }
    return 0
}

# ---------------------------------------------------------------- 6
# v6 t01: IPv4 alias in parent subnet without _MASK -> mode=ipalias type=single
# subnet_bits=<parent_prefix>, strict idempotency, RC_RELOAD_IFACE=NO, no ifconfig alias;
# VM without aliases or VIPs calls no php.
t06() {
    alias_sandbox t06 || return 1
    write_ctx ""
    run_ctx >/dev/null 2>&1 || { echo "t06 baseline failed"; return 1; }
    # Repeat with no aliases and no VIPs: zero php calls and zero XML changes.
    : > "$PHP_LOG"; : > "$XML_ED_LOG"
    run_ctx >/dev/null 2>&1 || { echo "t06 no-alias repeat failed"; return 1; }
    [ "$(count_lines "$PHP_LOG")" -eq 0 ] || { echo "t06 php called without aliases/VIPs"; return 1; }
    # Add IPv4 alias in parent subnet without _MASK.
    write_ctx "ETH0_ALIAS0_IP='192.0.2.20'"
    : > "$IFACE_LOG"; : > "$PFSSH_LOG"; : > "$LOG"
    run_ctx >/dev/null 2>&1 || { echo "t06 add alias failed"; return 1; }
    _own=$(pfctx_own_vips "$xml_file") || { echo "t06 pfctx_own_vips failed"; return 1; }
    _line=$(printf '%s\n' "$_own" | head -n 1)
    [ "$(printf '%s\n' "$_own" | wc -l | awk '{print $1}')" -eq 1 ] || { echo "t06 expected 1 VIP got $_own"; return 1; }
    printf '%s\n' "$_line" | awk -F '\t' '$1=="0" && $2=="0" && $3=="ipv4" && $4=="wan" && $5=="192.0.2.20" && $6=="24" && length($7)==13 && length($8)==8 {ok=1} END{exit(ok?0:1)}' \
        || { echo "t06 bad vip line: $_line"; return 1; }
    [ "$(count_lines "$IFACE_LOG")" -eq 0 ] && [ "$(count_lines "$PFSSH_LOG")" -eq 1 ] \
        && grep -qx 'pfSsh\.php playback pfctxVipApply' "$PFSSH_LOG" \
        || { echo "t06 unexpected live iface/pfSsh call: $(cat "$PFSSH_LOG")"; return 1; }
    grep -q 'RC_RELOAD_IFACE=NO' "$LOG" && grep -q 'added in config\.xml' "$LOG" \
        || { echo "t06 missing expected log lines"; return 1; }
    # Repeat run: strict idempotency (same uniqid/id8, config.xml md5 unchanged).
    _md5=$(file_md5 "$xml_file")
    : > "$XML_ED_LOG"
    run_ctx >/dev/null 2>&1 || { echo "t06 repeat failed"; return 1; }
    [ "$(file_md5 "$xml_file")" = "$_md5" ] && [ "$(pfctx_own_vips "$xml_file")" = "$_own" ] \
        || { echo "t06 not idempotent"; return 1; }
    return 0
}

# ---------------------------------------------------------------- 7
# v6 t02: IPv4 in foreign subnet (with/without _MASK), _NETWORK, network/broadcast,
# forbidden IPv4s, /32 allowed; invalid raw context values never logged.
t07() {
    alias_sandbox t07 || return 1
    write_ctx "ETH0_ALIAS0_IP='203.0.113.10'
ETH0_ALIAS0_MASK='255.255.255.0'
ETH0_ALIAS0_NETWORK='203.0.113.0'
ETH0_ALIAS1_IP='203.0.113.20'
ETH0_ALIAS2_IP='203.0.113.0'
ETH0_ALIAS2_MASK='255.255.255.0'
ETH0_ALIAS3_IP='127.0.0.5'
ETH0_ALIAS3_MASK='255.255.255.0'
ETH0_ALIAS4_IP='BAD_RAW_SECRET_IP'
ETH0_ALIAS5_IP='203.0.113.30'
ETH0_ALIAS5_MASK='255.255.255.255'"
    : > "$LOG"
    run_ctx >/dev/null 2>&1 || { echo "t07 run_ctx failed"; return 1; }
    _own=$(pfctx_own_vips "$xml_file") || return 1
    [ "$(printf '%s\n' "$_own" | wc -l | awk '{print $1}')" -eq 2 ] || { echo "t07 expected 2 valid VIPs got: $_own"; return 1; }
    printf '%s\n' "$_own" | grep -q '^0	0	ipv4	wan	203\.0\.113\.10	24	' || { echo "t07 missing ALIAS0"; return 1; }
    printf '%s\n' "$_own" | grep -q '^0	5	ipv4	wan	203\.0\.113\.30	32	' || { echo "t07 missing ALIAS5 /32"; return 1; }
    ! grep -q 'BAD_RAW_SECRET_IP' "$LOG" || { echo "t07 leaked raw invalid value to log"; return 1; }
    return 0
}

# ---------------------------------------------------------------- 8
# v6 t03: IPv6 + _IP6_ULA + prefix rule (inherit parent subnetv6 if inside, else WARN,
# NO default 128); 3 buckets in one slot; removing _IP6 removes only global IPv6 VIP;
# role without ipaddrv6 skips IPv6 alias with WARN.
t08() {
    alias_sandbox t08 || return 1
    write_ctx ""
    run_ctx >/dev/null 2>&1 || return 1
    # Manually configure primary static IPv6 on wan in config.xml (opt1 has no IPv6).
    "$REAL_XMLSTARLET" ed -L \
        -s "//interfaces/wan" -t elem -n "ipaddrv6" -v "2001:db8::1" \
        -s "//interfaces/wan" -t elem -n "subnetv6" -v "64" \
        "$xml_file" || return 1
    write_ctx "ETH0_ALIAS0_IP='192.0.2.20'
ETH0_ALIAS0_IP6='2001:0db8::0020'
ETH0_ALIAS0_IP6_ULA='fd00::20'
ETH0_ALIAS0_IP6_PREFIX_LENGTH='64'
ETH0_ALIAS1_IP6='2001:db8:99::1'
ETH1_ALIAS0_IP6='2001:db8:1::1'
ETH1_ALIAS0_IP6_PREFIX_LENGTH='64'"
    run_ctx >/dev/null 2>&1 || { echo "t08 run_ctx failed"; return 1; }
    _own=$(pfctx_own_vips "$xml_file") || return 1
    [ "$(printf '%s\n' "$_own" | wc -l | awk '{print $1}')" -eq 3 ] || { echo "t08 expected 3 VIPs got: $_own"; return 1; }
    printf '%s\n' "$_own" | grep -q '^0	0	ipv4	wan	192\.0\.2\.20	24	' || { echo "t08 missing v4"; return 1; }
    printf '%s\n' "$_own" | grep -q '^0	0	ipv6_global	wan	2001:db8::20	64	' || { echo "t08 missing v6 global"; return 1; }
    printf '%s\n' "$_own" | grep -q '^0	0	ipv6_ula	wan	fd00::20	64	' || { echo "t08 missing v6 ula"; return 1; }
    # Remove only _IP6 (keep _IP and _IP6_ULA; also test inheriting parent subnetv6 without _IP6_PREFIX_LENGTH).
    write_ctx "ETH0_ALIAS0_IP='192.0.2.20'
ETH0_ALIAS0_IP6_ULA='fd00::20'
ETH0_ALIAS0_IP6_PREFIX_LENGTH='64'
ETH0_ALIAS2_IP6='2001:db8::30'"
    run_ctx >/dev/null 2>&1 || return 1
    _own2=$(pfctx_own_vips "$xml_file") || return 1
    [ "$(printf '%s\n' "$_own2" | wc -l | awk '{print $1}')" -eq 3 ] || { echo "t08b expected 3 VIPs got: $_own2"; return 1; }
    ! printf '%s\n' "$_own2" | grep -q '2001:db8::20' || { echo "t08b old v6 global not removed"; return 1; }
    printf '%s\n' "$_own2" | grep -q '^0	2	ipv6_global	wan	2001:db8::30	64	' || { echo "t08b inherited subnetv6 missing"; return 1; }
    return 0
}

# ---------------------------------------------------------------- 9
# v6 t04: binding ONLY by x (ETH0_ALIAS5_MAC != ETH0_MAC is not an error), gaps in y,
# replacing ALIAS5 does not touch ALIAS0, ETH overrides ETHERNET.
t09() {
    alias_sandbox t09 || return 1
    write_ctx "ETH0_ALIAS0_IP='192.0.2.20'
ETH0_ALIAS5_IP='192.0.2.25'
ETHERNET0_ALIAS5_IP='192.0.2.99'
ETH0_ALIAS5_MAC='02:ff:ff:ff:ff:99'"
    : > "$LOG"
    run_ctx >/dev/null 2>&1 || return 1
    _own=$(pfctx_own_vips "$xml_file") || return 1
    _u0=$(printf '%s\n' "$_own" | awk -F '\t' '$1=="0" && $2=="0" {print $7}')
    printf '%s\n' "$_own" | grep -q '^0	5	ipv4	wan	192\.0\.2\.25	24	' || { echo "t09 ALIAS5 mismatch: $_own"; return 1; }
    ! grep -q '\[WARN\].*ALIAS5' "$LOG" || { echo "t09 unexpected WARN on ALIAS5_MAC"; return 1; }
    # Replace ALIAS5: ALIAS0 keeps its exact uniqid.
    write_ctx "ETH0_ALIAS0_IP='192.0.2.20'
ETH0_ALIAS5_IP='192.0.2.26'"
    run_ctx >/dev/null 2>&1 || return 1
    _own2=$(pfctx_own_vips "$xml_file") || return 1
    _u0_after=$(printf '%s\n' "$_own2" | awk -F '\t' '$1=="0" && $2=="0" {print $7}')
    [ "$_u0" = "$_u0_after" ] && printf '%s\n' "$_own2" | grep -q '^0	5	ipv4	wan	192\.0\.2\.26	24	' \
        || { echo "t09 ALIAS0 touched or ALIAS5 not updated"; return 1; }
    return 0
}

# ---------------------------------------------------------------- 10
# v6 t05: three slot states (invalid keeps old VIP; empty ETH0_ALIAS0_IP='' removes family;
# EXTERNAL=YES and DETACH=YES remove existing own VIP and do not create new).
t10() {
    alias_sandbox t10 || return 1
    write_ctx "ETH0_ALIAS0_IP='192.0.2.20'
ETH0_ALIAS1_IP='192.0.2.21'
ETH0_ALIAS2_IP='192.0.2.22'
ETH0_ALIAS3_IP='192.0.2.23'"
    run_ctx >/dev/null 2>&1 || return 1
    [ "$(pfctx_own_vips "$xml_file" | wc -l | awk '{print $1}')" -eq 4 ] || return 1
    # ALIAS0: invalid IP -> old 192.0.2.20 MUST stay;
    # ALIAS1: empty IP='' with _MASK present -> family absent -> removed;
    # ALIAS2: EXTERNAL=YES -> removed; ALIAS3: DETACH=YES -> removed;
    # ALIAS4: EXTERNAL=YES (new) -> not created.
    write_ctx "ETH0_ALIAS0_IP='999.9.9.9'
ETH0_ALIAS1_IP=''
ETH0_ALIAS1_MASK='255.255.255.0'
ETH0_ALIAS2_IP='192.0.2.22'
ETH0_ALIAS2_EXTERNAL='YES'
ETH0_ALIAS3_IP='192.0.2.23'
ETH0_ALIAS3_DETACH='YES'
ETH0_ALIAS4_IP='192.0.2.24'
ETH0_ALIAS4_EXTERNAL='true'"
    run_ctx >/dev/null 2>&1 || return 1
    _own=$(pfctx_own_vips "$xml_file") || return 1
    [ "$(printf '%s\n' "$_own" | wc -l | awk '{print $1}')" -eq 1 ] \
        && printf '%s\n' "$_own" | grep -q '^0	0	ipv4	wan	192\.0\.2\.20	24	' \
        || { echo "t10 unexpected VIPs: $_own"; return 1; }
    return 0
}

# ---------------------------------------------------------------- 11
# v6 t06: NIC index x change (ETH1 -> ETH0 on same role/IP) retags descr in place
# keeping uniqid/id8 even with _vip<uniqid> ref; ambiguous multiple old VIPs -> WARN, no change.
t11() {
    alias_sandbox t11 || return 1
    write_ctx "ETH1_ALIAS0_IP='198.51.100.20'"
    run_ctx >/dev/null 2>&1 || return 1
    _own=$(pfctx_own_vips "$xml_file") || return 1
    _uid=$(printf '%s\n' "$_own" | awk -F '\t' '{print $7}')
    _id8=$(printf '%s\n' "$_own" | awk -F '\t' '{print $8}')
    # Add an OpenVPN _vip<uniqid> reference so replacement would be blocked, only retag succeeds.
    "$REAL_XMLSTARLET" ed -L \
        -s "/pfsense" -t elem -n "openvpn" -v "" \
        -s "/pfsense/openvpn" -t elem -n "openvpn-server" -v "" \
        -s "/pfsense/openvpn/openvpn-server" -t elem -n "interface" -v "_vip${_uid}" \
        "$xml_file" || return 1
    # Now NIC 02:00:00:00:00:20 (opt1) moves to index ETH0 in context with same IP.
    cat > "$d/mnt/context.sh" <<'EOF'
PF_CONTEXT='YES'
NETWORK='YES'
ETH0_MAC='02:00:00:00:00:20'
ETH0_IP='198.51.100.10'
ETH0_MASK='255.255.255.0'
ETH0_TYPE='opt1'
ETH0_ALIAS0_IP='198.51.100.20'
ETH1_MAC='02:00:00:00:00:10'
ETH1_IP='192.0.2.10'
ETH1_MASK='255.255.255.0'
ETH1_TYPE='wan'
EOF
    run_ctx >/dev/null 2>&1 || return 1
    _own2=$(pfctx_own_vips "$xml_file") || return 1
    printf '%s\n' "$_own2" | grep -q "^0	0	ipv4	opt1	198\.51\.100\.20	24	${_uid}	${_id8}$" \
        || { echo "t11 retag failed: $_own2"; return 1; }
    # Ambiguity: inject a second absent own VIP with the same role & address.
    "$REAL_XMLSTARLET" ed -L \
        -s "/pfsense/virtualip" -t elem -n "vip" -v "" \
        -s "/pfsense/virtualip/vip[last()]" -t elem -n "mode" -v "ipalias" \
        -s "/pfsense/virtualip/vip[last()]" -t elem -n "interface" -v "opt1" \
        -s "/pfsense/virtualip/vip[last()]" -t elem -n "uniqid" -v "68a1b2c3d4eff" \
        -s "/pfsense/virtualip/vip[last()]" -t elem -n "descr" -v "pfcontext ETH2_ALIAS0 #11223344" \
        -s "/pfsense/virtualip/vip[last()]" -t elem -n "type" -v "single" \
        -s "/pfsense/virtualip/vip[last()]" -t elem -n "subnet_bits" -v "24" \
        -s "/pfsense/virtualip/vip[last()]" -t elem -n "subnet" -v "198.51.100.20" \
        "$xml_file" || return 1
    cat > "$d/mnt/context.sh" <<'EOF'
PF_CONTEXT='YES'
NETWORK='YES'
ETH3_MAC='02:00:00:00:00:20'
ETH3_IP='198.51.100.10'
ETH3_MASK='255.255.255.0'
ETH3_TYPE='opt1'
ETH3_ALIAS0_IP='198.51.100.20'
ETH1_MAC='02:00:00:00:00:10'
ETH1_IP='192.0.2.10'
ETH1_MASK='255.255.255.0'
ETH1_TYPE='wan'
EOF
    _before=$(pfctx_own_vips "$xml_file")
    : > "$LOG"
    run_ctx >/dev/null 2>&1 || return 1
    [ "$(pfctx_own_vips "$xml_file")" = "$_before" ] && grep -q '\[WARN\].*ambiguous' "$LOG" \
        || { echo "t11 ambiguous retag modified VIPs or missing WARN"; return 1; }
    return 0
}

# ---------------------------------------------------------------- 12
# v6 t07: D10-4 reference blocking on replacement/removal (_vip<uniqid> and address in NAT/alias);
# non-matching 10.0.0.10 and descr/revision do NOT block.
t12() {
    alias_sandbox t12 || return 1
    write_ctx "ETH0_ALIAS0_IP='192.0.2.20'"
    run_ctx >/dev/null 2>&1 || return 1
    _uid=$(pfctx_own_vips "$xml_file" | awk -F '\t' '{print $7}')
    "$REAL_XMLSTARLET" ed -L \
        -s "/pfsense" -t elem -n "nat" -v "" \
        -s "/pfsense/nat" -t elem -n "rule" -v "" \
        -s "/pfsense/nat/rule" -t elem -n "target" -v "192.0.2.20/32" \
        "$xml_file" || return 1
    # Attempt to replace 192.0.2.20 -> 192.0.2.21: entire replacement MUST be blocked.
    write_ctx "ETH0_ALIAS0_IP='192.0.2.21'"
    : > "$LOG"
    run_ctx >/dev/null 2>&1 || return 1
    _own=$(pfctx_own_vips "$xml_file")
    [ "$(printf '%s\n' "$_own" | wc -l | awk '{print $1}')" -eq 1 ] \
        && printf '%s\n' "$_own" | grep -q "^0	0	ipv4	wan	192\.0\.2\.20	24	${_uid}	" \
        && grep -q '\[WARN\].*referenced' "$LOG" \
        || { echo "t12 referenced replacement not blocked: $_own"; return 1; }
    # Remove NAT ref and put 192.0.2.200 + descr mention -> replacement MUST succeed.
    "$REAL_XMLSTARLET" ed -L -u "/pfsense/nat/rule/target" -v "192.0.2.200" \
        -s "/pfsense/nat/rule" -t elem -n "descr" -v "old 192.0.2.20 _vip${_uid}" "$xml_file" || return 1
    run_ctx >/dev/null 2>&1 || return 1
    pfctx_own_vips "$xml_file" | grep -q '^0	0	ipv4	wan	192\.0\.2\.21	24	' \
        || { echo "t12 unreferenced replacement failed"; return 1; }
    return 0
}

# ---------------------------------------------------------------- 13
# v6 t08: address change without refs gets new uniqid/id8; mask-only change preserves both.
t13() {
    alias_sandbox t13 || return 1
    write_ctx "ETH0_ALIAS0_IP='192.0.2.20'
ETH0_ALIAS0_MASK='255.255.255.0'"
    run_ctx >/dev/null 2>&1 || return 1
    _u1=$(pfctx_own_vips "$xml_file" | awk -F '\t' '{print $7}')
    _i1=$(pfctx_own_vips "$xml_file" | awk -F '\t' '{print $8}')
    # Mask-only change -> same uniqid and id8, subnet_bits=32.
    write_ctx "ETH0_ALIAS0_IP='192.0.2.20'
ETH0_ALIAS0_MASK='255.255.255.255'"
    run_ctx >/dev/null 2>&1 || return 1
    pfctx_own_vips "$xml_file" | grep -q "^0	0	ipv4	wan	192\.0\.2\.20	32	${_u1}	${_i1}$" \
        || { echo "t13 mask-only change altered uniqid/id8"; return 1; }
    # Address change without refs -> new uniqid and new id8.
    write_ctx "ETH0_ALIAS0_IP='192.0.2.21'
ETH0_ALIAS0_MASK='255.255.255.255'"
    run_ctx >/dev/null 2>&1 || return 1
    _u2=$(pfctx_own_vips "$xml_file" | awk -F '\t' '{print $7}')
    _i2=$(pfctx_own_vips "$xml_file" | awk -F '\t' '{print $8}')
    [ -n "$_u2" ] && [ "$_u2" != "$_u1" ] && [ "$_i2" != "$_i1" ] \
        || { echo "t13 addr change reused uniqid/id8"; return 1; }
    return 0
}

# ---------------------------------------------------------------- 14
# v6 t09: global conflicts (foreign VIP, ETHx_IP of another NIC, duplicate), bridge member,
# role without static IP; foreign VIP untouched.
t14() {
    alias_sandbox t14 || return 1
    write_ctx ""
    run_ctx >/dev/null 2>&1 || return 1
    # Inject a foreign VIP 192.0.2.50 on wan.
    "$REAL_XMLSTARLET" ed -L \
        -s "/pfsense" -t elem -n "virtualip" -v "" \
        -s "/pfsense/virtualip" -t elem -n "vip" -v "" \
        -s "/pfsense/virtualip/vip" -t elem -n "mode" -v "carp" \
        -s "/pfsense/virtualip/vip" -t elem -n "interface" -v "wan" \
        -s "/pfsense/virtualip/vip" -t elem -n "uniqid" -v "68a1b2c3d4f01" \
        -s "/pfsense/virtualip/vip" -t elem -n "descr" -v "Admin CARP" \
        -s "/pfsense/virtualip/vip" -t elem -n "type" -v "single" \
        -s "/pfsense/virtualip/vip" -t elem -n "subnet_bits" -v "24" \
        -s "/pfsense/virtualip/vip" -t elem -n "subnet" -v "192.0.2.50" \
        "$xml_file" || return 1
    # ALIAS0 conflicts with foreign CARP, ALIAS1 conflicts with ETH1_IP, ALIAS2 valid, ALIAS3 dup of ALIAS2.
    write_ctx "ETH0_ALIAS0_IP='192.0.2.50'
ETH0_ALIAS1_IP='198.51.100.10'
ETH0_ALIAS1_MASK='255.255.255.0'
ETH0_ALIAS2_IP='192.0.2.60'
ETH0_ALIAS3_IP='192.0.2.60'"
    run_ctx >/dev/null 2>&1 || return 1
    _own=$(pfctx_own_vips "$xml_file")
    [ "$(printf '%s\n' "$_own" | wc -l | awk '{print $1}')" -eq 1 ] \
        && printf '%s\n' "$_own" | grep -q '^0	2	ipv4	wan	192\.0\.2\.60	24	' \
        || { echo "t14 conflict check failed: $_own"; return 1; }
    [ "$(xsel "//virtualip/vip[uniqid='68a1b2c3d4f01']/subnet" "$xml_file")" = "192.0.2.50" ] \
        || { echo "t14 foreign VIP altered"; return 1; }
    return 0
}

# ---------------------------------------------------------------- 15
# v6 t10: role pinning D10-6 (ONLY own VIPs): staying own VIP pins opt1 without cancelling wan;
# simultaneously removed own VIP frees opt1 in the same run; foreign VIP does NOT pin;
# pfctx_own_vips failure pins all VIP roles and skips alias changes.
t15() {
    alias_sandbox t15 || return 1
    write_ctx "ETH1_ALIAS0_IP='198.51.100.20'"
    run_ctx >/dev/null 2>&1 || return 1
    # Try to move opt1's NIC to opt2 while own VIP stays -> opt1 stays on vtnet1, wan updates to .11.
    cat > "$d/mnt/context.sh" <<'EOF'
PF_CONTEXT='YES'
NETWORK='YES'
ETH0_MAC='02:00:00:00:00:10'
ETH0_IP='192.0.2.11'
ETH0_MASK='255.255.255.0'
ETH0_TYPE='wan'
ETH1_MAC='02:00:00:00:00:20'
ETH1_IP='198.51.100.10'
ETH1_MASK='255.255.255.0'
ETH1_TYPE='opt2'
ETH1_ALIAS0_IP='198.51.100.20'
EOF
    : > "$LOG"
    run_ctx >/dev/null 2>&1 || { echo "t15 pinned run failed"; return 1; }
    [ "$(xsel '//interfaces/wan/ipaddr' "$xml_file")" = "192.0.2.11" ] \
        && [ "$(xsel '//interfaces/opt1/if' "$xml_file")" = "vtnet1" ] \
        && [ -z "$(xsel '//interfaces/opt2/if' "$xml_file")" ] \
        && grep -q '\[WARN\].*held by an owned IP Alias VIP' "$LOG" \
        || { echo "t15 pinning failed"; return 1; }
    # Now remove ETH1_ALIAS0_IP at the SAME time as moving NIC to opt2 -> VIP removed, role moves to opt2!
    cat > "$d/mnt/context.sh" <<'EOF'
PF_CONTEXT='YES'
NETWORK='YES'
ETH0_MAC='02:00:00:00:00:10'
ETH0_IP='192.0.2.11'
ETH0_MASK='255.255.255.0'
ETH0_TYPE='wan'
ETH1_MAC='02:00:00:00:00:20'
ETH1_IP='198.51.100.10'
ETH1_MASK='255.255.255.0'
ETH1_TYPE='opt2'
EOF
    run_ctx >/dev/null 2>&1 || { echo "t15 unpin run failed"; return 1; }
    [ -z "$(pfctx_own_vips "$xml_file")" ] && [ "$(xsel '//interfaces/opt2/if' "$xml_file")" = "vtnet1" ] \
        || { echo "t15 simultaneous removal did not free role"; return 1; }
    # Fail-closed when pfctx_own_vips fails (php fails while VIP exists): VIP roles pinned, no alias changes.
    "$REAL_XMLSTARLET" ed -L \
        -s "/pfsense/virtualip" -t elem -n "vip" -v "" \
        -s "/pfsense/virtualip/vip[last()]" -t elem -n "mode" -v "ipalias" \
        -s "/pfsense/virtualip/vip[last()]" -t elem -n "interface" -v "opt2" \
        -s "/pfsense/virtualip/vip[last()]" -t elem -n "uniqid" -v "68a1b2c3d4f09" \
        -s "/pfsense/virtualip/vip[last()]" -t elem -n "descr" -v "Foreign VIP" \
        -s "/pfsense/virtualip/vip[last()]" -t elem -n "type" -v "single" \
        -s "/pfsense/virtualip/vip[last()]" -t elem -n "subnet_bits" -v "24" \
        -s "/pfsense/virtualip/vip[last()]" -t elem -n "subnet" -v "198.51.100.55" \
        "$xml_file" || return 1
    cat > "$d/mnt/context.sh" <<'EOF'
PF_CONTEXT='YES'
NETWORK='YES'
ETH0_MAC='02:00:00:00:00:10'
ETH0_IP='192.0.2.12'
ETH0_MASK='255.255.255.0'
ETH0_TYPE='wan'
ETH1_MAC='02:00:00:00:00:20'
ETH1_IP='198.51.100.10'
ETH1_MASK='255.255.255.0'
ETH1_TYPE='opt3'
EOF
    : > "$d/php.fail"; : > "$LOG"
    run_ctx >/dev/null 2>&1 || true
    rm -f "$d/php.fail"
    [ "$(xsel '//interfaces/opt2/if' "$xml_file")" = "vtnet1" ] \
        && [ -z "$(xsel '//interfaces/opt3/if' "$xml_file")" ] \
        && grep -q '\[WARN\].*VIP roles pinned' "$LOG" \
        || { echo "t15 pfctx_own_vips error did not pin VIP role"; return 1; }
    # With php working again and NO alias vars: foreign VIP does NOT pin opt2 -> moves to opt3 as before.
    run_ctx >/dev/null 2>&1 || return 1
    [ "$(xsel '//interfaces/opt3/if' "$xml_file")" = "vtnet1" ] \
        || { echo "t15 foreign VIP unexpectedly pinned role"; return 1; }
    return 0
}

# ---------------------------------------------------------------- 16
# v6 t11: --early writes VIPs in one commit; PF_CONTEXT=NO and NETWORK=NO keep VIPs;
# xml ed error during alias staging leaves config.xml without partial alias edits.
t16() {
    alias_sandbox t16 || return 1
    write_ctx "ETH0_ALIAS0_IP='192.0.2.20'"
    run_ctx --early >/dev/null 2>&1 || { echo "t16 early failed"; return 1; }
    pfctx_own_vips "$xml_file" | grep -q '^0	0	ipv4	wan	192\.0\.2\.20	24	' \
        || { echo "t16 early did not write VIP"; return 1; }
    # PF_CONTEXT=NO keeps VIP.
    cat > "$d/mnt/context.sh" <<'EOF'
PF_CONTEXT='NO'
NETWORK='YES'
EOF
    run_ctx >/dev/null 2>&1 || return 1
    pfctx_own_vips "$xml_file" | grep -q '^0	0	ipv4	wan	192\.0\.2\.20	24	' \
        || { echo "t16 PF_CONTEXT=NO dropped VIP"; return 1; }
    # NETWORK=NO keeps VIP.
    cat > "$d/mnt/context.sh" <<'EOF'
PF_CONTEXT='YES'
NETWORK='NO'
EOF
    run_ctx >/dev/null 2>&1 || return 1
    pfctx_own_vips "$xml_file" | grep -q '^0	0	ipv4	wan	192\.0\.2\.20	24	' \
        || { echo "t16 NETWORK=NO dropped VIP"; return 1; }
    # xml ed failure during alias staging leaves existing VIP intact (no partial edits).
    write_ctx "ETH0_ALIAS0_IP='192.0.2.21'
ETH0_ALIAS1_IP='192.0.2.22'"
    : > "$d/xmled.fail"; : > "$LOG"
    run_ctx >/dev/null 2>&1 || true
    rm -f "$d/xmled.fail"
    _own=$(pfctx_own_vips "$xml_file")
    [ "$(printf '%s\n' "$_own" | wc -l | awk '{print $1}')" -eq 1 ] \
        && printf '%s\n' "$_own" | grep -q '^0	0	ipv4	wan	192\.0\.2\.20	24	' \
        || { echo "t16 xmled fail left partial edits: $_own"; return 1; }
    return 0
}

# ---------------------------------------------------------------- 17
# contract_change_1: NIC + alias removed from host and context together -> optN and own VIP
# removed in one commit (normal run; --early refuses role removal and keeps both); violating
# any of conditions 2-4 (MAC in context, alias in context/referenced, foreign VIP on same role)
# keeps both role and VIP with WARN.
t17() {
    # (a) All 4 conditions met (normal run): opt1 and its own VIP removed together in one commit.
    alias_sandbox t17a || return 1
    write_ctx "ETH1_ALIAS0_IP='198.51.100.20'"
    run_ctx >/dev/null 2>&1 || return 1
    rm -rf "$d/net/ifaces/vtnet1"
    sed -i '/^vtnet1$/d' "$d/net/if_order" 2>/dev/null || true
    cat > "$d/mnt/context.sh" <<'EOF'
PF_CONTEXT='YES'
NETWORK='YES'
ETH0_MAC='02:00:00:00:00:10'
ETH0_IP='192.0.2.10'
ETH0_MASK='255.255.255.0'
ETH0_TYPE='wan'
EOF
    run_ctx >/dev/null 2>&1 || { echo "t17a normal run failed"; return 1; }
    [ -z "$(xsel '//interfaces/opt1/if' "$xml_file")" ] && [ -z "$(pfctx_own_vips "$xml_file")" ] \
        || { echo "t17a opt1 or VIP remained"; return 1; }
    # (b) Same in --early (after iface-remap kept opt1): early pins opt1+VIP so WAN updates
    # cleanly (rc=0, opt1 and VIP intact), then normal run removes opt1 and VIP together!
    alias_sandbox t17b || return 1
    write_ctx "ETH1_ALIAS0_IP='198.51.100.20'"
    run_ctx >/dev/null 2>&1 || return 1
    rm -rf "$d/net/ifaces/vtnet1"
    sed -i '/^vtnet1$/d' "$d/net/if_order" 2>/dev/null || true
    cat > "$d/mnt/context.sh" <<'EOF'
PF_CONTEXT='YES'
NETWORK='YES'
ETH0_MAC='02:00:00:00:00:10'
ETH0_IP='192.0.2.15'
ETH0_MASK='255.255.255.0'
ETH0_TYPE='wan'
EOF
    run_ctx --early >/dev/null 2>&1 || { echo "t17b early failed instead of updating WAN"; return 1; }
    [ "$(xsel '//interfaces/wan/ipaddr' "$xml_file")" = "192.0.2.15" ] \
        && [ "$(xsel '//interfaces/opt1/if' "$xml_file")" = "vtnet1" ] \
        && pfctx_own_vips "$xml_file" | grep -q '^1	0	ipv4	opt1	198\.51\.100\.20	24	' \
        || { echo "t17b early did not update WAN while keeping opt1+VIP"; return 1; }
    run_ctx >/dev/null 2>&1 || { echo "t17b normal follow-up failed"; return 1; }
    [ -z "$(xsel '//interfaces/opt1/if' "$xml_file")" ] && [ -z "$(pfctx_own_vips "$xml_file")" ] \
        || { echo "t17b normal follow-up did not remove opt1+VIP together"; return 1; }
    # (c) Condition 2 violated: vtnet1 missing on host, but ETH1_MAC still in context -> keep both, WARN.
    alias_sandbox t17c || return 1
    write_ctx "ETH1_ALIAS0_IP='198.51.100.20'"
    run_ctx >/dev/null 2>&1 || return 1
    rm -rf "$d/net/ifaces/vtnet1"
    sed -i '/^vtnet1$/d' "$d/net/if_order" 2>/dev/null || true
    write_ctx ""
    : > "$LOG"
    run_ctx >/dev/null 2>&1 || return 1
    [ "$(xsel '//interfaces/opt1/if' "$xml_file")" = "vtnet1" ] \
        && pfctx_own_vips "$xml_file" | grep -q '^1	0	ipv4	opt1	198\.51\.100\.20	24	' \
        && grep -q '\[WARN\]' "$LOG" \
        || { echo "t17c cond2 did not keep opt1+VIP"; return 1; }
    # (d) Condition 3 violated: vtnet1 and ETH1_MAC gone, but VIP is referenced -> keep both, WARN.
    alias_sandbox t17d || return 1
    write_ctx "ETH1_ALIAS0_IP='198.51.100.20'"
    run_ctx >/dev/null 2>&1 || return 1
    "$REAL_XMLSTARLET" ed -L \
        -s "/pfsense" -t elem -n "aliases" -v "" \
        -s "/pfsense/aliases" -t elem -n "alias" -v "" \
        -s "/pfsense/aliases/alias" -t elem -n "address" -v "198.51.100.20" \
        "$xml_file" || return 1
    rm -rf "$d/net/ifaces/vtnet1"
    sed -i '/^vtnet1$/d' "$d/net/if_order" 2>/dev/null || true
    cat > "$d/mnt/context.sh" <<'EOF'
PF_CONTEXT='YES'
NETWORK='YES'
ETH0_MAC='02:00:00:00:00:10'
ETH0_IP='192.0.2.10'
ETH0_MASK='255.255.255.0'
ETH0_TYPE='wan'
EOF
    : > "$LOG"
    run_ctx >/dev/null 2>&1 || return 1
    [ "$(xsel '//interfaces/opt1/if' "$xml_file")" = "vtnet1" ] \
        && pfctx_own_vips "$xml_file" | grep -q '^1	0	ipv4	opt1	198\.51\.100\.20	24	' \
        && grep -q '\[WARN\]' "$LOG" \
        || { echo "t17d cond3 did not keep opt1+VIP"; return 1; }
    # (e) Condition 4 violated: vtnet1 and ETH1_MAC gone, own VIP unreferenced, but foreign VIP on opt1 -> keep both, WARN.
    alias_sandbox t17e || return 1
    write_ctx "ETH1_ALIAS0_IP='198.51.100.20'"
    run_ctx >/dev/null 2>&1 || return 1
    "$REAL_XMLSTARLET" ed -L \
        -s "/pfsense/virtualip" -t elem -n "vip" -v "" \
        -s "/pfsense/virtualip/vip[last()]" -t elem -n "mode" -v "ipalias" \
        -s "/pfsense/virtualip/vip[last()]" -t elem -n "interface" -v "opt1" \
        -s "/pfsense/virtualip/vip[last()]" -t elem -n "uniqid" -v "68a1b2c3d4f77" \
        -s "/pfsense/virtualip/vip[last()]" -t elem -n "descr" -v "Foreign opt1 VIP" \
        -s "/pfsense/virtualip/vip[last()]" -t elem -n "type" -v "single" \
        -s "/pfsense/virtualip/vip[last()]" -t elem -n "subnet_bits" -v "24" \
        -s "/pfsense/virtualip/vip[last()]" -t elem -n "subnet" -v "198.51.100.77" \
        "$xml_file" || return 1
    rm -rf "$d/net/ifaces/vtnet1"
    sed -i '/^vtnet1$/d' "$d/net/if_order" 2>/dev/null || true
    cat > "$d/mnt/context.sh" <<'EOF'
PF_CONTEXT='YES'
NETWORK='YES'
ETH0_MAC='02:00:00:00:00:10'
ETH0_IP='192.0.2.10'
ETH0_MASK='255.255.255.0'
ETH0_TYPE='wan'
EOF
    : > "$LOG"
    run_ctx >/dev/null 2>&1 || return 1
    [ "$(xsel '//interfaces/opt1/if' "$xml_file")" = "vtnet1" ] \
        && pfctx_own_vips "$xml_file" | grep -q '^1	0	ipv4	opt1	198\.51\.100\.20	24	' \
        && [ "$(xsel "//virtualip/vip[uniqid='68a1b2c3d4f77']/subnet" "$xml_file")" = "198.51.100.77" ] \
        && grep -q '\[WARN\]' "$LOG" \
        || { echo "t17e cond4 did not keep opt1+VIPs"; return 1; }
    return 0
}

# ---------------------------------------------------------------- 18
# r2 defect 1 (IFS TAB collapsing empty fields):
# (a) parent role without <spoofmac> still resolves ipaddr/subnet;
# (b) parent role with ONLY IPv6 (empty ipaddr/subnet) still resolves ipaddrv6/subnetv6;
# (c) foreign VIP without <uniqid> still blocks conflicting alias address.
t18() {
    # (a) Parent without <spoofmac> + (c) foreign VIP without <uniqid>.
    alias_sandbox t18a || return 1
    write_ctx ""
    run_ctx >/dev/null 2>&1 || return 1
    "$REAL_XMLSTARLET" ed -L \
        -d "//interfaces/opt1/spoofmac" \
        -s "/pfsense" -t elem -n "virtualip" -v "" \
        -s "/pfsense/virtualip" -t elem -n "vip" -v "" \
        -s "/pfsense/virtualip/vip" -t elem -n "mode" -v "proxyarp" \
        -s "/pfsense/virtualip/vip" -t elem -n "interface" -v "wan" \
        -s "/pfsense/virtualip/vip" -t elem -n "type" -v "single" \
        -s "/pfsense/virtualip/vip" -t elem -n "subnet_bits" -v "32" \
        -s "/pfsense/virtualip/vip" -t elem -n "subnet" -v "192.0.2.77" \
        -s "/pfsense/virtualip/vip" -t elem -n "descr" -v "Foreign ProxyARP no uniqid" \
        "$xml_file" || return 1
    # ETH1 has no IP/MASK in context (preserved from XML without spoofmac), ETH0 tries conflicting 192.0.2.77.
    cat > "$d/mnt/context.sh" <<'EOF'
PF_CONTEXT='YES'
NETWORK='YES'
ETH0_MAC='02:00:00:00:00:10'
ETH0_IP='192.0.2.10'
ETH0_MASK='255.255.255.0'
ETH0_TYPE='wan'
ETH0_ALIAS0_IP='192.0.2.77'
ETH1_MAC='02:00:00:00:00:20'
ETH1_TYPE='opt1'
ETH1_ALIAS0_IP='198.51.100.30'
EOF
    run_ctx >/dev/null 2>&1 || { echo "t18a run_ctx failed"; return 1; }
    _own=$(pfctx_own_vips "$xml_file")
    printf '%s\n' "$_own" | grep -q '^1	0	ipv4	opt1	198\.51\.100\.30	24	' \
        || { echo "t18a parent without spoofmac failed: $_own"; return 1; }
    ! printf '%s\n' "$_own" | grep -q '192\.0\.2\.77' \
        || { echo "t18a foreign VIP without uniqid was duplicated: $_own"; return 1; }
    # (b) Parent role with ONLY IPv6 (empty ipaddr/subnet) -> IPv6 alias succeeds.
    alias_sandbox t18b || return 1
    write_ctx ""
    run_ctx >/dev/null 2>&1 || return 1
    "$REAL_XMLSTARLET" ed -L \
        -d "//interfaces/opt1/ipaddr" -d "//interfaces/opt1/subnet" \
        -s "//interfaces/opt1" -t elem -n "ipaddrv6" -v "2001:db8:5::1" \
        -s "//interfaces/opt1" -t elem -n "subnetv6" -v "64" \
        "$xml_file" || return 1
    cat > "$d/mnt/context.sh" <<'EOF'
PF_CONTEXT='YES'
NETWORK='YES'
ETH0_MAC='02:00:00:00:00:10'
ETH0_IP='192.0.2.10'
ETH0_MASK='255.255.255.0'
ETH0_TYPE='wan'
ETH1_MAC='02:00:00:00:00:20'
ETH1_TYPE='opt1'
ETH1_ALIAS0_IP6='2001:db8:5::20'
EOF
    run_ctx >/dev/null 2>&1 || { echo "t18b run_ctx failed"; return 1; }
    pfctx_own_vips "$xml_file" | grep -q '^1	0	ipv6_global	opt1	2001:db8:5::20	64	' \
        || { echo "t18b IPv6-only parent failed: $(pfctx_own_vips "$xml_file")"; return 1; }
    return 0
}

# ---------------------------------------------------------------- 19
# r2 defect 2 (unpinned role + failed VIP deletion MUST cancel network commit):
# (a) xml ed fails during joint opt1+VIP removal -> config.xml unchanged (opt1 NOT deleted);
# (b) xml ed fails during role move opt1->opt2 with simultaneous VIP removal -> config.xml unchanged.
t19() {
    # (a) Joint removal where xml ed fails only on /pfsense/virtualip/vip delete.
    alias_sandbox t19a || return 1
    write_ctx "ETH1_ALIAS0_IP='198.51.100.20'"
    run_ctx >/dev/null 2>&1 || return 1
    rm -rf "$d/net/ifaces/vtnet1"
    sed -i '/^vtnet1$/d' "$d/net/if_order" 2>/dev/null || true
    cat > "$d/mnt/context.sh" <<'EOF'
PF_CONTEXT='YES'
NETWORK='YES'
ETH0_MAC='02:00:00:00:00:10'
ETH0_IP='192.0.2.10'
ETH0_MASK='255.255.255.0'
ETH0_TYPE='wan'
EOF
    _md5=$(file_md5 "$xml_file")
    _rc=0
    ( export MOCK_XML_ED_FAIL_PAT="virtualip"; run_ctx ) >/dev/null 2>&1 || _rc=$?
    [ "$_rc" -ne 0 ] && [ "$(file_md5 "$xml_file")" = "$_md5" ] \
        && [ "$(xsel '//interfaces/opt1/if' "$xml_file")" = "vtnet1" ] \
        || { echo "t19a joint removal committed network despite VIP delete fail: rc=$_rc"; return 1; }
    # (b) Role move opt1 -> opt2 with simultaneous VIP removal where xml ed fails on virtualip.
    alias_sandbox t19b || return 1
    write_ctx "ETH1_ALIAS0_IP='198.51.100.20'"
    run_ctx >/dev/null 2>&1 || return 1
    cat > "$d/mnt/context.sh" <<'EOF'
PF_CONTEXT='YES'
NETWORK='YES'
ETH0_MAC='02:00:00:00:00:10'
ETH0_IP='192.0.2.10'
ETH0_MASK='255.255.255.0'
ETH0_TYPE='wan'
ETH1_MAC='02:00:00:00:00:20'
ETH1_IP='198.51.100.10'
ETH1_MASK='255.255.255.0'
ETH1_TYPE='opt2'
EOF
    _md5=$(file_md5 "$xml_file")
    _rc=0
    ( export MOCK_XML_ED_FAIL_PAT="virtualip"; run_ctx ) >/dev/null 2>&1 || _rc=$?
    [ "$_rc" -ne 0 ] && [ "$(file_md5 "$xml_file")" = "$_md5" ] \
        && [ "$(xsel '//interfaces/opt1/if' "$xml_file")" = "vtnet1" ] \
        && [ -z "$(xsel '//interfaces/opt2/if' "$xml_file")" ] \
        || { echo "t19b role move committed despite VIP delete fail: rc=$_rc"; return 1; }
    return 0
}

# ---------------------------------------------------------------- 20
# r2 point 4: dangling own VIP (its role is absent from //interfaces/* and not in joint removal)
# is removed in State 1 when unreferenced, with an explicit log record.
t20() {
    alias_sandbox t20 || return 1
    write_ctx ""
    run_ctx >/dev/null 2>&1 || return 1
    "$REAL_XMLSTARLET" ed -L \
        -s "/pfsense" -t elem -n "virtualip" -v "" \
        -s "/pfsense/virtualip" -t elem -n "vip" -v "" \
        -s "/pfsense/virtualip/vip" -t elem -n "mode" -v "ipalias" \
        -s "/pfsense/virtualip/vip" -t elem -n "interface" -v "opt9" \
        -s "/pfsense/virtualip/vip" -t elem -n "uniqid" -v "68a1b2c3d4f99" \
        -s "/pfsense/virtualip/vip" -t elem -n "descr" -v "pfcontext ETH9_ALIAS0 #99887766" \
        -s "/pfsense/virtualip/vip" -t elem -n "type" -v "single" \
        -s "/pfsense/virtualip/vip" -t elem -n "subnet_bits" -v "24" \
        -s "/pfsense/virtualip/vip" -t elem -n "subnet" -v "203.0.113.99" \
        "$xml_file" || return 1
    : > "$LOG"
    run_ctx >/dev/null 2>&1 || { echo "t20 run_ctx failed"; return 1; }
    [ -z "$(pfctx_own_vips "$xml_file")" ] && grep -q 'dangling own VIP' "$LOG" \
        || { echo "t20 dangling own VIP not removed or not logged"; return 1; }
    return 0
}

# ---------------------------------------------------------------- 21
# r3 #1: pfctx_xml_count error in _ctx_alias_scan_xml AND xml sel error in pfctx_own_vips
# failure branch must refuse network commit (TRANSIENT) before live changes.
t21() {
    # (a) pfctx_xml_count '/pfsense/virtualip/vip' fails -> rc=1, config.xml untouched, no live ifconfig.
    alias_sandbox t21a || return 1
    write_ctx "ETH0_ALIAS0_IP='192.0.2.20'"
    run_ctx >/dev/null 2>&1 || return 1
    cat > "$d/mnt/context.sh" <<'EOF'
PF_CONTEXT='YES'
NETWORK='YES'
ETH0_MAC='02:00:00:00:00:10'
ETH0_IP='192.0.2.15'
ETH0_MASK='255.255.255.0'
ETH0_TYPE='wan'
EOF
    _md5=$(file_md5 "$xml_file")
    : > "$IFACE_LOG"
    _rc=0
    ( export MOCK_XML_SEL_FAIL_PAT="count(/pfsense/virtualip/vip)"; run_ctx ) >/dev/null 2>&1 || _rc=$?
    [ "$_rc" -ne 0 ] && [ "$(file_md5 "$xml_file")" = "$_md5" ] && [ "$(count_lines "$IFACE_LOG")" -eq 0 ] \
        || { echo "t21a vip count fail did not abort before live: rc=$_rc ifaces=$(count_lines "$IFACE_LOG")"; return 1; }
    # (b) pfctx_own_vips fails AND fallback xml sel of VIP roles fails -> rc=1, config.xml untouched, no live ifconfig.
    alias_sandbox t21b || return 1
    write_ctx "ETH0_ALIAS0_IP='192.0.2.20'"
    run_ctx >/dev/null 2>&1 || return 1
    cat > "$d/mnt/context.sh" <<'EOF'
PF_CONTEXT='YES'
NETWORK='YES'
ETH0_MAC='02:00:00:00:00:10'
ETH0_IP='192.0.2.15'
ETH0_MASK='255.255.255.0'
ETH0_TYPE='wan'
EOF
    _md5=$(file_md5 "$xml_file")
    : > "$IFACE_LOG"
    : > "$d/php.fail"
    _rc=0
    ( export MOCK_XML_SEL_FAIL_PAT="/pfsense/virtualip/vip/interface"; run_ctx ) >/dev/null 2>&1 || _rc=$?
    rm -f "$d/php.fail"
    [ "$_rc" -ne 0 ] && [ "$(file_md5 "$xml_file")" = "$_md5" ] && [ "$(count_lines "$IFACE_LOG")" -eq 0 ] \
        || { echo "t21b vip roles read fail did not abort before live: rc=$_rc ifaces=$(count_lines "$IFACE_LOG")"; return 1; }
    return 0
}

# ---------------------------------------------------------------- 22
# r3 #2: atomic replacement invariant (DELETE never without its ADD):
# (a) random_bytes generator failure during address replacement keeps old VIP intact;
# (b) ADD conflict with a kept VIP (blocked by D10-4) cancels replacement and keeps old VIP intact.
t22() {
    # (a) Generator fails when replacing 192.0.2.20 -> 192.0.2.21: old VIP MUST survive!
    alias_sandbox t22a || return 1
    write_ctx "ETH0_ALIAS0_IP='192.0.2.20'"
    run_ctx >/dev/null 2>&1 || return 1
    _before=$(pfctx_own_vips "$xml_file")
    write_ctx "ETH0_ALIAS0_IP='192.0.2.21'"
    ( export MOCK_PHP_FAIL_PAT="random_bytes"; run_ctx ) >/dev/null 2>&1 || true
    [ "$(pfctx_own_vips "$xml_file")" = "$_before" ] \
        || { echo "t22a generator fail deleted old VIP without ADD: $(pfctx_own_vips "$xml_file")"; return 1; }
    # (b) ALIAS0 (.20) is referenced so ALIAS0 .20->.21 is blocked (keeps .20);
    # ALIAS1 (.25) tries to change to .20 (conflicts with kept .20) -> ALIAS1 MUST keep .25!
    alias_sandbox t22b || return 1
    write_ctx "ETH0_ALIAS0_IP='192.0.2.20'
ETH0_ALIAS1_IP='192.0.2.25'"
    run_ctx >/dev/null 2>&1 || return 1
    "$REAL_XMLSTARLET" ed -L \
        -s "/pfsense" -t elem -n "aliases" -v "" \
        -s "/pfsense/aliases" -t elem -n "alias" -v "" \
        -s "/pfsense/aliases/alias" -t elem -n "address" -v "192.0.2.20" \
        "$xml_file" || return 1
    _before=$(pfctx_own_vips "$xml_file")
    write_ctx "ETH0_ALIAS0_IP='192.0.2.21'
ETH0_ALIAS1_IP='192.0.2.20'"
    run_ctx >/dev/null 2>&1 || return 1
    [ "$(pfctx_own_vips "$xml_file")" = "$_before" ] \
        || { echo "t22b ADD conflict deleted ALIAS1 without ADD: $(pfctx_own_vips "$xml_file")"; return 1; }
    return 0
}

# ---------------------------------------------------------------- 23
# r3 #3 (contract_change_2 B): own VIP address becomes primary IPv4 of a role:
# (a) slot removed (normal + --early) -> primary IPv4 applied, own VIP removed even with address ref;
# (b) slot kept with same IP -> WARN alias_conflict, old VIP removed, no duplicate;
# (c) _vip<uniqid> reference -> PERMANENT alias_main_conflict, network NOT changed (normal & --early).
t23() {
    # (a) Promoted to primary IPv4 with address-only ref (slot removed, normal run).
    alias_sandbox t23a || return 1
    write_ctx "ETH0_ALIAS0_IP='192.0.2.20'"
    run_ctx >/dev/null 2>&1 || return 1
    "$REAL_XMLSTARLET" ed -L \
        -s "/pfsense" -t elem -n "aliases" -v "" \
        -s "/pfsense/aliases" -t elem -n "alias" -v "" \
        -s "/pfsense/aliases/alias" -t elem -n "address" -v "192.0.2.20" \
        "$xml_file" || return 1
    cat > "$d/mnt/context.sh" <<'EOF'
PF_CONTEXT='YES'
NETWORK='YES'
ETH0_MAC='02:00:00:00:00:10'
ETH0_IP='192.0.2.20'
ETH0_MASK='255.255.255.0'
ETH0_TYPE='wan'
ETH1_MAC='02:00:00:00:00:20'
ETH1_IP='198.51.100.10'
ETH1_MASK='255.255.255.0'
ETH1_TYPE='opt1'
EOF
    run_ctx >/dev/null 2>&1 || { echo "t23a promoted normal failed"; return 1; }
    [ "$(xsel '//interfaces/wan/ipaddr' "$xml_file")" = "192.0.2.20" ] && [ -z "$(pfctx_own_vips "$xml_file")" ] \
        || { echo "t23a VIP not removed on promotion"; return 1; }
    # (b) Same in --early with slot STILL present in context -> primary IPv4 written, VIP removed, WARN alias_conflict.
    alias_sandbox t23b || return 1
    write_ctx "ETH0_ALIAS0_IP='192.0.2.20'"
    run_ctx >/dev/null 2>&1 || return 1
    cat > "$d/mnt/context.sh" <<'EOF'
PF_CONTEXT='YES'
NETWORK='YES'
ETH0_MAC='02:00:00:00:00:10'
ETH0_IP='192.0.2.20'
ETH0_MASK='255.255.255.0'
ETH0_TYPE='wan'
ETH0_ALIAS0_IP='192.0.2.20'
ETH1_MAC='02:00:00:00:00:20'
ETH1_IP='198.51.100.10'
ETH1_MASK='255.255.255.0'
ETH1_TYPE='opt1'
EOF
    : > "$LOG"
    run_ctx --early >/dev/null 2>&1 || { echo "t23b promoted early failed"; return 1; }
    [ "$(xsel '//interfaces/wan/ipaddr' "$xml_file")" = "192.0.2.20" ] \
        && [ -z "$(pfctx_own_vips "$xml_file")" ] \
        && grep -q '\[WARN\].*alias_conflict' "$LOG" \
        || { echo "t23b early promotion with slot failed"; return 1; }
    # (c) _vip<uniqid> reference -> PERMANENT alias_main_conflict, network NOT changed, no live ifconfig.
    alias_sandbox t23c || return 1
    write_ctx "ETH0_ALIAS0_IP='192.0.2.20'"
    run_ctx >/dev/null 2>&1 || return 1
    _uid=$(pfctx_own_vips "$xml_file" | awk -F '\t' '{print $7}')
    "$REAL_XMLSTARLET" ed -L \
        -s "/pfsense" -t elem -n "openvpn" -v "" \
        -s "/pfsense/openvpn" -t elem -n "openvpn-server" -v "" \
        -s "/pfsense/openvpn/openvpn-server" -t elem -n "interface" -v "_vip${_uid}" \
        "$xml_file" || return 1
    cat > "$d/mnt/context.sh" <<'EOF'
PF_CONTEXT='YES'
NETWORK='YES'
ETH0_MAC='02:00:00:00:00:10'
ETH0_IP='192.0.2.20'
ETH0_MASK='255.255.255.0'
ETH0_TYPE='wan'
ETH1_MAC='02:00:00:00:00:20'
ETH1_IP='198.51.100.10'
ETH1_MASK='255.255.255.0'
ETH1_TYPE='opt1'
EOF
    _md5=$(file_md5 "$xml_file")
    : > "$IFACE_LOG"; : > "$LOG"
    _rc=0
    run_ctx >/dev/null 2>&1 || _rc=$?
    [ "$_rc" -ne 0 ] && [ "$(file_md5 "$xml_file")" = "$_md5" ] \
        && [ "$(count_lines "$IFACE_LOG")" -eq 0 ] \
        && grep -q 'alias_main_conflict' "$LOG" \
        || { echo "t23c uniqid ref did not refuse promotion: rc=$_rc ifaces=$(count_lines "$IFACE_LOG")"; return 1; }
    return 0
}

# ---------------------------------------------------------------- 24
# r3 #4: swapping addresses of two aliases (ALIAS0 A->B, ALIAS1 B->A) -> exactly 2 VIPs, no duplicates.
t24() {
    alias_sandbox t24 || return 1
    write_ctx "ETH0_ALIAS0_IP='192.0.2.20'
ETH0_ALIAS1_IP='192.0.2.21'"
    run_ctx >/dev/null 2>&1 || return 1
    write_ctx "ETH0_ALIAS0_IP='192.0.2.21'
ETH0_ALIAS1_IP='192.0.2.20'"
    run_ctx >/dev/null 2>&1 || { echo "t24 swap failed"; return 1; }
    _own=$(pfctx_own_vips "$xml_file")
    [ "$(printf '%s\n' "$_own" | wc -l | awk '{print $1}')" -eq 2 ] \
        && printf '%s\n' "$_own" | grep -q '^0	0	ipv4	wan	192\.0\.2\.21	24	' \
        && printf '%s\n' "$_own" | grep -q '^0	1	ipv4	wan	192\.0\.2\.20	24	' \
        || { echo "t24 swap wrong result: $_own"; return 1; }
    return 0
}

# ---------------------------------------------------------------- 25
# r3 #5: role unpinned at scan time (alias absent), role moves to another NIC, but plan
# keeps VIP on that role (retag onto moved role) -> pre-write guard cancels network commit.
t25() {
    alias_sandbox t25 || return 1
    netmock_add_iface "$d/net" vtnet2 "02:00:00:00:00:30" UP "" "198.51.100.10" "255.255.255.0"
    write_ctx "ETH1_ALIAS0_IP='198.51.100.20'"
    run_ctx >/dev/null 2>&1 || return 1
    # ETH1_ALIAS0 is absent (so scan unpins opt1), ETH1 moves to opt2, opt1 moves to vtnet2 (ETH2),
    # AND ETH2_ALIAS0 asks for 198.51.100.20 -> retag would keep VIP on opt1 now on a DIFFERENT NIC!
    cat > "$d/mnt/context.sh" <<'EOF'
PF_CONTEXT='YES'
NETWORK='YES'
ETH0_MAC='02:00:00:00:00:10'
ETH0_IP='192.0.2.10'
ETH0_MASK='255.255.255.0'
ETH0_TYPE='wan'
ETH1_MAC='02:00:00:00:00:20'
ETH1_IP='198.51.100.11'
ETH1_MASK='255.255.255.0'
ETH1_TYPE='opt2'
ETH2_MAC='02:00:00:00:00:30'
ETH2_IP='198.51.100.10'
ETH2_MASK='255.255.255.0'
ETH2_TYPE='opt1'
ETH2_ALIAS0_IP='198.51.100.20'
EOF
    _md5=$(file_md5 "$xml_file")
    _rc=0
    run_ctx >/dev/null 2>&1 || _rc=$?
    [ "$_rc" -ne 0 ] && [ "$(file_md5 "$xml_file")" = "$_md5" ] \
        && [ "$(xsel '//interfaces/opt1/if' "$xml_file")" = "vtnet1" ] \
        || { echo "t25 unpinned role moved while VIP remained: rc=$_rc opt1=$(xsel '//interfaces/opt1/if' "$xml_file")"; return 1; }
    return 0
}

# ---------------------------------------------------------------- 26
# r4 #1: Step 6 false refusal fixes:
# (a) old NIC with opt1 + its alias removed, new NIC takes opt1 with its OWN new alias (ADD) ->
#     old VIP deleted, new VIP added on opt1, succeeds (rc=0);
# (b) same MAC on renamed device (vtnet1 -> vtnet2) with remaining VIP -> same NIC, succeeds (rc=0).
t26() {
    # (a) Legitimate ADD on newly reassigned opt1 after old opt1 NIC+alias removed.
    alias_sandbox t26a || return 1
    netmock_add_iface "$d/net" vtnet2 "02:00:00:00:00:30" UP "" "198.51.100.10" "255.255.255.0"
    write_ctx "ETH1_ALIAS0_IP='198.51.100.20'"
    run_ctx >/dev/null 2>&1 || return 1
    # Remove vtnet1 (old opt1) and give opt1 to vtnet2 (ETH2) with a brand-new alias 198.51.100.30.
    rm -rf "$d/net/ifaces/vtnet1"
    sed -i '/^vtnet1$/d' "$d/net/if_order" 2>/dev/null || true
    cat > "$d/mnt/context.sh" <<'EOF'
PF_CONTEXT='YES'
NETWORK='YES'
ETH0_MAC='02:00:00:00:00:10'
ETH0_IP='192.0.2.10'
ETH0_MASK='255.255.255.0'
ETH0_TYPE='wan'
ETH2_MAC='02:00:00:00:00:30'
ETH2_IP='198.51.100.10'
ETH2_MASK='255.255.255.0'
ETH2_TYPE='opt1'
ETH2_ALIAS0_IP='198.51.100.30'
EOF
    run_ctx >/dev/null 2>&1 || { echo "t26a legitimate ADD on unpinned opt1 was refused"; return 1; }
    _own=$(pfctx_own_vips "$xml_file")
    [ "$(xsel '//interfaces/opt1/if' "$xml_file")" = "vtnet2" ] \
        && [ "$(printf '%s\n' "$_own" | wc -l | awk '{print $1}')" -eq 1 ] \
        && printf '%s\n' "$_own" | grep -q '^2	0	ipv4	opt1	198\.51\.100\.30	24	' \
        || { echo "t26a unexpected state: opt1=$(xsel '//interfaces/opt1/if' "$xml_file") own=$_own"; return 1; }
    # (b) Same MAC on renamed device (vtnet1 -> vtnet2) while VIP retags -> same NIC, NOT refused.
    alias_sandbox t26b || return 1
    write_ctx "ETH1_ALIAS0_IP='198.51.100.20'"
    run_ctx >/dev/null 2>&1 || return 1
    # Rename vtnet1 -> vtnet2 keeping the EXACT same MAC 02:00:00:00:00:20.
    rm -rf "$d/net/ifaces/vtnet1"
    sed -i '/^vtnet1$/d' "$d/net/if_order" 2>/dev/null || true
    netmock_add_iface "$d/net" vtnet2 "02:00:00:00:00:20" UP "" "198.51.100.10" "255.255.255.0"
    cat > "$d/mnt/context.sh" <<'EOF'
PF_CONTEXT='YES'
NETWORK='YES'
ETH0_MAC='02:00:00:00:00:10'
ETH0_IP='192.0.2.10'
ETH0_MASK='255.255.255.0'
ETH0_TYPE='wan'
ETH2_MAC='02:00:00:00:00:20'
ETH2_IP='198.51.100.10'
ETH2_MASK='255.255.255.0'
ETH2_TYPE='opt1'
ETH2_ALIAS0_IP='198.51.100.20'
EOF
    run_ctx >/dev/null 2>&1 || { echo "t26b same MAC renamed device was refused"; return 1; }
    [ "$(xsel '//interfaces/opt1/if' "$xml_file")" = "vtnet2" ] \
        && pfctx_own_vips "$xml_file" | grep -q '^2	0	ipv4	opt1	198\.51\.100\.20	24	' \
        || { echo "t26b unexpected state after rename"; return 1; }
    return 0
}

# ---------------------------------------------------------------- 27
# r4 #2: chain/swap duplicate prevention:
# (a) chain ALIAS0 A->B, ALIAS1 B->C where C is occupied by referenced ALIAS2 -> no duplicate B;
# (b) swap ALIAS0 A->B, ALIAS1 B->A where generator fails on 2nd replacement -> no duplicate B.
t27() {
    # (a) Chain A->B, B->C with C held by referenced ALIAS2.
    alias_sandbox t27a || return 1
    write_ctx "ETH0_ALIAS0_IP='192.0.2.20'
ETH0_ALIAS1_IP='192.0.2.21'
ETH0_ALIAS2_IP='192.0.2.22'"
    run_ctx >/dev/null 2>&1 || return 1
    "$REAL_XMLSTARLET" ed -L \
        -s "/pfsense" -t elem -n "aliases" -v "" \
        -s "/pfsense/aliases" -t elem -n "alias" -v "" \
        -s "/pfsense/aliases/alias" -t elem -n "address" -v "192.0.2.22" \
        "$xml_file" || return 1
    _before=$(pfctx_own_vips "$xml_file")
    write_ctx "ETH0_ALIAS0_IP='192.0.2.21'
ETH0_ALIAS1_IP='192.0.2.22'
ETH0_ALIAS2_IP='192.0.2.23'"
    : > "$LOG"
    run_ctx >/dev/null 2>&1 || return 1
    _after=$(pfctx_own_vips "$xml_file")
    _dups=$(printf '%s\n' "$_after" | awk -F '\t' '{print $5}' | sort | uniq -d)
    [ -z "$_dups" ] && [ "$_after" = "$_before" ] && grep -q '\[WARN\].*duplicate' "$LOG" \
        || { echo "t27a chain produced duplicate or wrong VIPs: dups=[$_dups] after=[$_after]"; return 1; }
    # (b) Swap A<->B where generator succeeds for ALIAS0 (2 random_bytes calls) and fails for ALIAS1.
    alias_sandbox t27b || return 1
    write_ctx "ETH0_ALIAS0_IP='192.0.2.20'
ETH0_ALIAS1_IP='192.0.2.21'"
    run_ctx >/dev/null 2>&1 || return 1
    _before=$(pfctx_own_vips "$xml_file")
    write_ctx "ETH0_ALIAS0_IP='192.0.2.21'
ETH0_ALIAS1_IP='192.0.2.20'"
    : > "$LOG"
    rm -f "$d/php.cnt"
    ( export MOCK_PHP_FAIL_PAT="random_bytes" MOCK_PHP_FAIL_AFTER=2 MOCK_PHP_FAIL_CNT_FILE="$d/php.cnt"; run_ctx ) >/dev/null 2>&1 || true
    _after=$(pfctx_own_vips "$xml_file")
    _dups=$(printf '%s\n' "$_after" | awk -F '\t' '{print $5}' | sort | uniq -d)
    [ -z "$_dups" ] && [ "$_after" = "$_before" ] && grep -q '\[WARN\].*failed generating unique VIP id' "$LOG" \
        || { echo "t27b partial swap produced duplicate or missing WARN: dups=[$_dups] after=[$_after]"; return 1; }
    return 0
}

# ---------------------------------------------------------------- 28
# r5 (contract_change_2 B, pre-existing main-IP overlap):
# (a) config.xml already has wan ipaddr == own VIP + _vip<uniqid> ref: opt1 updates, VIP intact,
#     one WARN, rc=0, repeat run is UNCHANGED (no XML edit);
# (b) same when pfctx_vip_find_refs returns error (rc=2);
# (c) moving that IP onto a DIFFERENT role (opt1) while pre-existing overlap exists -> refuses (rc!=0).
t28() {
    # (a) Pre-existing overlap on wan + _vip<uniqid> ref -> opt1 updates to .11, VIP kept, rc=0, repeat UNCHANGED.
    alias_sandbox t28a || return 1
    write_ctx "ETH0_ALIAS0_IP='192.0.2.20'"
    run_ctx >/dev/null 2>&1 || return 1
    _uid=$(pfctx_own_vips "$xml_file" | awk -F '\t' '{print $7}')
    # Simulate pre-existing overlap: wan already has 192.0.2.20 in config.xml AND OpenVPN references _vip<uid>.
    "$REAL_XMLSTARLET" ed -L \
        -u "//interfaces/wan/ipaddr" -v "192.0.2.20" \
        -s "/pfsense" -t elem -n "openvpn" -v "" \
        -s "/pfsense/openvpn" -t elem -n "openvpn-server" -v "" \
        -s "/pfsense/openvpn/openvpn-server" -t elem -n "interface" -v "_vip${_uid}" \
        "$xml_file" || return 1
    cat > "$d/mnt/context.sh" <<'EOF'
PF_CONTEXT='YES'
NETWORK='YES'
ETH0_MAC='02:00:00:00:00:10'
ETH0_IP='192.0.2.20'
ETH0_MASK='255.255.255.0'
ETH0_TYPE='wan'
ETH1_MAC='02:00:00:00:00:20'
ETH1_IP='198.51.100.11'
ETH1_MASK='255.255.255.0'
ETH1_TYPE='opt1'
EOF
    : > "$LOG"
    run_ctx >/dev/null 2>&1 || { echo "t28a pre-existing overlap blocked other role update"; return 1; }
    [ "$(xsel '//interfaces/opt1/ipaddr' "$xml_file")" = "198.51.100.11" ] \
        && pfctx_own_vips "$xml_file" | grep -q "^0	0	ipv4	wan	192\.0\.2\.20	24	${_uid}	" \
        && [ "$(grep -c '\[WARN\].*Pre-existing overlap' "$LOG")" -eq 1 ] \
        || { echo "t28a unexpected state or WARN count"; return 1; }
    # Repeat run: UNCHANGED (config.xml md5 identical).
    _md5=$(file_md5 "$xml_file")
    run_ctx >/dev/null 2>&1 || { echo "t28a repeat failed"; return 1; }
    [ "$(file_md5 "$xml_file")" = "$_md5" ] || { echo "t28a repeat modified config.xml"; return 1; }

    # (b) Same pre-existing overlap when pfctx_vip_find_refs fails (xml pyx / php fails on find_refs).
    alias_sandbox t28b || return 1
    write_ctx "ETH0_ALIAS0_IP='192.0.2.20'"
    run_ctx >/dev/null 2>&1 || return 1
    _uid=$(pfctx_own_vips "$xml_file" | awk -F '\t' '{print $7}')
    "$REAL_XMLSTARLET" ed -L -u "//interfaces/wan/ipaddr" -v "192.0.2.20" "$xml_file" || return 1
    cat > "$d/mnt/context.sh" <<'EOF'
PF_CONTEXT='YES'
NETWORK='YES'
ETH0_MAC='02:00:00:00:00:10'
ETH0_IP='192.0.2.20'
ETH0_MASK='255.255.255.0'
ETH0_TYPE='wan'
ETH1_MAC='02:00:00:00:00:20'
ETH1_IP='198.51.100.12'
ETH1_MASK='255.255.255.0'
ETH1_TYPE='opt1'
EOF
    : > "$LOG"
    ( export MOCK_PHP_FAIL_PAT="_vip"; run_ctx ) >/dev/null 2>&1 || { echo "t28b find_refs error blocked other role"; return 1; }
    [ "$(xsel '//interfaces/opt1/ipaddr' "$xml_file")" = "198.51.100.12" ] \
        && pfctx_own_vips "$xml_file" | grep -q "^0	0	ipv4	wan	192\.0\.2\.20	24	${_uid}	" \
        && grep -q '\[WARN\].*Pre-existing overlap' "$LOG" \
        || { echo "t28b unexpected state"; return 1; }

    # (c) Address moves to a DIFFERENT role (opt1 takes 192.0.2.20) while pre-existing overlap exists on wan -> refuses!
    alias_sandbox t28c || return 1
    write_ctx "ETH0_ALIAS0_IP='192.0.2.20'"
    run_ctx >/dev/null 2>&1 || return 1
    _uid=$(pfctx_own_vips "$xml_file" | awk -F '\t' '{print $7}')
    "$REAL_XMLSTARLET" ed -L \
        -u "//interfaces/wan/ipaddr" -v "192.0.2.20" \
        -s "/pfsense" -t elem -n "openvpn" -v "" \
        -s "/pfsense/openvpn" -t elem -n "openvpn-server" -v "" \
        -s "/pfsense/openvpn/openvpn-server" -t elem -n "interface" -v "_vip${_uid}" \
        "$xml_file" || return 1
    cat > "$d/mnt/context.sh" <<'EOF'
PF_CONTEXT='YES'
NETWORK='YES'
ETH0_MAC='02:00:00:00:00:10'
ETH0_IP='192.0.2.10'
ETH0_MASK='255.255.255.0'
ETH0_TYPE='wan'
ETH1_MAC='02:00:00:00:00:20'
ETH1_IP='192.0.2.20'
ETH1_MASK='255.255.255.0'
ETH1_TYPE='opt1'
EOF
    _md5=$(file_md5 "$xml_file")
    _rc=0
    run_ctx >/dev/null 2>&1 || _rc=$?
    [ "$_rc" -ne 0 ] && [ "$(file_md5 "$xml_file")" = "$_md5" ] \
        || { echo "t28c moving IP to another role was not refused: rc=$_rc"; return 1; }
    return 0
}

# ---------------------------------------------------------------- 29
# r6 (Dushnila r3 finding): VIP in _alias_keep_uids (pre-existing main-IP overlap + _vip<uniqid>
# ref) while context changes that same slot's IP .20 -> .21 and updates opt1:
# must NOT add a second VIP for the same slot (0, 0, ipv4); old .20 stays, WARN alias_referenced,
# opt1 updates cleanly, repeat run is UNCHANGED.
t29() {
    alias_sandbox t29 || return 1
    write_ctx "ETH0_ALIAS0_IP='192.0.2.20'"
    run_ctx >/dev/null 2>&1 || return 1
    _uid=$(pfctx_own_vips "$xml_file" | awk -F '\t' '{print $7}')
    "$REAL_XMLSTARLET" ed -L \
        -u "//interfaces/wan/ipaddr" -v "192.0.2.20" \
        -s "/pfsense" -t elem -n "openvpn" -v "" \
        -s "/pfsense/openvpn" -t elem -n "openvpn-server" -v "" \
        -s "/pfsense/openvpn/openvpn-server" -t elem -n "interface" -v "_vip${_uid}" \
        "$xml_file" || return 1
    cat > "$d/mnt/context.sh" <<'EOF'
PF_CONTEXT='YES'
NETWORK='YES'
ETH0_MAC='02:00:00:00:00:10'
ETH0_IP='192.0.2.20'
ETH0_MASK='255.255.255.0'
ETH0_TYPE='wan'
ETH0_ALIAS0_IP='192.0.2.21'
ETH1_MAC='02:00:00:00:00:20'
ETH1_IP='198.51.100.15'
ETH1_MASK='255.255.255.0'
ETH1_TYPE='opt1'
EOF
    : > "$LOG"
    run_ctx >/dev/null 2>&1 || { echo "t29 run_ctx failed"; return 1; }
    _own=$(pfctx_own_vips "$xml_file")
    [ "$(xsel '//interfaces/opt1/ipaddr' "$xml_file")" = "198.51.100.15" ] \
        && [ "$(printf '%s\n' "$_own" | wc -l | awk '{print $1}')" -eq 1 ] \
        && printf '%s\n' "$_own" | grep -q "^0	0	ipv4	wan	192\.0\.2\.20	24	${_uid}	" \
        && [ "$(grep -c '\[WARN\].*alias_referenced' "$LOG")" -eq 1 ] \
        || { echo "t29 duplicate slot VIP or missing WARN: own=[$_own]"; return 1; }
    # Repeat run: UNCHANGED (config.xml md5 identical, still 1 VIP).
    _md5=$(file_md5 "$xml_file")
    run_ctx >/dev/null 2>&1 || { echo "t29 repeat failed"; return 1; }
    [ "$(file_md5 "$xml_file")" = "$_md5" ] && [ "$(pfctx_own_vips "$xml_file")" = "$_own" ] \
        || { echo "t29 repeat not UNCHANGED"; return 1; }
    return 0
}

# ---------------------------------------------------------------- 30
# r6 (pre-existing duplicate own VIPs for the same slot in config.xml):
# two own VIPs with ETH0_ALIAS0 (ipv4) already in config.xml -> leave that slot completely
# untouched with one WARN, while other slots and interfaces still work.
t30() {
    alias_sandbox t30 || return 1
    write_ctx "ETH0_ALIAS0_IP='192.0.2.20'"
    run_ctx >/dev/null 2>&1 || return 1
    # Manually inject a second own VIP for the exact same slot (0, 0, ipv4).
    "$REAL_XMLSTARLET" ed -L \
        -s "/pfsense/virtualip" -t elem -n "vip" -v "" \
        -s "/pfsense/virtualip/vip[last()]" -t elem -n "mode" -v "ipalias" \
        -s "/pfsense/virtualip/vip[last()]" -t elem -n "interface" -v "wan" \
        -s "/pfsense/virtualip/vip[last()]" -t elem -n "uniqid" -v "68a1b2c3d4e88" \
        -s "/pfsense/virtualip/vip[last()]" -t elem -n "descr" -v "pfcontext ETH0_ALIAS0 #88776655" \
        -s "/pfsense/virtualip/vip[last()]" -t elem -n "type" -v "single" \
        -s "/pfsense/virtualip/vip[last()]" -t elem -n "subnet_bits" -v "24" \
        -s "/pfsense/virtualip/vip[last()]" -t elem -n "subnet" -v "192.0.2.25" \
        "$xml_file" || return 1
    _before=$(pfctx_own_vips "$xml_file")
    write_ctx "ETH0_ALIAS0_IP='192.0.2.29'
ETH0_ALIAS1_IP='192.0.2.30'"
    : > "$LOG"
    run_ctx >/dev/null 2>&1 || { echo "t30 run_ctx failed"; return 1; }
    _after=$(pfctx_own_vips "$xml_file")
    # Both original ETH0_ALIAS0 VIPs (.20 and .25) must remain untouched; .29 NOT added; ALIAS1 (.30) added.
    printf '%s\n' "$_after" | grep -q '^0	0	ipv4	wan	192\.0\.2\.20	24	' \
        && printf '%s\n' "$_after" | grep -q '^0	0	ipv4	wan	192\.0\.2\.25	24	68a1b2c3d4e88	88776655$' \
        && ! printf '%s\n' "$_after" | grep -q '192\.0\.2\.29' \
        && printf '%s\n' "$_after" | grep -q '^0	1	ipv4	wan	192\.0\.2\.30	24	' \
        && grep -q '\[WARN\].*multiple owned VIPs' "$LOG" \
        || { echo "t30 dup slot modified or ALIAS1 missing: before=[$_before] after=[$_after]"; return 1; }
    return 0
}

# ---------------------------------------------------------------- 31
# r7 (index-shift address loss): ETH0(wan) ALIAS0=A, ETH1(opt1) ALIAS0=B; then old ETH0 leaves
# context and opt1 becomes ETH0 with ALIAS0=B:
# (a) A referenced, B unreferenced -> BOTH A and B survive (B not lost!), repeat UNCHANGED;
# (b) A unreferenced, B unreferenced -> A removed, exactly ONE VIP B remains;
# (c) B referenced, A unreferenced -> BOTH A and B survive.
t31() {
    # (a) A referenced, B unreferenced -> both A and B must survive!
    alias_sandbox t31a || return 1
    write_ctx "ETH0_ALIAS0_IP='192.0.2.20'
ETH1_ALIAS0_IP='198.51.100.20'"
    run_ctx >/dev/null 2>&1 || return 1
    "$REAL_XMLSTARLET" ed -L \
        -s "/pfsense" -t elem -n "aliases" -v "" \
        -s "/pfsense/aliases" -t elem -n "alias" -v "" \
        -s "/pfsense/aliases/alias" -t elem -n "address" -v "192.0.2.20" \
        "$xml_file" || return 1
    # Old ETH0 leaves context; opt1 (vtnet1, MAC :20) becomes ETH0 with ALIAS0=198.51.100.20.
    cat > "$d/mnt/context.sh" <<'EOF'
PF_CONTEXT='YES'
NETWORK='YES'
ETH0_MAC='02:00:00:00:00:20'
ETH0_IP='198.51.100.10'
ETH0_MASK='255.255.255.0'
ETH0_TYPE='opt1'
ETH0_ALIAS0_IP='198.51.100.20'
EOF
    : > "$LOG"
    run_ctx >/dev/null 2>&1 || { echo "t31a run_ctx failed"; return 1; }
    _own=$(pfctx_own_vips "$xml_file")
    [ "$(printf '%s\n' "$_own" | wc -l | awk '{print $1}')" -eq 2 ] \
        && printf '%s\n' "$_own" | grep -q '^0	0	ipv4	wan	192\.0\.2\.20	24	' \
        && printf '%s\n' "$_own" | grep -q '^1	0	ipv4	opt1	198\.51\.100\.20	24	' \
        && grep -q '\[WARN\].*keeping existing own VIP 198\.51\.100\.20' "$LOG" \
        || { echo "t31a lost B or bad state: $_own"; return 1; }
    # Repeat run: UNCHANGED.
    _md5=$(file_md5 "$xml_file")
    run_ctx >/dev/null 2>&1 || return 1
    [ "$(file_md5 "$xml_file")" = "$_md5" ] || { echo "t31a repeat not UNCHANGED"; return 1; }

    # (b) Neither A nor B referenced -> A removed, exactly ONE VIP B remains.
    alias_sandbox t31b || return 1
    write_ctx "ETH0_ALIAS0_IP='192.0.2.20'
ETH1_ALIAS0_IP='198.51.100.20'"
    run_ctx >/dev/null 2>&1 || return 1
    cat > "$d/mnt/context.sh" <<'EOF'
PF_CONTEXT='YES'
NETWORK='YES'
ETH0_MAC='02:00:00:00:00:20'
ETH0_IP='198.51.100.10'
ETH0_MASK='255.255.255.0'
ETH0_TYPE='opt1'
ETH0_ALIAS0_IP='198.51.100.20'
EOF
    run_ctx >/dev/null 2>&1 || { echo "t31b run_ctx failed"; return 1; }
    _own=$(pfctx_own_vips "$xml_file")
    [ "$(printf '%s\n' "$_own" | wc -l | awk '{print $1}')" -eq 1 ] \
        && printf '%s\n' "$_own" | grep -q '^0	0	ipv4	opt1	198\.51\.100\.20	24	' \
        || { echo "t31b expected single VIP B: $_own"; return 1; }

    # (c) B referenced, A unreferenced -> BOTH A and B survive.
    alias_sandbox t31c || return 1
    write_ctx "ETH0_ALIAS0_IP='192.0.2.20'
ETH1_ALIAS0_IP='198.51.100.20'"
    run_ctx >/dev/null 2>&1 || return 1
    "$REAL_XMLSTARLET" ed -L \
        -s "/pfsense" -t elem -n "aliases" -v "" \
        -s "/pfsense/aliases" -t elem -n "alias" -v "" \
        -s "/pfsense/aliases/alias" -t elem -n "address" -v "198.51.100.20" \
        "$xml_file" || return 1
    cat > "$d/mnt/context.sh" <<'EOF'
PF_CONTEXT='YES'
NETWORK='YES'
ETH0_MAC='02:00:00:00:00:20'
ETH0_IP='198.51.100.10'
ETH0_MASK='255.255.255.0'
ETH0_TYPE='opt1'
ETH0_ALIAS0_IP='198.51.100.20'
EOF
    run_ctx >/dev/null 2>&1 || { echo "t31c run_ctx failed"; return 1; }
    _own=$(pfctx_own_vips "$xml_file")
    [ "$(printf '%s\n' "$_own" | wc -l | awk '{print $1}')" -eq 2 ] \
        && printf '%s\n' "$_own" | grep -q '^0	0	ipv4	wan	192\.0\.2\.20	24	' \
        && printf '%s\n' "$_own" | grep -q '^1	0	ipv4	opt1	198\.51\.100\.20	24	' \
        || { echo "t31c expected both A and B to survive: $_own"; return 1; }
    return 0
}

# ---------------------------------------------------------------- 32
# r8 (Dushnila r4 finding): any _ctx_alias_gen_ids failure cancels ALL alias actions of the run
# (no partial DELETE without ADD across index shift, no partial ADD of another alias);
# next run with working generator completes everything cleanly.
t32() {
    alias_sandbox t32 || return 1
    write_ctx "ETH1_ALIAS0_IP='198.51.100.20'"
    run_ctx >/dev/null 2>&1 || return 1
    _before=$(pfctx_own_vips "$xml_file")
    # opt1 (vtnet1, MAC :20) moves from ETH1 to ETH0 with a NEW IP .25 and another new alias .30
    # (ETH1_ALIAS0 is ABSENT so Step 4 schedules DELETE A, while Step 5b fails on ADD B!).
    cat > "$d/mnt/context.sh" <<'EOF'
PF_CONTEXT='YES'
NETWORK='YES'
ETH0_MAC='02:00:00:00:00:20'
ETH0_IP='198.51.100.10'
ETH0_MASK='255.255.255.0'
ETH0_TYPE='opt1'
ETH0_ALIAS0_IP='198.51.100.25'
ETH0_ALIAS1_IP='198.51.100.30'
ETH1_MAC='02:00:00:00:00:10'
ETH1_IP='192.0.2.10'
ETH1_MASK='255.255.255.0'
ETH1_TYPE='wan'
EOF
    : > "$LOG"
    rm -f "$d/php.cnt"
    # Allow first ADD (.25) to succeed (2 random_bytes calls) and fail on second ADD (.30)
    # -> verifies ALL alias actions (both DELETE A and ADD .25) are cancelled together!
    ( export MOCK_PHP_FAIL_PAT="random_bytes" MOCK_PHP_FAIL_AFTER=2 MOCK_PHP_FAIL_CNT_FILE="$d/php.cnt"; run_ctx ) >/dev/null 2>&1 || true
    # A (.20) MUST still be intact, neither B (.25) nor C (.30) added (opt1 was unpinned -> commit cancelled).
    [ "$(pfctx_own_vips "$xml_file")" = "$_before" ] && grep -q 'failed generating unique VIP id' "$LOG" \
        || { echo "t32 generator fail left partial alias state: $(pfctx_own_vips "$xml_file")"; return 1; }
    # Next run with working generator: A removed, B and C added.
    run_ctx >/dev/null 2>&1 || { echo "t32 recovery run failed"; return 1; }
    _after=$(pfctx_own_vips "$xml_file")
    [ "$(printf '%s\n' "$_after" | wc -l | awk '{print $1}')" -eq 2 ] \
        && printf '%s\n' "$_after" | grep -q '^0	0	ipv4	opt1	198\.51\.100\.25	24	' \
        && printf '%s\n' "$_after" | grep -q '^0	1	ipv4	opt1	198\.51\.100\.30	24	' \
        || { echo "t32 recovery wrong VIPs: $_after"; return 1; }
    # (b) No unpinned roles: adding 2 new aliases where 2nd fails generator -> WARN, rc=0, neither added;
    # next run adds both.
    alias_sandbox t32b || return 1
    write_ctx "ETH0_ALIAS0_IP='192.0.2.20'
ETH0_ALIAS1_IP='192.0.2.21'"
    : > "$LOG"
    rm -f "$d/php.cnt"
    ( export MOCK_PHP_FAIL_PAT="random_bytes" MOCK_PHP_FAIL_AFTER=2 MOCK_PHP_FAIL_CNT_FILE="$d/php.cnt"; run_ctx ) >/dev/null 2>&1 \
        || { echo "t32b expected rc=0 when no roles unpinned"; return 1; }
    [ -z "$(pfctx_own_vips "$xml_file")" ] && grep -q '\[WARN\].*failed generating unique VIP id' "$LOG" \
        || { echo "t32b partial ADD happened: $(pfctx_own_vips "$xml_file")"; return 1; }
    run_ctx >/dev/null 2>&1 || return 1
    [ "$(pfctx_own_vips "$xml_file" | wc -l | awk '{print $1}')" -eq 2 ] \
        || { echo "t32b recovery did not add both aliases"; return 1; }
    return 0
}

# ---------------------------------------------------------------- 33
# fix081: owner of a pinned optN with an owned VIP and omitted ETHx_TYPE keeps its own role
# and applies primary IPv4 changes without false alias_holds_role WARN (both empty and filled
# spoofmac); two pinned optN NICs without TYPE both update; a new NIC cannot steal pinned optN;
# wan with an alias and omitted TYPE also updates primary IPv4 cleanly.
t33() {
    # (a) Owner of pinned opt1 without TYPE (empty spoofmac AND filled spoofmac, IPv6 VIP on opt1).
    for _sf_mode in empty filled; do
        alias_sandbox "t33a_${_sf_mode}" || return 1
        netmock_add_iface "$d/net" vtnet2 "02:00:00:00:00:30" UP "" "198.51.101.10" "255.255.255.0"
        netmock_add_iface "$d/net" vtnet3 "02:00:00:00:00:40" UP "" "198.51.102.10" "255.255.255.0"
        # Baseline: wan=vtnet0, opt1=vtnet1 (with IPv6 + own IPv6 VIP), opt2=vtnet2, opt4=vtnet3.
        cat > "$d/mnt/context.sh" <<'EOF'
PF_CONTEXT='YES'
NETWORK='YES'
ETH0_MAC='02:00:00:00:00:10'
ETH0_IP='192.0.2.10'
ETH0_MASK='255.255.255.0'
ETH0_TYPE='wan'
ETH1_MAC='02:00:00:00:00:20'
ETH1_IP='198.51.100.10'
ETH1_MASK='255.255.255.0'
ETH1_TYPE='opt1'
ETH2_MAC='02:00:00:00:00:30'
ETH2_IP='198.51.101.10'
ETH2_MASK='255.255.255.0'
ETH2_TYPE='opt2'
ETH3_MAC='02:00:00:00:00:40'
ETH3_IP='198.51.102.10'
ETH3_MASK='255.255.255.0'
ETH3_TYPE='opt4'
EOF
        run_ctx >/dev/null 2>&1 || return 1
        "$REAL_XMLSTARLET" ed -L \
            -s "//interfaces/opt1" -t elem -n "ipaddrv6" -v "2001:db8:1::1" \
            -s "//interfaces/opt1" -t elem -n "subnetv6" -v "64" \
            "$xml_file" || return 1
        if [ "$_sf_mode" = "empty" ]; then
            "$REAL_XMLSTARLET" ed -L -u "//interfaces/opt1/spoofmac" -v "" "$xml_file" || return 1
        fi
        # Create own IPv6 VIP on opt1 first.
        cat >> "$d/mnt/context.sh" <<'EOF'
ETH1_ALIAS0_IP6='2001:db8:1::20'
EOF
        run_ctx >/dev/null 2>&1 || return 1
        pfctx_own_vips "$xml_file" | grep -q '^1	0	ipv6_global	opt1	2001:db8:1::20	64	' \
            || { echo "t33a (${_sf_mode}) setup VIP missing"; return 1; }
        if [ "$_sf_mode" = "empty" ]; then
            "$REAL_XMLSTARLET" ed -L -u "//interfaces/opt1/spoofmac" -v "" "$xml_file" || return 1
        fi
        # Now OMIT ETH1_TYPE and change ETH1_IP to 198.51.100.5 while alias stays in context!
        cat > "$d/mnt/context.sh" <<'EOF'
PF_CONTEXT='YES'
NETWORK='YES'
ETH0_MAC='02:00:00:00:00:10'
ETH0_IP='192.0.2.10'
ETH0_MASK='255.255.255.0'
ETH0_TYPE='wan'
ETH1_MAC='02:00:00:00:00:20'
ETH1_IP='198.51.100.5'
ETH1_MASK='255.255.255.0'
ETH1_ALIAS0_IP6='2001:db8:1::20'
ETH2_MAC='02:00:00:00:00:30'
ETH2_IP='198.51.101.10'
ETH2_MASK='255.255.255.0'
ETH2_TYPE='opt2'
ETH3_MAC='02:00:00:00:00:40'
ETH3_IP='198.51.102.10'
ETH3_MASK='255.255.255.0'
ETH3_TYPE='opt4'
EOF
        : > "$LOG"
        run_ctx >/dev/null 2>&1 || { echo "t33a (${_sf_mode}) run_ctx failed"; return 1; }
        [ "$(xsel '//interfaces/opt1/ipaddr' "$xml_file")" = "198.51.100.5" ] \
            && [ "$(xsel '//interfaces/opt1/if' "$xml_file")" = "vtnet1" ] \
            && ! grep -q 'alias_holds_role' "$LOG" \
            || { echo "t33a (${_sf_mode}) opt1 IP not updated or false WARN: ip=$(xsel '//interfaces/opt1/ipaddr' "$xml_file")"; return 1; }
    done

    # (b) Two optN NICs (opt1, opt2) with aliases, both without TYPE, both change primary IPv4;
    # (c) a new NIC vtnet3 without TYPE gets opt3 (does NOT steal opt1/opt2).
    alias_sandbox t33bc || return 1
    netmock_add_iface "$d/net" vtnet2 "02:00:00:00:00:30" UP "" "198.51.101.10" "255.255.255.0"
    cat > "$d/mnt/context.sh" <<'EOF'
PF_CONTEXT='YES'
NETWORK='YES'
ETH0_MAC='02:00:00:00:00:10'
ETH0_IP='192.0.2.10'
ETH0_MASK='255.255.255.0'
ETH0_TYPE='wan'
ETH1_MAC='02:00:00:00:00:20'
ETH1_IP='198.51.100.10'
ETH1_MASK='255.255.255.0'
ETH1_TYPE='opt1'
ETH1_ALIAS0_IP='198.51.100.20'
ETH2_MAC='02:00:00:00:00:30'
ETH2_IP='198.51.101.10'
ETH2_MASK='255.255.255.0'
ETH2_TYPE='opt2'
ETH2_ALIAS0_IP='198.51.101.20'
EOF
    run_ctx >/dev/null 2>&1 || return 1
    netmock_add_iface "$d/net" vtnet3 "02:00:00:00:00:40" UP "" "198.51.102.10" "255.255.255.0"
    cat > "$d/mnt/context.sh" <<'EOF'
PF_CONTEXT='YES'
NETWORK='YES'
ETH0_MAC='02:00:00:00:00:10'
ETH0_IP='192.0.2.10'
ETH0_MASK='255.255.255.0'
ETH0_TYPE='wan'
ETH1_MAC='02:00:00:00:00:20'
ETH1_IP='198.51.100.11'
ETH1_MASK='255.255.255.0'
ETH1_ALIAS0_IP='198.51.100.20'
ETH2_MAC='02:00:00:00:00:30'
ETH2_IP='198.51.101.11'
ETH2_MASK='255.255.255.0'
ETH2_ALIAS0_IP='198.51.101.20'
ETH3_MAC='02:00:00:00:00:40'
ETH3_IP='198.51.102.10'
ETH3_MASK='255.255.255.0'
EOF
    : > "$LOG"
    run_ctx >/dev/null 2>&1 || { echo "t33bc run_ctx failed"; return 1; }
    [ "$(xsel '//interfaces/opt1/ipaddr' "$xml_file")" = "198.51.100.11" ] \
        && [ "$(xsel '//interfaces/opt2/ipaddr' "$xml_file")" = "198.51.101.11" ] \
        && [ "$(xsel '//interfaces/opt3/if' "$xml_file")" = "vtnet3" ] \
        && ! grep -q 'alias_holds_role' "$LOG" \
        || { echo "t33bc two optN or new NIC failed"; return 1; }
    # (c2) Explicit TYPE=opt1 on another NIC (vtnet3) is still refused (alias_holds_role).
    cat > "$d/mnt/context.sh" <<'EOF'
PF_CONTEXT='YES'
NETWORK='YES'
ETH0_MAC='02:00:00:00:00:10'
ETH0_IP='192.0.2.10'
ETH0_MASK='255.255.255.0'
ETH0_TYPE='wan'
ETH1_MAC='02:00:00:00:00:20'
ETH1_IP='198.51.100.11'
ETH1_MASK='255.255.255.0'
ETH1_ALIAS0_IP='198.51.100.20'
ETH3_MAC='02:00:00:00:00:40'
ETH3_IP='198.51.102.10'
ETH3_MASK='255.255.255.0'
ETH3_TYPE='opt1'
EOF
    : > "$LOG"
    run_ctx >/dev/null 2>&1 || return 1
    [ "$(xsel '//interfaces/opt1/if' "$xml_file")" = "vtnet1" ] && grep -q 'alias_holds_role' "$LOG" \
        || { echo "t33c2 other NIC stole pinned opt1"; return 1; }

    # (d) wan with an alias and omitted ETH0_TYPE changes primary IPv4 -> applied cleanly, no WARN.
    alias_sandbox t33d || return 1
    write_ctx "ETH0_ALIAS0_IP='192.0.2.20'"
    run_ctx >/dev/null 2>&1 || return 1
    cat > "$d/mnt/context.sh" <<'EOF'
PF_CONTEXT='YES'
NETWORK='YES'
ETH0_MAC='02:00:00:00:00:10'
ETH0_IP='192.0.2.15'
ETH0_MASK='255.255.255.0'
ETH0_ALIAS0_IP='192.0.2.20'
ETH1_MAC='02:00:00:00:00:20'
ETH1_IP='198.51.100.10'
ETH1_MASK='255.255.255.0'
ETH1_TYPE='opt1'
EOF
    : > "$LOG"
    run_ctx >/dev/null 2>&1 || { echo "t33d wan without TYPE failed"; return 1; }
    [ "$(xsel '//interfaces/wan/ipaddr' "$xml_file")" = "192.0.2.15" ] \
        && ! grep -q 'alias_holds_role' "$LOG" \
        || { echo "t33d wan IP not updated or false WARN"; return 1; }
    return 0
}

run_case 1 "pfctx_own_vips: owned vs foreign VIPs and fail-closed errors" t01
run_case 2 "pfctx_vip_find_refs: _vip<uniqid>, canonical IPv4/IPv6, punctuation, exclusions" t02
run_case 3 "pfctx_ctx_alias_slots: sorted slots with gaps, range and leading-zero checks" t03
run_case 4 "pfctx_net_valid_alias_ipv4 and pfctx_net_ipv4_in_subnet: strict ranges and host checks" t04
run_case 5 "pfctx_net_valid_alias_ipv6: global/ULA canonicalization, scopes and subnet check" t05
run_case 6 "ContextOnly (v6 t01): IPv4 alias in parent subnet, idempotency, no php without aliases" t06
run_case 7 "ContextOnly (v6 t02): foreign subnet mask, _NETWORK, forbidden IPv4, no raw value in log" t07
run_case 8 "ContextOnly (v6 t03): IPv6 + ULA, parent subnetv6 rule (no default 128), dual-stack" t08
run_case 9 "ContextOnly (v6 t04): x-only binding, ignore _MAC, y gaps, ETH > ETHERNET" t09
run_case 10 "ContextOnly (v6 t05): 3 slot states, empty IP='', EXTERNAL=YES, DETACH=YES" t10
run_case 11 "ContextOnly (v6 t06): index x change retag preserving uniqid, ambiguous WARN" t11
run_case 12 "ContextOnly (v6 t07): D10-4 reference blocking on replace/remove vs non-matching" t12
run_case 13 "ContextOnly (v6 t08): address change gets new uniqid; mask-only preserves uniqid" t13
run_case 14 "ContextOnly (v6 t09): global conflicts, foreign VIP untouched" t14
run_case 15 "ContextOnly (v6 t10): role pinning (own VIP only), simultaneous unpin, own_vips error" t15
run_case 16 "ContextOnly (v6 t11): --early, PF_CONTEXT=NO, NETWORK=NO, xml ed fail-safe" t16
run_case 17 "ContextOnly (contract_change_1): removed NIC+alias drops optN+VIP together; early keeps both; cond 2-4" t17
run_case 18 "ContextOnly (r2 #1): empty XML fields (no spoofmac, IPv6-only parent, foreign VIP without uniqid)" t18
run_case 19 "ContextOnly (r2 #2): failed VIP delete after unpinning role cancels network commit" t19
run_case 20 "ContextOnly (r2 #4): dangling own VIP (missing role) removed with explicit log" t20
run_case 21 "ContextOnly (r3 #1): vip count / roles read error refuses commit before live changes" t21
run_case 22 "ContextOnly (r3 #2): atomic replacement (DELETE never without ADD on gen/conflict fail)" t22
run_case 23 "ContextOnly (r3 #3): own VIP promoted to primary IPv4 (normal/early, uniqid vs address ref)" t23
run_case 24 "ContextOnly (r3 #4): swapping addresses of two aliases yields 2 VIPs without duplicates" t24
run_case 25 "ContextOnly (r3 #5): pre-write guard refuses commit if VIP stays on unpinned moved role" t25
run_case 26 "ContextOnly (r4 #1): legitimate ADD on unpinned role and same-MAC renamed device succeed" t26
run_case 27 "ContextOnly (r4 #2): chain/partial-swap duplicate guard cancels alias actions cleanly" t27
run_case 28 "ContextOnly (r5): pre-existing main-IP overlap warns without blocking other roles; move to other role refuses" t28
run_case 29 "ContextOnly (r6): kept VIP in _alias_keep_uids blocks ADD of new IP for same slot (no dup, WARN)" t29
run_case 30 "ContextOnly (r6): pre-existing duplicate own VIPs in same slot left untouched with WARN" t30
run_case 31 "ContextOnly (r7): index-shift does not lose planned alias B when slot replacement of A is blocked" t31
run_case 32 "ContextOnly (r8): _ctx_alias_gen_ids failure cancels all alias actions (no partial DELETE/ADD)" t32
run_case 33 "ContextOnly (fix081): pinned optN/wan owner without TYPE keeps role and updates primary IPv4" t33

# ---------------------------------------------------------------- 34
# issue #5: joint removal of lan + its own VIP(s) when NIC is detached (1 alias and multiple aliases),
# --early keeps both, normal run removes lan + VIPs leaving dhcpd/LANGW untouched, repeat is UNCHANGED.
t34() {
    # (a) lan with 2 own VIPs (IPv4 + IPv6), plus dhcpd/lan and LANGW in config.xml.
    alias_sandbox t34 || return 1
    "$REAL_XMLSTARLET" ed -L \
        -r "//interfaces/opt1" -v "lan" \
        -u "//interfaces/lan/descr" -v "LAN" \
        -s "/pfsense" -t elem -n "dhcpd" -v "" \
        -s "/pfsense/dhcpd" -t elem -n "lan" -v "" \
        -s "/pfsense/dhcpd/lan" -t elem -n "enable" -v "" \
        -s "/pfsense" -t elem -n "gateways" -v "" \
        -s "/pfsense/gateways" -t elem -n "gateway_item" -v "" \
        -s "/pfsense/gateways/gateway_item[last()]" -t elem -n "interface" -v "lan" \
        -s "/pfsense/gateways/gateway_item[last()]" -t elem -n "name" -v "LANGW" \
        -s "/pfsense/gateways/gateway_item[last()]" -t elem -n "gateway" -v "198.51.100.1" \
        "$xml_file" || return 1
    cat > "$d/mnt/context.sh" <<'EOF'
PF_CONTEXT='YES'
NETWORK='YES'
ETH0_MAC='02:00:00:00:00:10'
ETH0_IP='192.0.2.10'
ETH0_MASK='255.255.255.0'
ETH0_TYPE='wan'
ETH1_MAC='02:00:00:00:00:20'
ETH1_IP='198.51.100.10'
ETH1_MASK='255.255.255.0'
ETH1_TYPE='lan'
ETH1_ALIAS0_IP='198.51.100.20'
ETH1_ALIAS1_IP='198.51.100.21'
EOF
    run_ctx >/dev/null 2>&1 || { echo "t34 seed failed"; return 1; }
    [ "$(pfctx_own_vips "$xml_file" | wc -l | awk '{print $1}')" -eq 2 ] \
        || { echo "t34 seed did not create 2 VIPs on lan"; return 1; }

    # Detach vtnet1 (lan) from host and remove ETH1 + its aliases from context.
    rm -rf "$d/net/ifaces/vtnet1"
    sed -i '/^vtnet1$/d' "$d/net/if_order" 2>/dev/null || true
    cat > "$d/mnt/context.sh" <<'EOF'
PF_CONTEXT='YES'
NETWORK='YES'
ETH0_MAC='02:00:00:00:00:10'
ETH0_IP='192.0.2.10'
ETH0_MASK='255.255.255.0'
ETH0_TYPE='wan'
EOF
    # --early must NOT delete lan or its VIPs.
    _md5_pre=$(file_md5 "$xml_file")
    sh "$d/ContextOnly" --early >/dev/null 2>&1 || true
    [ "$(xsel 'count(//interfaces/lan)' "$xml_file")" -eq 1 ] \
        && [ "$(pfctx_own_vips "$xml_file" | wc -l | awk '{print $1}')" -eq 2 ] \
        && [ "$(file_md5 "$xml_file")" = "$_md5_pre" ] \
        || { echo "t34 --early modified lan or VIPs"; return 1; }

    # Normal run removes lan and both own VIPs together; dhcpd/lan and LANGW stay (same as lan removal without VIP).
    : > "$LOG"
    run_ctx >/dev/null 2>&1 || { echo "t34 normal run failed"; return 1; }
    [ "$(xsel 'count(//interfaces/lan)' "$xml_file")" -eq 0 ] \
        && [ "$(xsel 'count(//virtualip/vip)' "$xml_file")" -eq 0 ] \
        && [ "$(xsel 'count(//dhcpd/lan)' "$xml_file")" -eq 1 ] \
        && [ "$(xsel "count(//gateways/gateway_item[name='LANGW'])" "$xml_file")" -eq 1 ] \
        || { echo "t34 lan or VIPs not removed cleanly: lan=$(xsel 'count(//interfaces/lan)' "$xml_file") vip=$(xsel 'count(//virtualip/vip)' "$xml_file")"; return 1; }

    # Repeat run is strictly UNCHANGED.
    _md5_post=$(file_md5 "$xml_file")
    run_ctx >/dev/null 2>&1 || { echo "t34 repeat failed"; return 1; }
    [ "$(file_md5 "$xml_file")" = "$_md5_post" ] || { echo "t34 repeat changed config.xml"; return 1; }

    # (b) Single alias on lan detached -> removed cleanly too.
    alias_sandbox t34b || return 1
    "$REAL_XMLSTARLET" ed -L -r "//interfaces/opt1" -v "lan" -u "//interfaces/lan/descr" -v "LAN" "$xml_file" || return 1
    cat > "$d/mnt/context.sh" <<'EOF'
PF_CONTEXT='YES'
NETWORK='YES'
ETH0_MAC='02:00:00:00:00:10'
ETH0_IP='192.0.2.10'
ETH0_MASK='255.255.255.0'
ETH0_TYPE='wan'
ETH1_MAC='02:00:00:00:00:20'
ETH1_IP='198.51.100.10'
ETH1_MASK='255.255.255.0'
ETH1_TYPE='lan'
ETH1_ALIAS0_IP='198.51.100.21'
EOF
    run_ctx >/dev/null 2>&1 || return 1
    rm -rf "$d/net/ifaces/vtnet1"
    sed -i '/^vtnet1$/d' "$d/net/if_order" 2>/dev/null || true
    cat > "$d/mnt/context.sh" <<'EOF'
PF_CONTEXT='YES'
NETWORK='YES'
ETH0_MAC='02:00:00:00:00:10'
ETH0_IP='192.0.2.10'
ETH0_MASK='255.255.255.0'
ETH0_TYPE='wan'
EOF
    run_ctx >/dev/null 2>&1 || return 1
    [ "$(xsel 'count(//interfaces/lan)' "$xml_file")" -eq 0 ] \
        && [ "$(xsel 'count(//virtualip/vip)' "$xml_file")" -eq 0 ]
}

# ---------------------------------------------------------------- 35
# issue #5: guard conditions for absent lan/wan with own VIPs + concrete WARN reason per condition.
t35() {
    # Helper to seed wan+lan with 1 own VIP on lan and detach vtnet1.
    _t35_seed_lan() {
        alias_sandbox "$1" || return 1
        "$REAL_XMLSTARLET" ed -L -r "//interfaces/opt1" -v "lan" -u "//interfaces/lan/descr" -v "LAN" "$xml_file" || return 1
        cat > "$d/mnt/context.sh" <<'EOF'
PF_CONTEXT='YES'
NETWORK='YES'
ETH0_MAC='02:00:00:00:00:10'
ETH0_IP='192.0.2.10'
ETH0_MASK='255.255.255.0'
ETH0_TYPE='wan'
ETH1_MAC='02:00:00:00:00:20'
ETH1_IP='198.51.100.10'
ETH1_MASK='255.255.255.0'
ETH1_TYPE='lan'
ETH1_ALIAS0_IP='198.51.100.20'
EOF
        run_ctx >/dev/null 2>&1 || return 1
        rm -rf "$d/net/ifaces/vtnet1"
    sed -i '/^vtnet1$/d' "$d/net/if_order" 2>/dev/null || true
    }

    # (a) wan is NEVER jointly removed; WARN names role_not_removable.
    alias_sandbox t35a || return 1
    write_ctx "ETH0_ALIAS0_IP='192.0.2.20'"
    run_ctx >/dev/null 2>&1 || return 1
    rm -rf "$d/net/ifaces/vtnet0"
    sed -i '/^vtnet0$/d' "$d/net/if_order" 2>/dev/null || true
    cat > "$d/mnt/context.sh" <<'EOF'
PF_CONTEXT='YES'
NETWORK='YES'
ETH1_MAC='02:00:00:00:00:20'
ETH1_IP='198.51.100.10'
ETH1_MASK='255.255.255.0'
ETH1_TYPE='opt1'
EOF
    : > "$LOG"
    run_ctx >/dev/null 2>&1 || return 1
    [ "$(xsel 'count(//interfaces/wan)' "$xml_file")" -eq 1 ] \
        && [ "$(xsel 'count(//virtualip/vip)' "$xml_file")" -eq 1 ] \
        && grep -q '\[WARN\].*role_not_removable' "$LOG" \
        || { echo "t35a wan removed or missing role_not_removable WARN"; return 1; }

    # (b) NETWORK=NO: lan and VIP kept.
    _t35_seed_lan t35b || return 1
    cat > "$d/mnt/context.sh" <<'EOF'
PF_CONTEXT='YES'
NETWORK='NO'
ETH0_MAC='02:00:00:00:00:10'
ETH0_IP='192.0.2.10'
ETH0_MASK='255.255.255.0'
ETH0_TYPE='wan'
EOF
    run_ctx >/dev/null 2>&1 || return 1
    [ "$(xsel 'count(//interfaces/lan)' "$xml_file")" -eq 1 ] \
        && [ "$(xsel 'count(//virtualip/vip)' "$xml_file")" -eq 1 ] \
        || { echo "t35b NETWORK=NO removed lan/VIP"; return 1; }

    # (c) MAC still in context -> kept, WARN names mac_in_context.
    _t35_seed_lan t35c || return 1
    cat > "$d/mnt/context.sh" <<'EOF'
PF_CONTEXT='YES'
NETWORK='YES'
ETH0_MAC='02:00:00:00:00:10'
ETH0_IP='192.0.2.10'
ETH0_MASK='255.255.255.0'
ETH0_TYPE='wan'
ETH1_MAC='02:00:00:00:00:20'
ETH1_IP='198.51.100.10'
ETH1_MASK='255.255.255.0'
EOF
    : > "$LOG"
    run_ctx >/dev/null 2>&1 || return 1
    [ "$(xsel 'count(//interfaces/lan)' "$xml_file")" -eq 1 ] \
        && [ "$(xsel 'count(//virtualip/vip)' "$xml_file")" -eq 1 ] \
        && grep -q '\[WARN\].*mac_in_context' "$LOG" \
        || { echo "t35c mac_in_context not enforced or missing WARN"; return 1; }

    # (d) Foreign VIP on lan -> kept, WARN names foreign_vip_present.
    _t35_seed_lan t35d || return 1
    "$REAL_XMLSTARLET" ed -L \
        -s "/pfsense/virtualip" -t elem -n "vip" -v "" \
        -s "/pfsense/virtualip/vip[last()]" -t elem -n "mode" -v "ipalias" \
        -s "/pfsense/virtualip/vip[last()]" -t elem -n "interface" -v "lan" \
        -s "/pfsense/virtualip/vip[last()]" -t elem -n "uniqid" -v "foreignlan001" \
        -s "/pfsense/virtualip/vip[last()]" -t elem -n "descr" -v "manual admin vip" \
        -s "/pfsense/virtualip/vip[last()]" -t elem -n "type" -v "single" \
        -s "/pfsense/virtualip/vip[last()]" -t elem -n "subnet_bits" -v "24" \
        -s "/pfsense/virtualip/vip[last()]" -t elem -n "subnet" -v "198.51.100.99" \
        "$xml_file" || return 1
    cat > "$d/mnt/context.sh" <<'EOF'
PF_CONTEXT='YES'
NETWORK='YES'
ETH0_MAC='02:00:00:00:00:10'
ETH0_IP='192.0.2.10'
ETH0_MASK='255.255.255.0'
ETH0_TYPE='wan'
EOF
    : > "$LOG"
    run_ctx >/dev/null 2>&1 || return 1
    [ "$(xsel 'count(//interfaces/lan)' "$xml_file")" -eq 1 ] \
        && [ "$(xsel 'count(//virtualip/vip)' "$xml_file")" -eq 2 ] \
        && grep -q '\[WARN\].*foreign_vip_present' "$LOG" \
        || { echo "t35d foreign_vip_present not enforced or missing WARN"; return 1; }

    # (e) Own VIP referenced -> kept, WARN names vip_referenced.
    _t35_seed_lan t35e || return 1
    "$REAL_XMLSTARLET" ed -L \
        -s "/pfsense" -t elem -n "aliases" -v "" \
        -s "/pfsense/aliases" -t elem -n "alias" -v "" \
        -s "/pfsense/aliases/alias" -t elem -n "address" -v "198.51.100.20" \
        "$xml_file" || return 1
    cat > "$d/mnt/context.sh" <<'EOF'
PF_CONTEXT='YES'
NETWORK='YES'
ETH0_MAC='02:00:00:00:00:10'
ETH0_IP='192.0.2.10'
ETH0_MASK='255.255.255.0'
ETH0_TYPE='wan'
EOF
    : > "$LOG"
    run_ctx >/dev/null 2>&1 || return 1
    [ "$(xsel 'count(//interfaces/lan)' "$xml_file")" -eq 1 ] \
        && [ "$(xsel 'count(//virtualip/vip)' "$xml_file")" -eq 1 ] \
        && grep -q '\[WARN\].*vip_referenced' "$LOG" \
        || { echo "t35e vip_referenced not enforced or missing WARN"; return 1; }

    # (f) Invalid LAN_IF -> ignored_lan_if_conflict refuses commit, keeping lan and VIP.
    _t35_seed_lan t35f || return 1
    cat > "$d/mnt/context.sh" <<'EOF'
PF_CONTEXT='YES'
NETWORK='YES'
LAN_IF='BADVAL'
ETH0_MAC='02:00:00:00:00:10'
ETH0_IP='192.0.2.10'
ETH0_MASK='255.255.255.0'
ETH0_TYPE='wan'
EOF
    : > "$LOG"
    _rc=0
    run_ctx >/dev/null 2>&1 || _rc=$?
    [ "$_rc" -ne 0 ] \
        && [ "$(xsel 'count(//interfaces/lan)' "$xml_file")" -eq 1 ] \
        && [ "$(xsel 'count(//virtualip/vip)' "$xml_file")" -eq 1 ] \
        && grep -q 'lan variable is ignored' "$LOG" \
        || { echo "t35f invalid LAN_IF did not protect lan+VIP: rc=$_rc"; return 1; }
    return 0
}

run_case 34 "ContextOnly (issue #5): lan с 1 и 2 алиасами при удалённой карте удаляется вместе с VIP (--early сохраняет)" t34
run_case 35 "ContextOnly (issue #5): условия защиты lan/wan с VIP и конкретная причина в WARN" t35

# ---------------------------------------------------------------- 36
# fix082 r2 (Dushnila review #2): valid LAN_IF moving lan to another present NIC when old lan NIC
# is detached and had an own VIP:
# (a) no alias on new NIC -> lan moves to new NIC, old VIP removed in one commit, repeat UNCHANGED;
# (b) new NIC has its own alias -> old VIP removed, new VIP added without duplicates;
# (c) old VIP is referenced -> lan and VIP stay unchanged, reason logged;
# (d) --early in (a) and (b) -> VIP not deleted, lan does not move with foreign VIP, WAN applies,
#     next normal run completes the move + VIP cleanup cleanly.
t36() {
    _t36_seed() {
        alias_sandbox "$1" || return 1
        "$REAL_XMLSTARLET" ed -L -r "//interfaces/opt1" -v "lan" -u "//interfaces/lan/descr" -v "LAN" "$xml_file" || return 1
        netmock_add_iface "$d/net" vtnet2 "02:00:00:00:00:30" UP "" "" ""
        cat > "$d/mnt/context.sh" <<'EOF'
PF_CONTEXT='YES'
NETWORK='YES'
ETH0_MAC='02:00:00:00:00:10'
ETH0_IP='192.0.2.10'
ETH0_MASK='255.255.255.0'
ETH0_TYPE='wan'
ETH1_MAC='02:00:00:00:00:20'
ETH1_IP='198.51.100.10'
ETH1_MASK='255.255.255.0'
ETH1_TYPE='lan'
ETH1_ALIAS0_IP='198.51.100.20'
EOF
        run_ctx >/dev/null 2>&1 || return 1
        rm -rf "$d/net/ifaces/vtnet1"
        sed -i '/^vtnet1$/d' "$d/net/if_order" 2>/dev/null || true
    }

    # (a) Detached old lan NIC + valid LAN_IF=ETH1 pointing to vtnet2 (no alias on new NIC).
    _t36_seed t36a || return 1
    cat > "$d/mnt/context.sh" <<'EOF'
PF_CONTEXT='YES'
NETWORK='YES'
LAN_IF='ETH1'
ETH0_MAC='02:00:00:00:00:10'
ETH0_IP='192.0.2.10'
ETH0_MASK='255.255.255.0'
ETH0_TYPE='wan'
ETH1_MAC='02:00:00:00:00:30'
ETH1_IP='10.20.30.10'
ETH1_MASK='255.255.255.0'
EOF
    run_ctx >/dev/null 2>&1 || { echo "t36a run_ctx failed"; return 1; }
    [ "$(xsel '//interfaces/lan/if' "$xml_file")" = "vtnet2" ] \
        && [ "$(xsel '//interfaces/lan/ipaddr' "$xml_file")" = "10.20.30.10" ] \
        && [ "$(xsel 'count(//virtualip/vip)' "$xml_file")" -eq 0 ] \
        || { echo "t36a lan=$(xsel '//interfaces/lan/if' "$xml_file") vips=$(xsel 'count(//virtualip/vip)' "$xml_file")"; return 1; }
    _md5=$(file_md5 "$xml_file")
    run_ctx >/dev/null 2>&1 || return 1
    [ "$(file_md5 "$xml_file")" = "$_md5" ] || { echo "t36a repeat changed config.xml"; return 1; }

    # (b) Same, with new NIC having its own alias (test both different slot ETH1_ALIAS1 and same slot ETH1_ALIAS0).
    _t36_seed t36b1 || return 1
    cat > "$d/mnt/context.sh" <<'EOF'
PF_CONTEXT='YES'
NETWORK='YES'
LAN_IF='ETH1'
ETH0_MAC='02:00:00:00:00:10'
ETH0_IP='192.0.2.10'
ETH0_MASK='255.255.255.0'
ETH0_TYPE='wan'
ETH1_MAC='02:00:00:00:00:30'
ETH1_IP='10.20.30.10'
ETH1_MASK='255.255.255.0'
ETH1_ALIAS1_IP='10.20.30.20'
EOF
    run_ctx >/dev/null 2>&1 || { echo "t36b1 run_ctx failed"; return 1; }
    _own=$(pfctx_own_vips "$xml_file")
    [ "$(xsel '//interfaces/lan/if' "$xml_file")" = "vtnet2" ] \
        && [ "$(xsel 'count(//virtualip/vip)' "$xml_file")" -eq 1 ] \
        && printf '%s\n' "$_own" | grep -q '^1	1	ipv4	lan	10\.20\.30\.20	24	' \
        || { echo "t36b1 failed: lan=$(xsel '//interfaces/lan/if' "$xml_file") own=[$_own]"; return 1; }

    # (b2) New NIC at ETH2 (LAN_IF=ETH2) with its own ETH2_ALIAS0 -> old ETH1_ALIAS0 removed, new ETH2_ALIAS0 added.
    _t36_seed t36b2 || return 1
    cat > "$d/mnt/context.sh" <<'EOF'
PF_CONTEXT='YES'
NETWORK='YES'
LAN_IF='ETH2'
ETH0_MAC='02:00:00:00:00:10'
ETH0_IP='192.0.2.10'
ETH0_MASK='255.255.255.0'
ETH0_TYPE='wan'
ETH2_MAC='02:00:00:00:00:30'
ETH2_IP='10.20.30.10'
ETH2_MASK='255.255.255.0'
ETH2_ALIAS0_IP='10.20.30.21'
EOF
    run_ctx >/dev/null 2>&1 || { echo "t36b2 run_ctx failed"; return 1; }
    _own=$(pfctx_own_vips "$xml_file")
    [ "$(xsel '//interfaces/lan/if' "$xml_file")" = "vtnet2" ] \
        && [ "$(xsel 'count(//virtualip/vip)' "$xml_file")" -eq 1 ] \
        && printf '%s\n' "$_own" | grep -q '^2	0	ipv4	lan	10\.20\.30\.21	24	' \
        || { echo "t36b2 (ETH2_ALIAS0) failed: lan=$(xsel '//interfaces/lan/if' "$xml_file") own=[$_own]"; return 1; }

    # (c1) Old slot ETH1_ALIAS0 still in context -> lan stays on vtnet1, old VIP stays, refused with alias_holds_role.
    _t36_seed t36c1 || return 1
    cat > "$d/mnt/context.sh" <<'EOF'
PF_CONTEXT='YES'
NETWORK='YES'
LAN_IF='ETH1'
ETH0_MAC='02:00:00:00:00:10'
ETH0_IP='192.0.2.10'
ETH0_MASK='255.255.255.0'
ETH0_TYPE='wan'
ETH1_MAC='02:00:00:00:00:30'
ETH1_IP='10.20.30.10'
ETH1_MASK='255.255.255.0'
ETH1_ALIAS0_IP='10.20.30.21'
EOF
    : > "$LOG"
    _md5=$(file_md5 "$xml_file")
    run_ctx >/dev/null 2>&1 || return 1
    [ "$(file_md5 "$xml_file")" = "$_md5" ] \
        && [ "$(xsel '//interfaces/lan/if' "$xml_file")" = "vtnet1" ] \
        && [ "$(xsel 'count(//virtualip/vip)' "$xml_file")" -eq 1 ] \
        && grep -q '\[WARN\].*alias_holds_role' "$LOG" \
        || { echo "t36c1 (slot in ctx) failed: lan=$(xsel '//interfaces/lan/if' "$xml_file")"; return 1; }

    # (c) Old VIP is referenced -> lan stays on vtnet1, old VIP stays, reason logged.
    _t36_seed t36c || return 1
    "$REAL_XMLSTARLET" ed -L \
        -s "/pfsense" -t elem -n "aliases" -v "" \
        -s "/pfsense/aliases" -t elem -n "alias" -v "" \
        -s "/pfsense/aliases/alias" -t elem -n "address" -v "198.51.100.20" \
        "$xml_file" || return 1
    cat > "$d/mnt/context.sh" <<'EOF'
PF_CONTEXT='YES'
NETWORK='YES'
LAN_IF='ETH1'
ETH0_MAC='02:00:00:00:00:10'
ETH0_IP='192.0.2.10'
ETH0_MASK='255.255.255.0'
ETH0_TYPE='wan'
ETH1_MAC='02:00:00:00:00:30'
ETH1_IP='10.20.30.10'
ETH1_MASK='255.255.255.0'
EOF
    : > "$LOG"
    _md5=$(file_md5 "$xml_file")
    run_ctx >/dev/null 2>&1 || return 1
    [ "$(file_md5 "$xml_file")" = "$_md5" ] \
        && [ "$(xsel '//interfaces/lan/if' "$xml_file")" = "vtnet1" ] \
        && [ "$(xsel 'count(//virtualip/vip)' "$xml_file")" -eq 1 ] \
        && grep -q '\[WARN\].*alias_holds_role' "$LOG" \
        && grep -q '\[WARN\].*vip_referenced' "$LOG" \
        || { echo "t36c failed: lan=$(xsel '//interfaces/lan/if' "$xml_file") vips=$(xsel 'count(//virtualip/vip)' "$xml_file")"; return 1; }

    # (d) --early in (a) and (b): VIP not deleted, lan does not move to vtnet2 with old VIP, WAN updates,
    #     and subsequent normal run completes the lan move + VIP replacement/removal.
    _t36_seed t36da || return 1
    cat > "$d/mnt/context.sh" <<'EOF'
PF_CONTEXT='YES'
NETWORK='YES'
LAN_IF='ETH1'
ETH0_MAC='02:00:00:00:00:10'
ETH0_IP='192.0.2.15'
ETH0_MASK='255.255.255.0'
ETH0_TYPE='wan'
ETH1_MAC='02:00:00:00:00:30'
ETH1_IP='10.20.30.10'
ETH1_MASK='255.255.255.0'
EOF
    run_ctx --early >/dev/null 2>&1 || { echo "t36da early failed"; return 1; }
    [ "$(xsel '//interfaces/wan/ipaddr' "$xml_file")" = "192.0.2.15" ] \
        && [ "$(xsel '//interfaces/lan/if' "$xml_file")" = "vtnet1" ] \
        && [ "$(xsel 'count(//virtualip/vip)' "$xml_file")" -eq 1 ] \
        || { echo "t36da early bad state: wan=$(xsel '//interfaces/wan/ipaddr' "$xml_file") lan=$(xsel '//interfaces/lan/if' "$xml_file") vips=$(xsel 'count(//virtualip/vip)' "$xml_file")"; return 1; }
    run_ctx >/dev/null 2>&1 || { echo "t36da follow-up normal failed"; return 1; }
    [ "$(xsel '//interfaces/lan/if' "$xml_file")" = "vtnet2" ] \
        && [ "$(xsel 'count(//virtualip/vip)' "$xml_file")" -eq 0 ] \
        || { echo "t36da follow-up failed"; return 1; }

    _t36_seed t36db || return 1
    cat > "$d/mnt/context.sh" <<'EOF'
PF_CONTEXT='YES'
NETWORK='YES'
LAN_IF='ETH1'
ETH0_MAC='02:00:00:00:00:10'
ETH0_IP='192.0.2.16'
ETH0_MASK='255.255.255.0'
ETH0_TYPE='wan'
ETH1_MAC='02:00:00:00:00:30'
ETH1_IP='10.20.30.10'
ETH1_MASK='255.255.255.0'
ETH1_ALIAS1_IP='10.20.30.22'
EOF
    run_ctx --early >/dev/null 2>&1 || { echo "t36db early failed"; return 1; }
    [ "$(xsel '//interfaces/wan/ipaddr' "$xml_file")" = "192.0.2.16" ] \
        && [ "$(xsel '//interfaces/lan/if' "$xml_file")" = "vtnet1" ] \
        && [ "$(xsel 'count(//virtualip/vip)' "$xml_file")" -eq 1 ] \
        && pfctx_own_vips "$xml_file" | grep -q '^1	0	ipv4	lan	198\.51\.100\.20	24	' \
        || { echo "t36db early bad state: wan=$(xsel '//interfaces/wan/ipaddr' "$xml_file") lan=$(xsel '//interfaces/lan/if' "$xml_file")"; return 1; }
    run_ctx >/dev/null 2>&1 || { echo "t36db follow-up normal failed"; return 1; }
    _own=$(pfctx_own_vips "$xml_file")
    [ "$(xsel '//interfaces/lan/if' "$xml_file")" = "vtnet2" ] \
        && [ "$(xsel 'count(//virtualip/vip)' "$xml_file")" -eq 1 ] \
        && printf '%s\n' "$_own" | grep -q '^1	1	ipv4	lan	10\.20\.30\.22	24	' \
        || { echo "t36db follow-up failed: own=[$_own]"; return 1; }
    return 0
}

run_case 36 "ContextOnly (fix082 r2): LAN_IF на новую карту при пропавшей старой LAN с VIP (a/b/c/--early)" t36
run_cases_wait

echo "SUMMARY: PASS=$PASS_COUNT FAIL=$FAIL_COUNT SKIP=$SKIP_COUNT"
[ "$FAIL_COUNT" -eq 0 ]
