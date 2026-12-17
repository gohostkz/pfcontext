#!/bin/sh
# =============================================================================
# Test suite: tests/test_vip_live.sh
# Purpose: Issue #8 (0.8.3) live VIP alias apply without reboot:
#   - Direct PHP unit tests of etc/phpshellsessions/pfctxVipApply (add, idempotent
#     repeat, mask change, IP change, delete, IPv6, primary/foreign/CARP guards,
#     conditional filter_configure() gated on changed && pf Enabled, absent/disabled
#     interface skips);
#   - Full ContextOnly integration tests (write-ahead 0600 /var/run/pfcontext.vip.pending,
#     post-reload & post-PFCTL live reconciliation, interruption recovery, failure retry
#     without XML rollback, --early/booting skips, RC_RELOAD_IFACE ordering, symlink guard,
#     packaging & golden-image cleanup contract).
# =============================================================================
set -u

SCRIPT_DIR=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
REPO_DIR=$(CDPATH='' cd -- "$SCRIPT_DIR/.." && pwd)
SRC_DIR="${PFCTX_SRC_DIR:-$REPO_DIR}"
# shellcheck source=tests/lib_common.sh
. "$SCRIPT_DIR/lib_common.sh"
# shellcheck source=tests/lib_netmock.sh
. "$SCRIPT_DIR/lib_netmock.sh"

VIP_APPLY_PHP="$SRC_DIR/etc/phpshellsessions/pfctxVipApply"
CONTEXT_ONLY="$SRC_DIR/etc/context.d/ContextOnly"
GOLDEN_IMAGE="$SRC_DIR/usr/local/sbin/pfcontext-golden-image"

PASS_COUNT=0
FAIL_COUNT=0
SKIP_COUNT=0

REAL_PHP=$(first_executable "${PHP_BINARY:-php}" php php8.3 /usr/local/bin/php /opt/pf/php-tools/extracted/usr/bin/php8.3 || true)
REAL_XMLSTARLET=$(first_executable "${XMLSTARLET_BINARY:-xmlstarlet}" xmlstarlet xml /usr/local/bin/xml /opt/pf/php-tools/extracted/usr/bin/xmlstarlet || true)
[ -n "$REAL_PHP" ] && [ -n "$REAL_XMLSTARLET" ] || { echo "php or xmlstarlet not found" >&2; exit 1; }

TMPDIR_ROOT=$(mktemp -d "${TMPDIR:-/tmp}/pfctx_viplive.XXXXXX")
trap 'rm -rf "$TMPDIR_ROOT"' EXIT

TOOL_BIN="$TMPDIR_ROOT/toolbin"
mkdir -p "$TOOL_BIN"
t_hash_tools_install "$TOOL_BIN" || exit 1
cat > "$TOOL_BIN/php" <<EOF
#!/bin/sh
exec "$REAL_PHP" "\$@"
EOF
cat > "$TOOL_BIN/xml" <<EOF
#!/bin/sh
exec "$REAL_XMLSTARLET" "\$@"
EOF
cat > "$TOOL_BIN/$T_LOCK_TOOL" <<EOF
#!/bin/sh
exec "$T_LOCK_BIN" "\$@"
EOF
chmod +x "$TOOL_BIN/php" "$TOOL_BIN/xml" "$TOOL_BIN/$T_LOCK_TOOL"

# Write a PHP harness that emulates pfSense config/interfaces/filter APIs over a state directory
# and executes the real etc/phpshellsessions/pfctxVipApply playback fragment.
HARNESS_PHP="$TMPDIR_ROOT/run_vip_apply.php"
cat > "$HARNESS_PHP" <<'PHP_HARNESS'
<?php
$state_dir = getenv('MOCK_VIP_STATE');
$cfg_file  = getenv('MOCK_VIP_CFG');
$calls_log = getenv('MOCK_VIP_CALLS');
$fail_mode = getenv('MOCK_VIP_FAIL_MODE') ?: '';

$GLOBALS['mock_cfg'] = json_decode(file_get_contents($cfg_file), true);
if (!is_array($GLOBALS['mock_cfg'])) {
    $GLOBALS['mock_cfg'] = ['interfaces' => [], 'virtualip' => ['vip' => []]];
}

function _mock_log($line) {
    global $calls_log;
    if ($calls_log) {
        file_put_contents($calls_log, $line . "\n", FILE_APPEND);
    }
}

function _mock_prefix_to_hex($prefix) {
    $p = (int)$prefix;
    if ($p < 0 || $p > 32) return '0xffffffff';
    $mask = $p === 0 ? 0 : ((~((1 << (32 - $p)) - 1)) & 0xffffffff);
    return sprintf('0x%08x', $mask);
}

function _mock_iface_file($dev) {
    global $state_dir;
    return $state_dir . '/if_' . $dev;
}

function config_read_file($force = false) { return true; }
function config_get_path($path, $default = null) {
    $cur = $GLOBALS['mock_cfg'];
    foreach (explode('/', $path) as $seg) {
        if ($seg === '') continue;
        if (!is_array($cur) || !array_key_exists($seg, $cur)) return $default;
        $cur = $cur[$seg];
    }
    return $cur;
}
function get_real_interface($role) {
    $dev = config_get_path("interfaces/{$role}/if", '');
    return $dev !== '' ? $dev : $role;
}
function does_interface_exist($dev) {
    return is_string($dev) && $dev !== '' && file_exists(_mock_iface_file($dev));
}
function interface_ipalias_configure($vip) {
    global $fail_mode;
    static $add_n = 0;
    $add_n++;
    $role = $vip['interface'] ?? '';
    $dev = get_real_interface($role);
    $sub = $vip['subnet'] ?? '';
    $bits = $vip['subnet_bits'] ?? '';
    _mock_log("ADD {$dev} {$sub}/{$bits}");
    if ($fail_mode === 'add_fail') return;
    if ($fail_mode === 'add_fail_second' && $add_n >= 2) return;
    $f = _mock_iface_file($dev);
    if (!file_exists($f)) return;
    if (strpos($sub, ':') !== false) {
        file_put_contents($f, "\tinet6 {$sub} prefixlen {$bits}\n", FILE_APPEND);
    } else {
        $hex = _mock_prefix_to_hex($bits);
        file_put_contents($f, "\tinet {$sub} netmask {$hex}\n", FILE_APPEND);
    }
    if ($fail_mode === 'kill_after_add') {
        exit(137);
    }
}
function interface_vip_bring_down($vip) {
    global $fail_mode;
    $role = $vip['interface'] ?? '';
    $dev = get_real_interface($role);
    $sub = $vip['subnet'] ?? '';
    $bits = $vip['subnet_bits'] ?? '';
    _mock_log("DEL {$dev} {$sub}/{$bits}");
    if ($fail_mode === 'del_fail') return;
    $f = _mock_iface_file($dev);
    if (!file_exists($f)) return;
    $lines = file($f, FILE_IGNORE_NEW_LINES);
    $canon = @inet_ntop(@inet_pton($sub));
    $out = [];
    foreach ($lines as $l) {
        if (preg_match('/^\s+inet\s+([0-9.]+)\s+netmask\s+(0x[0-9a-fA-F]+)/', $l, $m)) {
            $lc = @inet_ntop(@inet_pton($m[1]));
            if ($lc === $canon) continue;
        } elseif (preg_match('/^\s+inet6\s+([0-9a-fA-F:]+)/', $l, $m)) {
            $lc = @inet_ntop(@inet_pton($m[1]));
            if ($lc === $canon) continue;
        }
        $out[] = $l;
    }
    file_put_contents($f, implode("\n", $out) . "\n");
}
function filter_configure() {
    _mock_log("FILTER_CONFIGURE");
}

$inc_dir = getenv('MOCK_INC_DIR');
set_include_path($inc_dir . PATH_SEPARATOR . get_include_path());
$script = getenv('MOCK_VIP_SCRIPT');
eval(file_get_contents($script));
PHP_HARNESS

# Create empty include stubs for config.inc/functions.inc/interfaces.inc/filter.inc.
MOCK_INC="$TMPDIR_ROOT/inc"
mkdir -p "$MOCK_INC"
for _inc in config.inc functions.inc interfaces.inc filter.inc; do
    printf '<?php\n' > "$MOCK_INC/$_inc"
done

# Helper script to convert pfSense config.xml into JSON for the PHP harness (no php-dom needed).
XML_TO_JSON_PHP="$TMPDIR_ROOT/xml_to_json.php"
cat > "$XML_TO_JSON_PHP" <<'PHP_X2J'
<?php
$raw = file_get_contents($argv[1]);
$ifaces = [];
$vips = [];
if (preg_match('#<interfaces>(.*?)</interfaces>#s', $raw, $im)) {
    preg_match_all('#<([a-z0-9_]+)>(.*?)</\1>#s', $im[1], $rm, PREG_SET_ORDER);
    foreach ($rm as $r) {
        $d = [];
        foreach (['if', 'ipaddr', 'subnet', 'ipaddrv6', 'subnetv6'] as $k) {
            if (preg_match('#<' . $k . '>([^<]*)</' . $k . '>#', $r[2], $km)) {
                $d[$k] = trim($km[1]);
            }
        }
        if (preg_match('#<enable\s*/>|<enable></enable>#', $r[2])) {
            $d['enable'] = '';
        }
        $ifaces[$r[1]] = $d;
    }
}
if (preg_match('#<virtualip>(.*?)</virtualip>#s', $raw, $vm)) {
    preg_match_all('#<vip>(.*?)</vip>#s', $vm[1], $vlist, PREG_SET_ORDER);
    foreach ($vlist as $v) {
        $d = [];
        foreach (['mode', 'interface', 'subnet', 'subnet_bits', 'descr', 'uniqid', 'type'] as $k) {
            if (preg_match('#<' . $k . '>([^<]*)</' . $k . '>#', $v[1], $km)) {
                $d[$k] = trim($km[1]);
            }
        }
        $vips[] = $d;
    }
}
file_put_contents($argv[2], json_encode(['interfaces' => $ifaces, 'virtualip' => ['vip' => $vips]]));
PHP_X2J

# Helper to build a unit-test directory for direct pfctxVipApply runs.
mk_unit() {
    u="$TMPDIR_ROOT/$1"
    mkdir -p "$u/state" "$u/bin"
    cat > "$u/bin/ifconfig" <<'EOF'
#!/bin/sh
f="${MOCK_VIP_STATE:?}/if_${1:-}"
[ -f "$f" ] || exit 1
cat "$f"
EOF
    cat > "$u/bin/pfctl" <<'EOF'
#!/bin/sh
if [ "$(cat "${MOCK_VIP_STATE:?}/pf_state" 2>/dev/null || echo disabled)" = "enabled" ]; then
    echo "Status: Enabled for 0 days 00:01:00"
else
    echo "Status: Disabled for 0 days 00:01:00"
fi
exit 0
EOF
    chmod +x "$u/bin/ifconfig" "$u/bin/pfctl"
    printf 'disabled\n' > "$u/state/pf_state"
    : > "$u/calls.log"
}

run_unit_apply() {
    MOCK_INC_DIR="$MOCK_INC" \
    MOCK_VIP_SCRIPT="$VIP_APPLY_PHP" \
    MOCK_VIP_STATE="$u/state" \
    MOCK_VIP_CFG="$u/cfg.json" \
    MOCK_VIP_CALLS="$u/calls.log" \
    MOCK_VIP_FAIL_MODE="${1:-}" \
    PFCTX_VIP_PENDING_FILE="$u/vip.pending" \
    PFCTX_VIP_FILTER_FILE="${2:-$u/vip.filter}" \
    PFCTX_IFCONFIG_BIN="$u/bin/ifconfig" \
    PFCTX_PFCTL_BIN="$u/bin/pfctl" \
    "$REAL_PHP" "$HARNESS_PHP"
}

# ---------------------------------------------------------------- 1
# Direct PHP unit test: add IPv4+IPv6, idempotent repeat, mask change, IP change, delete (incl. removed role).
t01() {
    mk_unit t01
    printf 'vtnet0: flags=8843<UP>\n\tinet 192.0.2.10 netmask 0xffffff00\n' > "$u/state/if_vtnet0"
    printf 'vtnet1: flags=8843<UP>\n\tinet 198.51.100.10 netmask 0xffffff00\n' > "$u/state/if_vtnet1"
    cat > "$u/cfg.json" <<'EOF'
{
  "interfaces": {
    "wan": {"if": "vtnet0", "enable": "", "ipaddr": "192.0.2.10", "subnet": "24"},
    "opt1": {"if": "vtnet1", "enable": "", "ipaddr": "198.51.100.10", "subnet": "24"}
  },
  "virtualip": {
    "vip": [
      {"mode": "ipalias", "interface": "wan", "subnet": "192.0.2.20", "subnet_bits": "24", "descr": "pfcontext ETH0_ALIAS0 #11223344", "uniqid": "u1"},
      {"mode": "ipalias", "interface": "opt1", "subnet": "fd00:10:20::20", "subnet_bits": "64", "descr": "pfcontext ETH1_ALIAS0 #22334455", "uniqid": "u2"}
    ]
  }
}
EOF
    # (a) Add IPv4 + IPv6 ULA; pf Disabled -> filter=0.
    _out=$(run_unit_apply)
    printf '%s\n' "$_out" | grep -qx 'PFCTX_VIP:ok changed=1 added=2 removed=0 skipped=0 filter=0' \
        && grep -q '^ADD vtnet0 192\.0\.2\.20/24$' "$u/calls.log" \
        && grep -q '^ADD vtnet1 fd00:10:20::20/64$' "$u/calls.log" \
        && ! grep -q '^FILTER_CONFIGURE$' "$u/calls.log" \
        || { echo "t01a failed: $_out"; return 1; }

    # (b) Idempotent repeat: nothing changed, zero ADD/DEL/FILTER calls.
    : > "$u/calls.log"
    _out=$(run_unit_apply)
    printf '%s\n' "$_out" | grep -qx 'PFCTX_VIP:ok changed=0 added=0 removed=0 skipped=0 filter=0' \
        && [ ! -s "$u/calls.log" ] \
        || { echo "t01b repeat not idempotent: $_out"; return 1; }

    # (c) Mask change (192.0.2.20/24 -> /32) via pending file.
    sed -i 's/"subnet_bits": "24"/"subnet_bits": "32"/' "$u/cfg.json"
    printf 'wan\tvtnet0\t192.0.2.20\t24\n' > "$u/vip.pending"
    : > "$u/calls.log"
    _out=$(run_unit_apply)
    printf '%s\n' "$_out" | grep -qx 'PFCTX_VIP:ok changed=1 added=1 removed=1 skipped=0 filter=0' \
        && grep -q '^DEL vtnet0 192\.0\.2\.20/24$' "$u/calls.log" \
        && grep -q '^ADD vtnet0 192\.0\.2\.20/32$' "$u/calls.log" \
        || { echo "t01c mask change failed: $_out"; return 1; }

    # (d) IP change (192.0.2.20/32 -> 192.0.2.25/24) + delete of opt1 whose role was removed from config.xml.
    cat > "$u/cfg.json" <<'EOF'
{
  "interfaces": {
    "wan": {"if": "vtnet0", "enable": "", "ipaddr": "192.0.2.10", "subnet": "24"}
  },
  "virtualip": {
    "vip": [
      {"mode": "ipalias", "interface": "wan", "subnet": "192.0.2.25", "subnet_bits": "24", "descr": "pfcontext ETH0_ALIAS0 #11223344", "uniqid": "u3"}
    ]
  }
}
EOF
    printf 'wan\tvtnet0\t192.0.2.20\t32\nopt1\tvtnet1\tfd00:10:20::20\t64\n' > "$u/vip.pending"
    : > "$u/calls.log"
    _out=$(run_unit_apply)
    printf '%s\n' "$_out" | grep -qx 'PFCTX_VIP:ok changed=1 added=1 removed=2 skipped=0 filter=0' \
        && grep -q '^DEL vtnet0 192\.0\.2\.20/32$' "$u/calls.log" \
        && grep -q '^DEL vtnet1 fd00:10:20::20/64$' "$u/calls.log" \
        && grep -q '^ADD vtnet0 192\.0\.2\.25/24$' "$u/calls.log" \
        || { echo "t01d IP change + removed-role delete failed: $_out"; return 1; }
    return 0
}

# ---------------------------------------------------------------- 2
# Direct PHP unit test: Requirement 3 safety guards (primary IPv4/IPv6, live DHCP primary,
# foreign VIP, CARP VIP, unchanged own VIP are NEVER brought down).
t02() {
    mk_unit t02
    cat > "$u/state/if_vtnet0" <<'EOF'
vtnet0: flags=8843<UP>
	inet 192.0.2.10 netmask 0xffffff00
	inet 192.0.2.20 netmask 0xffffff00
	inet 192.0.2.50 netmask 0xffffff00
	inet 192.0.2.60 netmask 0xffffff00
	inet6 fd00:1::1 prefixlen 64
EOF
    cat > "$u/state/if_vtnet1" <<'EOF'
vtnet1: flags=8843<UP>
	inet 198.51.100.10 netmask 0xffffff00
EOF
    cat > "$u/cfg.json" <<'EOF'
{
  "interfaces": {
    "wan": {"if": "vtnet0", "enable": "", "ipaddr": "192.0.2.10", "subnet": "24", "ipaddrv6": "fd00:1::1", "subnetv6": "64"},
    "opt1": {"if": "vtnet1", "enable": "", "ipaddr": "dhcp"}
  },
  "virtualip": {
    "vip": [
      {"mode": "ipalias", "interface": "wan", "subnet": "192.0.2.20", "subnet_bits": "24", "descr": "pfcontext ETH0_ALIAS0 #11223344", "uniqid": "u1"},
      {"mode": "ipalias", "interface": "wan", "subnet": "192.0.2.50", "subnet_bits": "24", "descr": "admin foreign vip", "uniqid": "f1"},
      {"mode": "carp",    "interface": "wan", "subnet": "192.0.2.60", "subnet_bits": "24", "descr": "carp vip", "uniqid": "c1"}
    ]
  }
}
EOF
    cat > "$u/vip.pending" <<'EOF'
wan	vtnet0	192.0.2.10	24
wan	vtnet0	fd00:1::1	64
wan	vtnet0	192.0.2.50	24
wan	vtnet0	192.0.2.60	24
wan	vtnet0	192.0.2.20	24
opt1	vtnet1	198.51.100.10	24
EOF
    : > "$u/calls.log"
    _out=$(run_unit_apply)
    printf '%s\n' "$_out" | grep -qx 'PFCTX_VIP:ok changed=0 added=0 removed=0 skipped=6 filter=0' \
        && [ ! -s "$u/calls.log" ] \
        || { echo "t02 protected IP was touched: out=[$_out] calls=[$(cat "$u/calls.log")]"; return 1; }
    return 0
}

# ---------------------------------------------------------------- 3
# Direct PHP unit test: Requirement 4 filter_configure() gating (pf Disabled -> 0, pf Enabled + changed -> 1, pf Enabled + unchanged -> 0).
t03() {
    mk_unit t03
    printf 'vtnet0: flags=8843<UP>\n\tinet 192.0.2.10 netmask 0xffffff00\n' > "$u/state/if_vtnet0"
    cat > "$u/cfg.json" <<'EOF'
{
  "interfaces": {
    "wan": {"if": "vtnet0", "enable": "", "ipaddr": "192.0.2.10", "subnet": "24"}
  },
  "virtualip": {
    "vip": [
      {"mode": "ipalias", "interface": "wan", "subnet": "192.0.2.20", "subnet_bits": "24", "descr": "pfcontext ETH0_ALIAS0 #11223344", "uniqid": "u1"},
      {"mode": "ipalias", "interface": "wan", "subnet": "192.0.2.21", "subnet_bits": "24", "descr": "pfcontext ETH0_ALIAS1 #11223345", "uniqid": "u2"}
    ]
  }
}
EOF
    # (a) pf Enabled + 2 VIPs added -> exactly 1 filter_configure().
    printf 'enabled\n' > "$u/state/pf_state"
    : > "$u/calls.log"
    _out=$(run_unit_apply)
    printf '%s\n' "$_out" | grep -qx 'PFCTX_VIP:ok changed=1 added=2 removed=0 skipped=0 filter=1' \
        && [ "$(grep -c '^FILTER_CONFIGURE$' "$u/calls.log")" -eq 1 ] \
        || { echo "t03a enabled+changed failed: $_out"; return 1; }

    # (b) pf Enabled + unchanged -> 0 filter_configure().
    : > "$u/calls.log"
    _out=$(run_unit_apply)
    printf '%s\n' "$_out" | grep -qx 'PFCTX_VIP:ok changed=0 added=0 removed=0 skipped=0 filter=0' \
        && [ "$(grep -c '^FILTER_CONFIGURE$' "$u/calls.log")" -eq 0 ] \
        || { echo "t03b enabled+unchanged called filter: $_out"; return 1; }

    # (c) pf Disabled + changed -> 0 filter_configure().
    printf 'disabled\n' > "$u/state/pf_state"
    printf 'vtnet0: flags=8843<UP>\n\tinet 192.0.2.10 netmask 0xffffff00\n' > "$u/state/if_vtnet0"
    : > "$u/calls.log"
    _out=$(run_unit_apply)
    printf '%s\n' "$_out" | grep -qx 'PFCTX_VIP:ok changed=1 added=2 removed=0 skipped=0 filter=0' \
        && [ "$(grep -c '^FILTER_CONFIGURE$' "$u/calls.log")" -eq 0 ] \
        || { echo "t03c disabled+changed called filter: $_out"; return 1; }
    return 0
}

# ---------------------------------------------------------------- 4
# Direct PHP unit test: Requirement 8 absent/disabled interface or missing role skipped cleanly (not an error).
t04() {
    mk_unit t04
    cat > "$u/cfg.json" <<'EOF'
{
  "interfaces": {
    "opt1": {"if": "vtnet1", "ipaddr": "198.51.100.10", "subnet": "24"},
    "opt2": {"if": "vtnet9", "enable": "", "ipaddr": "198.51.100.20", "subnet": "24"}
  },
  "virtualip": {
    "vip": [
      {"mode": "ipalias", "interface": "opt1", "subnet": "198.51.100.11", "subnet_bits": "24", "descr": "pfcontext ETH1_ALIAS0 #11111111", "uniqid": "u1"},
      {"mode": "ipalias", "interface": "opt2", "subnet": "198.51.100.21", "subnet_bits": "24", "descr": "pfcontext ETH2_ALIAS0 #22222222", "uniqid": "u2"},
      {"mode": "ipalias", "interface": "opt9", "subnet": "198.51.100.91", "subnet_bits": "24", "descr": "pfcontext ETH9_ALIAS0 #33333333", "uniqid": "u3"}
    ]
  }
}
EOF
    _out=$(run_unit_apply)
    printf '%s\n' "$_out" | grep -qx 'PFCTX_VIP:ok changed=0 added=0 removed=0 skipped=3 filter=0' \
        && [ "$(printf '%s\n' "$_out" | grep -c '^PFCTX_VIP:skip_iface ')" -eq 3 ] \
        || { echo "t04 absent/disabled skip failed: $_out"; return 1; }
    return 0
}

# Helper for full ContextOnly integration sandbox with real pfctxVipApply invoked by pfSsh.php mock.
vip_ctx_sandbox() {
    d="$TMPDIR_ROOT/$1"
    mkdir -p "$d/bin" "$d/net/ifaces" "$d/mnt" "$d/backup" "$d/events" "$d/var_etc" "$d/vipstate" "$d/ssh" "$d/modules"
    netmock_install "$d/bin"
    netmock_add_iface "$d/net" vtnet0 "02:00:00:00:00:10" UP "WAN" "192.0.2.10" "255.255.255.0"
    netmock_add_iface "$d/net" vtnet1 "02:00:00:00:00:20" UP "OPT1" "198.51.100.10" "255.255.255.0"
    printf 'default 192.0.2.1 UGS vtnet0\n' > "$d/net/routes"
    printf 'pf-vip-test\n' > "$d/net/hostname"
    printf 'disabled\n' > "$d/pfctl.state"

    xml_file="$d/config.xml"
    cat > "$xml_file" <<'EOF'
<?xml version="1.0"?>
<pfsense>
  <system><hostname>pf-vip-test</hostname><domain>localdomain</domain></system>
  <interfaces>
    <wan><descr>WAN</descr><enable/><if>vtnet0</if><spoofmac>02:00:00:00:00:10</spoofmac><ipaddr>192.0.2.10</ipaddr><subnet>24</subnet><gateway>WANGW</gateway></wan>
    <opt1><descr>OPT1</descr><enable/><if>vtnet1</if><spoofmac>02:00:00:00:00:20</spoofmac><ipaddr>198.51.100.10</ipaddr><subnet>24</subnet></opt1>
  </interfaces>
  <gateways>
    <defaultgw4>WANGW</defaultgw4>
    <gateway_item><interface>wan</interface><gateway>192.0.2.1</gateway><name>WANGW</name></gateway_item>
  </gateways>
</pfsense>
EOF
    LOG="$d/context.log"
    CALL_ORDER_LOG="$d/call_order.log"
    VIP_CALLS_LOG="$d/vip_calls.log"
    : > "$LOG"; : > "$CALL_ORDER_LOG"; : > "$VIP_CALLS_LOG"
    : > "$d/firstboot"
    : > "$d/cd0"

    # Build pfSsh.php mock: restartallwan logs order; pfctxVipApply converts XML to JSON & runs real pfctxVipApply!
    cat > "$d/bin/pfSsh.php" <<EOF
#!/bin/sh
echo "pfSsh.php \$*" >> "$CALL_ORDER_LOG"
if [ "\${1:-}" = "playback" ] && [ "\${2:-}" = "restartallwan" ]; then
    exit 0
fi
if [ "\${1:-}" = "playback" ] && [ "\${2:-}" = "pfctxVipApply" ]; then
    if [ "\${MOCK_VIP_FORCE_FAIL:-0}" = "1" ]; then
        echo "PFCTX_VIP:partial changed=0 added=0 removed=0 skipped=0 errors=1 filter=0"
        exit 1
    fi
    # Sync live netmock pfctl.state + ifconfig state into vipstate and export XML -> JSON for real pfctxVipApply.
    cat "$d/pfctl.state" > "$d/vipstate/pf_state" 2>/dev/null || echo disabled > "$d/vipstate/pf_state"
    "$REAL_PHP" "$XML_TO_JSON_PHP" "$xml_file" "$d/vip_cfg.json"
    # Sync netmock ifaces -> vipstate/if_<dev> on first call (preserve VIP aliases across calls).
    for _ifp in "$d/net/ifaces"/*; do
        [ -f "\$_ifp" ] || continue
        _ifn=\$(basename "\$_ifp")
        if [ ! -f "$d/vipstate/if_\$_ifn" ]; then
            "$d/bin/ifconfig" "\$_ifn" > "$d/vipstate/if_\$_ifn" 2>/dev/null || true
        fi
    done
    cat > "$d/bin/vip_ifconfig" <<'EIF'
#!/bin/sh
[ "\${MOCK_VIP_IFCONFIG_FAIL:-0}" != "1" ] || exit 1
f="$d/vipstate/if_\${1:-}"
[ -f "\$f" ] || exit 1
cat "\$f"
EIF
    cat > "$d/bin/vip_pfctl" <<'EPF'
#!/bin/sh
case "\$(cat "$d/vipstate/pf_state" 2>/dev/null || echo disabled)" in
    enabled|Enabled|ENABLED) echo "Status: Enabled for 0 days 00:01:00" ;;
    *) echo "Status: Disabled for 0 days 00:01:00" ;;
esac
exit 0
EPF
    chmod +x "$d/bin/vip_ifconfig" "$d/bin/vip_pfctl"
    MOCK_INC_DIR="$MOCK_INC" MOCK_VIP_SCRIPT="$VIP_APPLY_PHP" \
        MOCK_VIP_STATE="$d/vipstate" MOCK_VIP_CFG="$d/vip_cfg.json" \
        MOCK_VIP_CALLS="$VIP_CALLS_LOG" \
        MOCK_VIP_FAIL_MODE="\${MOCK_VIP_FAIL_MODE:-}" \
        PFCTX_VIP_PENDING_FILE="\${PFCTX_VIP_PENDING_FILE:-}" \
        PFCTX_VIP_FILTER_FILE="\${PFCTX_VIP_FILTER_FILE:-}" \
        PFCTX_VIP_ALLOW_ADD="\${PFCTX_VIP_ALLOW_ADD:-1}" \
        PFCTX_IFCONFIG_BIN="$d/bin/vip_ifconfig" PFCTX_PFCTL_BIN="$d/bin/vip_pfctl" \
        "$REAL_PHP" "$HARNESS_PHP"
    exit \$?
fi
exit 0
EOF
    chmod +x "$d/bin/pfSsh.php"
    printf '#!/bin/sh\necho "rc.reload_all" >> "%s"\nexit 0\n' "$CALL_ORDER_LOG" > "$d/bin/rc.reload_all"
    chmod +x "$d/bin/rc.reload_all"

    export PFCTX_MODULES_DIR="$d/modules" PFCTX_RUN_LOCK="$d/pfcontext.lock" \
        PFCTX_CONFIG_LOCK="$d/config.lock" PFCTX_CONFIG_CACHE="$d/config.cache" \
        PFCTX_EVENT_DIR="$d/events" PFCTX_FIRSTBOOT_FLAG="$d/firstboot" \
        PFCTX_LOGLEVEL_FILE="$d/loglevel" PFCTX_RESIZE_LOCK="$d/resize.lock" \
        PFCTX_DNS_PENDING_FILE="$d/dns.pending" PFCTX_APPLY_PENDING_FILE="$d/apply.pending" \
        PFCTX_VIP_PENDING_FILE="$d/vip.pending" PFCTX_VIP_FILTER_FILE="$d/vip.filter" PFCTX_PF_PID_FILE="$d/pfctl.pid" \
        PFCTX_VAR_ETC_DIR="$d/var_etc" PFCTX_BOOTING_FILE="$d/booting" \
        PFCTX_BRIDGES_FILE="$d/bridges" PFCTX_SSH_DIR="$d/ssh" AUTHORIZED_KEYS_FILE="$d/authorized_keys" \
        PFCTX_DNS_RELOAD_CMD="true" PFCTX_LOG="$LOG" \
        MOCK_XML_FILE="$xml_file" MOCK_NET_DIR="$d/net" MOCK_HOSTNAME_FILE="$d/net/hostname" \
        MOCK_ROUTES_FILE="$d/net/routes" MOCK_PFCTL_STATE_FILE="$d/pfctl.state"
    netmock_patch_tree "$d" "$SRC_DIR" "$CONTEXT_ONLY" "$d/bin" "$d/bin:$TOOL_BIN:$T_SYS_PATH" || return 1
    sed -i "s|/etc/rc\.reload_all|$d/bin/rc.reload_all|g" "$d/modules/reload-iface.sh"
}

# ---------------------------------------------------------------- 5
# ContextOnly integration: add, idempotent repeat (no INFO / no filter), mask change, IP change,
# delete, PFCTL=0 (no filter_configure) vs PFCTL=1 (1 filter_configure), primary IP & route intact.
t05() {
    vip_ctx_sandbox t05
    cat > "$d/mnt/context.sh" <<'EOF'
PF_CONTEXT='YES'
NETWORK='YES'
PFCTL='NO'
ETH0_MAC='02:00:00:00:00:10'
ETH0_IP='192.0.2.10'
ETH0_MASK='255.255.255.0'
ETH0_GATEWAY='192.0.2.1'
ETH0_TYPE='wan'
ETH0_ALIAS0_IP='192.0.2.20'
ETH1_MAC='02:00:00:00:00:20'
ETH1_IP='198.51.100.10'
ETH1_MASK='255.255.255.0'
ETH1_TYPE='opt1'
EOF
    # (a) Add alias with PFCTL=NO -> live ADD, 0 filter_configure, no pending left.
    sh "$d/ContextOnly" >/dev/null 2>&1 || { echo "t05a run failed"; return 1; }
    grep -q '^ADD vtnet0 192\.0\.2\.20/24$' "$VIP_CALLS_LOG" \
        && ! grep -q '^FILTER_CONFIGURE$' "$VIP_CALLS_LOG" \
        && [ ! -e "$d/vip.pending" ] \
        && grep -q 'Live VIP aliases applied (changed=1 added=1 removed=0' "$LOG" \
        || { echo "t05a add failed"; return 1; }

    # (b) Idempotent repeat -> 0 ADD/DEL/FILTER calls, 0 new "Live VIP aliases applied" INFO lines.
    : > "$LOG"; : > "$VIP_CALLS_LOG"
    sh "$d/ContextOnly" >/dev/null 2>&1 || { echo "t05b repeat failed"; return 1; }
    [ ! -s "$VIP_CALLS_LOG" ] && ! grep -q 'Live VIP aliases applied' "$LOG" \
        || { echo "t05b repeat not silent/idempotent"; return 1; }

    # (c) Mask change (.20/24 -> .20/32) with PFCTL=YES (pf Enabled) -> DEL /24 + ADD /32 + 1 FILTER_CONFIGURE.
    printf 'enabled\n' > "$d/pfctl.state"
    sed -i "s|PFCTL='NO'|PFCTL='YES'|" "$d/mnt/context.sh"
    printf "ETH0_ALIAS0_MASK='255.255.255.255'\n" >> "$d/mnt/context.sh"
    : > "$VIP_CALLS_LOG"
    sh "$d/ContextOnly" >/dev/null 2>&1 || { echo "t05c mask change failed"; return 1; }
    grep -q '^DEL vtnet0 192\.0\.2\.20/24$' "$VIP_CALLS_LOG" \
        && grep -q '^ADD vtnet0 192\.0\.2\.20/32$' "$VIP_CALLS_LOG" \
        && [ "$(grep -c '^FILTER_CONFIGURE$' "$VIP_CALLS_LOG")" -eq 1 ] \
        && [ ! -e "$d/vip.pending" ] \
        || { echo "t05c mask change bad calls: $(cat "$VIP_CALLS_LOG")"; return 1; }

    # (d) Remove alias -> DEL .20/32, primary IP 192.0.2.10 and default route 192.0.2.1 untouched.
    sed -i '/ETH0_ALIAS0_/d' "$d/mnt/context.sh"
    : > "$VIP_CALLS_LOG"
    sh "$d/ContextOnly" >/dev/null 2>&1 || { echo "t05d delete failed"; return 1; }
    grep -q '^DEL vtnet0 192\.0\.2\.20/32$' "$VIP_CALLS_LOG" \
        && [ "$(grep -c '^FILTER_CONFIGURE$' "$VIP_CALLS_LOG")" -eq 1 ] \
        && [ ! -e "$d/vip.pending" ] \
        && grep -q '192\.0\.2\.10' "$d/vipstate/if_vtnet0" \
        && grep -q '^default 192\.0\.2\.1 ' "$d/net/routes" \
        || { echo "t05d delete failed"; return 1; }
    return 0
}

# ---------------------------------------------------------------- 6
# ContextOnly integration: interruption between commit & apply (vip.pending left over),
# live apply failure (keeps pending, queues TRANSIENT retry, keeps config.xml), symlink guard.
t06() {
    vip_ctx_sandbox t06
    cat > "$d/mnt/context.sh" <<'EOF'
PF_CONTEXT='YES'
NETWORK='YES'
PFCTL='NO'
ETH0_MAC='02:00:00:00:00:10'
ETH0_IP='192.0.2.10'
ETH0_MASK='255.255.255.0'
ETH0_GATEWAY='192.0.2.1'
ETH0_TYPE='wan'
ETH0_ALIAS0_IP='192.0.2.20'
EOF
    sh "$d/ContextOnly" >/dev/null 2>&1 || return 1

    # (a) Remove alias from context, inject failure in pfctxVipApply:
    #     config.xml MUST stay committed (0 VIPs), vip.pending MUST remain (mode 600),
    #     retry event queued in $d/events, rc!=0.
    sed -i '/ETH0_ALIAS0_/d' "$d/mnt/context.sh"
    : > "$LOG"; : > "$VIP_CALLS_LOG"
    _rc=0
    MOCK_VIP_FORCE_FAIL=1 sh "$d/ContextOnly" >/dev/null 2>&1 || _rc=$?
    _mode=$(t_file_mode "$d/vip.pending")
    [ "$_rc" -ne 0 ] \
        && [ "$("$REAL_XMLSTARLET" sel -t -v 'count(//virtualip/vip)' "$xml_file")" -eq 0 ] \
        && [ -f "$d/vip.pending" ] && [ "$_mode" = "600" ] \
        && [ -n "$(find "$d/events" -name 'retry.*' 2>/dev/null)" ] \
        && grep -q '\[ERROR\].*Live VIP alias apply failed' "$LOG" \
        || { echo "t06a failure handling bad: rc=$_rc mode=$_mode"; return 1; }

    # (b) Subsequent normal run (config.xml is now UNCHANGED!) finishes bringing down 192.0.2.20 and clears vip.pending!
    : > "$VIP_CALLS_LOG"
    sh "$d/ContextOnly" >/dev/null 2>&1 || { echo "t06b recovery run failed"; return 1; }
    grep -q '^DEL vtnet0 192\.0\.2\.20/24$' "$VIP_CALLS_LOG" \
        && [ ! -e "$d/vip.pending" ] \
        || { echo "t06b did not drain pending: calls=$(cat "$VIP_CALLS_LOG")"; return 1; }

    # (c) Symlink PFCTX_VIP_PENDING_FILE is rejected before commit.
    ln -s "$d/target_file" "$d/vip.pending"
    : > "$LOG"
    _rc=0
    sh "$d/ContextOnly" >/dev/null 2>&1 || _rc=$?
    [ "$_rc" -ne 0 ] && [ -L "$d/vip.pending" ] && grep -q 'Refusing invalid or symlink VIP pending file' "$LOG" \
        || { echo "t06c symlink not rejected: rc=$_rc"; return 1; }
    return 0
}

# ---------------------------------------------------------------- 7
# ContextOnly integration: --early skips live apply & pending file; /var/run/booting skips;
# RC_RELOAD_IFACE runs restartallwan BEFORE pfctxVipApply (and pfctxVipApply still runs after it).
t07() {
    vip_ctx_sandbox t07
    cat > "$d/mnt/context.sh" <<'EOF'
PF_CONTEXT='YES'
NETWORK='YES'
PFCTL='NO'
ETH0_MAC='02:00:00:00:00:10'
ETH0_IP='192.0.2.10'
ETH0_MASK='255.255.255.0'
ETH0_GATEWAY='192.0.2.1'
ETH0_TYPE='wan'
ETH1_MAC='02:00:00:00:00:20'
ETH1_IP='198.51.100.10'
ETH1_MASK='255.255.255.0'
ETH1_TYPE='opt1'
ETH1_ALIAS0_IP='198.51.100.20'
EOF
    # (a) --early writes config.xml but does NOT call pfctxVipApply and does NOT write vip.pending.
    sh "$d/ContextOnly" --early >/dev/null 2>&1 || { echo "t07a early failed"; return 1; }
    [ "$("$REAL_XMLSTARLET" sel -t -v 'count(//virtualip/vip)' "$xml_file")" -eq 1 ] \
        && [ ! -e "$d/vip.pending" ] && [ ! -s "$CALL_ORDER_LOG" ] \
        || { echo "t07a early touched live VIPs"; return 1; }

    # (b) /var/run/booting present -> _ctx_alias_live_apply skips (no pfctxVipApply call).
    : > "$d/booting"
    _rc=0
    sh "$d/ContextOnly" >/dev/null 2>&1 || _rc=$?
    rm -f "$d/booting"
    [ "$_rc" -eq 0 ] && [ ! -s "$CALL_ORDER_LOG" ] \
        || { echo "t07b booting did not skip live apply: rc=$_rc"; return 1; }

    # (c) Change primary WAN IP (triggers RC_RELOAD_IFACE=YES -> restartallwan) while opt1 alias needs live apply:
    #     restartallwan MUST run BEFORE pfctxVipApply, and pfctxVipApply MUST still run after it!
    sed -i "s|ETH0_IP='192.0.2.10'|ETH0_IP='192.0.2.15'|" "$d/mnt/context.sh"
    : > "$CALL_ORDER_LOG"; : > "$VIP_CALLS_LOG"
    sh "$d/ContextOnly" >/dev/null 2>&1 || { echo "t07c reload+vip failed"; return 1; }
    _l_wan=$(grep -n 'pfSsh\.php playback restartallwan' "$CALL_ORDER_LOG" | head -n 1 | cut -d: -f1)
    _l_vip=$(grep -n 'pfSsh\.php playback pfctxVipApply' "$CALL_ORDER_LOG" | head -n 1 | cut -d: -f1)
    [ -n "$_l_wan" ] && [ -n "$_l_vip" ] && [ "$_l_wan" -lt "$_l_vip" ] \
        && grep -q '^ADD vtnet1 198\.51\.100\.20/24$' "$VIP_CALLS_LOG" \
        || { echo "t07c ordering failed: wan=$_l_wan vip=$_l_vip log=$(cat "$CALL_ORDER_LOG")"; return 1; }
    return 0
}

# ---------------------------------------------------------------- 8
# Packaging, golden-image cleanup, and _pfctx_ctl_vars contract.
t08() {
    grep -q 'etc/phpshellsessions/pfctxVipApply' "$SRC_DIR/build-package.sh" \
        && grep -q '/etc/phpshellsessions/pfctxVipApply' "$SCRIPT_DIR/test_packaging.sh" \
        && grep -q 'PFCTX_VIP_PENDING_FILE' "$GOLDEN_IMAGE" \
        && grep -q 'PFCTX_VIP_FILTER_FILE' "$GOLDEN_IMAGE" \
        && sed -n '/^readonly _pfctx_ctl_vars="$/,/^"$/p' "$CONTEXT_ONLY" | grep -q 'PFCTX_VIP_PENDING_FILE' \
        && sed -n '/^readonly _pfctx_ctl_vars="$/,/^"$/p' "$CONTEXT_ONLY" | grep -q 'PFCTX_VIP_FILTER_FILE'
}

# ---------------------------------------------------------------- 9
# r2 #1: sole live IPv4 = old own VIP on static/none/empty ipaddr -> REMOVED;
# on dynamic (dhcp) ipaddr -> NOT removed, WARN logged, removed from pending (no loop).
t09() {
    # (a) ipaddr=none and empty ipaddr: sole live IPv4 is old own VIP -> removed!
    mk_unit t09a
    printf 'vtnet1: flags=8843<UP>\n\tinet 198.51.100.20 netmask 0xffffff00\n' > "$u/state/if_vtnet1"
    printf 'vtnet2: flags=8843<UP>\n\tinet 198.51.100.30 netmask 0xffffff00\n' > "$u/state/if_vtnet2"
    cat > "$u/cfg.json" <<'EOF'
{
  "interfaces": {
    "opt1": {"if": "vtnet1", "enable": "", "ipaddr": "none"},
    "opt2": {"if": "vtnet2", "enable": ""}
  },
  "virtualip": {"vip": []}
}
EOF
    printf 'opt1\tvtnet1\t198.51.100.20\t24\nopt2\tvtnet2\t198.51.100.30\t24\n' > "$u/vip.pending"
    _out=$(run_unit_apply)
    printf '%s\n' "$_out" | grep -qx 'PFCTX_VIP:ok changed=1 added=0 removed=2 skipped=0 filter=0' \
        && grep -q '^DEL vtnet1 198\.51\.100\.20/24$' "$u/calls.log" \
        && grep -q '^DEL vtnet2 198\.51\.100\.30/24$' "$u/calls.log" \
        || { echo "t09a static/none sole IPv4 not removed: $_out"; return 1; }

    # (b) ipaddr=dhcp: first live IPv4 -> NOT removed, WARN emitted, ok sentinel clears pending.
    vip_ctx_sandbox t09b
    "$REAL_XMLSTARLET" ed -L -u "//interfaces/opt1/ipaddr" -v "dhcp" -d "//interfaces/opt1/subnet" "$xml_file" || return 1
    printf 'vtnet1: flags=8843<UP>\n\tinet 198.51.100.10 netmask 0xffffff00\n' > "$d/vipstate/if_vtnet1"
    printf 'opt1\tvtnet1\t198.51.100.10\t24\n' > "$d/vip.pending"
    cat > "$d/mnt/context.sh" <<'EOF'
PF_CONTEXT='YES'
NETWORK='YES'
PFCTL='NO'
ETH0_MAC='02:00:00:00:00:10'
ETH0_IP='192.0.2.10'
ETH0_MASK='255.255.255.0'
ETH0_GATEWAY='192.0.2.1'
ETH0_TYPE='wan'
EOF
    : > "$LOG"; : > "$VIP_CALLS_LOG"
    sh "$d/ContextOnly" >/dev/null 2>&1 || { echo "t09b run failed"; return 1; }
    [ ! -s "$VIP_CALLS_LOG" ] \
        && [ ! -e "$d/vip.pending" ] \
        && grep -q '\[WARN\].*dynamic interface.*reboot or interface reload' "$LOG" \
        || { echo "t09b dhcp guard failed: calls=$(cat "$VIP_CALLS_LOG")"; return 1; }
    return 0
}

# ---------------------------------------------------------------- 10
# r2 #2: ifconfig read failure on an existing device during removal -> partial/error,
# keeps vip.pending and queues retry; next run with working ifconfig completes removal.
t10() {
    vip_ctx_sandbox t10
    cat > "$d/mnt/context.sh" <<'EOF'
PF_CONTEXT='YES'
NETWORK='YES'
PFCTL='NO'
ETH0_MAC='02:00:00:00:00:10'
ETH0_IP='192.0.2.10'
ETH0_MASK='255.255.255.0'
ETH0_GATEWAY='192.0.2.1'
ETH0_TYPE='wan'
ETH0_ALIAS0_IP='192.0.2.20'
EOF
    sh "$d/ContextOnly" >/dev/null 2>&1 || return 1
    sed -i '/ETH0_ALIAS0_/d' "$d/mnt/context.sh"
    : > "$LOG"; : > "$VIP_CALLS_LOG"
    _rc=0
    MOCK_VIP_IFCONFIG_FAIL=1 sh "$d/ContextOnly" >/dev/null 2>&1 || _rc=$?
    [ "$_rc" -ne 0 ] \
        && [ -f "$d/vip.pending" ] \
        && [ -n "$(find "$d/events" -name 'retry.*' 2>/dev/null)" ] \
        && grep -q '\[ERROR\].*Live VIP alias apply failed.*partial.*errors=1' "$LOG" \
        || { echo "t10a ifconfig fail did not retain pending: rc=$_rc"; return 1; }
    # Retry with working ifconfig succeeds and removes 192.0.2.20.
    : > "$VIP_CALLS_LOG"
    sh "$d/ContextOnly" >/dev/null 2>&1 || { echo "t10b retry failed"; return 1; }
    grep -q '^DEL vtnet0 192\.0\.2\.20/24$' "$VIP_CALLS_LOG" \
        && [ ! -e "$d/vip.pending" ] \
        || { echo "t10b retry did not remove VIP: calls=$(cat "$VIP_CALLS_LOG")"; return 1; }
    return 0
}

# ---------------------------------------------------------------- 11
# r2 #3: NETWORK!=YES: no pending -> pfctxVipApply NOT called at all; with pending -> drains pending
# removals without adding missing own VIPs from config.xml.
t11() {
    vip_ctx_sandbox t11
    # Seed config.xml with an own VIP on wan, but NOT yet present on live vtnet0.
    cat > "$d/mnt/context.sh" <<'EOF'
PF_CONTEXT='YES'
NETWORK='YES'
PFCTL='NO'
ETH0_MAC='02:00:00:00:00:10'
ETH0_IP='192.0.2.10'
ETH0_MASK='255.255.255.0'
ETH0_GATEWAY='192.0.2.1'
ETH0_TYPE='wan'
ETH0_ALIAS0_IP='192.0.2.20'
EOF
    sh "$d/ContextOnly" --early >/dev/null 2>&1 || return 1
    # (a) NETWORK=NO and no vip.pending -> pfctxVipApply must NOT be called.
    sed -i "s|NETWORK='YES'|NETWORK='NO'|" "$d/mnt/context.sh"
    : > "$CALL_ORDER_LOG"; : > "$VIP_CALLS_LOG"
    sh "$d/ContextOnly" >/dev/null 2>&1 || { echo "t11a run failed"; return 1; }
    [ ! -s "$CALL_ORDER_LOG" ] && [ ! -s "$VIP_CALLS_LOG" ] \
        || { echo "t11a called playback under NETWORK=NO without pending"; return 1; }

    # (b) NETWORK=NO with existing vip.pending -> removes pending address, does NOT add 192.0.2.20.
    printf 'vtnet0: flags=8843<UP>\n\tinet 192.0.2.10 netmask 0xffffff00\n\tinet 192.0.2.99 netmask 0xffffff00\n' > "$d/vipstate/if_vtnet0"
    printf 'wan\tvtnet0\t192.0.2.99\t24\n' > "$d/vip.pending"
    : > "$VIP_CALLS_LOG"
    sh "$d/ContextOnly" >/dev/null 2>&1 || { echo "t11b run failed"; return 1; }
    grep -q '^DEL vtnet0 192\.0\.2\.99/24$' "$VIP_CALLS_LOG" \
        && ! grep -q '^ADD ' "$VIP_CALLS_LOG" \
        && [ ! -e "$d/vip.pending" ] \
        || { echo "t11b bad calls under NETWORK=NO: $(cat "$VIP_CALLS_LOG")"; return 1; }
    return 0
}

# ---------------------------------------------------------------- 12
# r2 #4 & #5: deferred /var/run/pfcontext.vip.filter across PFCTL=NO -> PFCTL=YES (1 reload,
# then 0 on next run, symlink rejected), plus DEBUG log level for skip_iface.
t12() {
    vip_ctx_sandbox t12
    cat > "$d/mnt/context.sh" <<'EOF'
PF_CONTEXT='YES'
NETWORK='YES'
PFCTL='NO'
ETH0_MAC='02:00:00:00:00:10'
ETH0_IP='192.0.2.10'
ETH0_MASK='255.255.255.0'
ETH0_GATEWAY='192.0.2.1'
ETH0_TYPE='wan'
ETH0_ALIAS0_IP='192.0.2.20'
EOF
    # (a) Add VIP with PFCTL=NO (pf Disabled) -> 0 filter_configure, vip.filter created with mode 600.
    : > "$VIP_CALLS_LOG"
    sh "$d/ContextOnly" >/dev/null 2>&1 || { echo "t12a failed"; return 1; }
    _fmode=$(t_file_mode "$d/vip.filter")
    grep -q '^ADD vtnet0 192\.0\.2\.20/24$' "$VIP_CALLS_LOG" \
        && ! grep -q '^FILTER_CONFIGURE$' "$VIP_CALLS_LOG" \
        && [ -f "$d/vip.filter" ] && [ "$_fmode" = "600" ] \
        || { echo "t12a bad state: mode=$_fmode calls=$(cat "$VIP_CALLS_LOG")"; return 1; }

    # (b) Switch to PFCTL=YES with unchanged VIP -> pf enabled, exactly 1 filter_configure, vip.filter removed.
    sed -i "s|PFCTL='NO'|PFCTL='YES'|" "$d/mnt/context.sh"
    : > "$VIP_CALLS_LOG"
    sh "$d/ContextOnly" >/dev/null 2>&1 || { echo "t12b failed"; return 1; }
    [ "$(grep -c '^FILTER_CONFIGURE$' "$VIP_CALLS_LOG")" -eq 1 ] \
        && ! grep -q '^ADD \|^DEL ' "$VIP_CALLS_LOG" \
        && [ ! -e "$d/vip.filter" ] \
        || { echo "t12b deferred filter reload failed: calls=$(cat "$VIP_CALLS_LOG")"; return 1; }

    # (c) Repeat run with PFCTL=YES and unchanged VIP -> 0 filter_configure.
    : > "$VIP_CALLS_LOG"
    sh "$d/ContextOnly" >/dev/null 2>&1 || { echo "t12c failed"; return 1; }
    [ ! -s "$VIP_CALLS_LOG" ] || { echo "t12c repeat called filter: $(cat "$VIP_CALLS_LOG")"; return 1; }

    # (d) Symlink PFCTX_VIP_FILTER_FILE is rejected without dereferencing.
    ln -s "$d/target_flt" "$d/vip.filter"
    : > "$LOG"
    _rc=0
    sh "$d/ContextOnly" >/dev/null 2>&1 || _rc=$?
    [ "$_rc" -ne 0 ] && [ -L "$d/vip.filter" ] && grep -q 'Refusing invalid or symlink VIP filter marker' "$LOG" \
        || { echo "t12d symlink filter marker not rejected: rc=$_rc"; return 1; }
    rm -f "$d/vip.filter"

    # (e) skip_iface is logged at DEBUG, never INFO.
    "$REAL_XMLSTARLET" ed -L -d "//interfaces/opt1/enable" "$xml_file" || return 1
    cat > "$d/mnt/context.sh" <<'EOF'
PF_CONTEXT='YES'
NETWORK='YES'
PFCTL='NO'
ETH0_MAC='02:00:00:00:00:10'
ETH0_IP='192.0.2.10'
ETH0_MASK='255.255.255.0'
ETH0_GATEWAY='192.0.2.1'
ETH0_TYPE='wan'
ETH1_MAC='02:00:00:00:00:20'
ETH1_TYPE='opt1'
ETH1_ALIAS0_IP='198.51.100.20'
EOF
    : > "$LOG"
    PFCTX_LOG_DEBUG=1 sh "$d/ContextOnly" >/dev/null 2>&1 || return 1
    grep -q '\[DEBUG\].*Live VIP apply skipped interface' "$LOG" \
        && ! grep -q '\[INFO\].*Live VIP apply skipped interface' "$LOG" \
        || { echo "t12e skip_iface not logged at DEBUG"; return 1; }
    return 0
}

run_case 1 "pfctxVipApply PHP unit: add IPv4+IPv6, idempotent repeat, mask/IP change, delete (incl. removed role)" t01
run_case 2 "pfctxVipApply PHP unit: safety guards (primary IPv4/IPv6, DHCP primary, foreign/CARP/unchanged VIP)" t02
run_case 3 "pfctxVipApply PHP unit: filter_configure() gated on changed && pf Enabled (0/1/0)" t03
run_case 4 "pfctxVipApply PHP unit: absent/disabled interface or missing role skipped cleanly" t04
run_case 5 "ContextOnly live VIP: add, silent repeat, mask change, delete, PFCTL=0 vs PFCTL=1, primary/route intact" t05
run_case 6 "ContextOnly live VIP: failure keeps 0600 pending & queues retry, recovery on UNCHANGED, symlink guard" t06
run_case 7 "ContextOnly live VIP: --early and booting skip; RC_RELOAD_IFACE runs before pfctxVipApply" t07
run_case 8 "Contract: pfctxVipApply packaged, golden-image cleans vip.pending/vip.filter, _pfctx_ctl_vars protects vars" t08
run_case 9 "r2 #1: sole live IPv4 = old VIP on static/none -> removed; on dhcp -> kept with WARN and pending cleared" t09
run_case 10 "r2 #2: ifconfig read failure on existing device -> partial/retry keeping pending, then recovery" t10
run_case 11 "r2 #3: NETWORK=NO skips playback without pending, drains pending without adding missing VIPs" t11
run_case 12 "r2 #4/#5: deferred vip.filter (0600) reloads once on PFCTL=YES, symlink rejected, skip_iface at DEBUG" t12

# ---------------------------------------------------------------- 13
# r3 (single-owner durable vip.filter written BEFORE first live mutation):
# (a) partial failure after 1st successful ADD with PFCTL=NO -> retry with 0 changes -> PFCTL=YES -> 1 reload;
# (b) abrupt kill of helper right after live ADD (before sentinel), both PFCTL=NO and PFCTL=YES -> marker
#     survives and next run with PFCTL=YES performs 1 reload and removes marker;
# (c) marker write failure (read-only dir or symlink) -> ZERO addresses modified, returns partial error.
t13() {
    # (a) Partial failure after 1st successful ADD under PFCTL=NO.
    vip_ctx_sandbox t13a
    cat > "$d/mnt/context.sh" <<'EOF'
PF_CONTEXT='YES'
NETWORK='YES'
PFCTL='NO'
ETH0_MAC='02:00:00:00:00:10'
ETH0_IP='192.0.2.10'
ETH0_MASK='255.255.255.0'
ETH0_GATEWAY='192.0.2.1'
ETH0_TYPE='wan'
ETH0_ALIAS0_IP='192.0.2.20'
ETH0_ALIAS1_IP='192.0.2.21'
EOF
    : > "$VIP_CALLS_LOG"
    _rc=0
    MOCK_VIP_FAIL_MODE=add_fail_second sh "$d/ContextOnly" >/dev/null 2>&1 || _rc=$?
    [ "$_rc" -ne 0 ] && [ -f "$d/vip.filter" ] \
        && grep -q '^ADD vtnet0 192\.0\.2\.20/24$' "$VIP_CALLS_LOG" \
        && ! grep -q '^FILTER_CONFIGURE$' "$VIP_CALLS_LOG" \
        || { echo "t13a step1 failed: rc=$_rc"; return 1; }
    # Retry without ALIAS1 (0 new live changes while PFCTL=NO): vip.filter MUST stay!
    sed -i '/ETH0_ALIAS1_/d' "$d/mnt/context.sh"
    : > "$VIP_CALLS_LOG"
    sh "$d/ContextOnly" >/dev/null 2>&1 || { echo "t13a step2 retry failed"; return 1; }
    [ -f "$d/vip.filter" ] && ! grep -q '^FILTER_CONFIGURE$' "$VIP_CALLS_LOG" \
        || { echo "t13a step2 lost marker or reloaded while pf disabled"; return 1; }
    # Switch to PFCTL=YES -> 1 filter_configure(), marker deleted!
    sed -i "s|PFCTL='NO'|PFCTL='YES'|" "$d/mnt/context.sh"
    : > "$VIP_CALLS_LOG"
    sh "$d/ContextOnly" >/dev/null 2>&1 || { echo "t13a step3 enable pf failed"; return 1; }
    [ "$(grep -c '^FILTER_CONFIGURE$' "$VIP_CALLS_LOG")" -eq 1 ] && [ ! -e "$d/vip.filter" ] \
        || { echo "t13a step3 bad filter reload: calls=$(cat "$VIP_CALLS_LOG")"; return 1; }

    # (b) Helper killed immediately after live ADD (before sentinel), tested with both PFCTL=YES and PFCTL=NO.
    for _pfm in YES NO; do
        vip_ctx_sandbox "t13b_${_pfm}"
        [ "$_pfm" = "YES" ] && printf 'enabled\n' > "$d/pfctl.state"
        cat > "$d/mnt/context.sh" <<EOF
PF_CONTEXT='YES'
NETWORK='YES'
PFCTL='${_pfm}'
ETH0_MAC='02:00:00:00:00:10'
ETH0_IP='192.0.2.10'
ETH0_MASK='255.255.255.0'
ETH0_GATEWAY='192.0.2.1'
ETH0_TYPE='wan'
ETH0_ALIAS0_IP='192.0.2.20'
EOF
        : > "$VIP_CALLS_LOG"
        _rc=0
        MOCK_VIP_FAIL_MODE=kill_after_add sh "$d/ContextOnly" >/dev/null 2>&1 || _rc=$?
        [ "$_rc" -ne 0 ] && [ -f "$d/vip.filter" ] \
            && grep -q '^ADD vtnet0 192\.0\.2\.20/24$' "$VIP_CALLS_LOG" \
            && ! grep -q '^FILTER_CONFIGURE$' "$VIP_CALLS_LOG" \
            || { echo "t13b (${_pfm}) marker not written before live ADD: rc=$_rc"; return 1; }
        # Next run with PFCTL=YES (address already live -> changed=0) reloads filter once and clears marker!
        sed -i "s|PFCTL='NO'|PFCTL='YES'|" "$d/mnt/context.sh"
        : > "$VIP_CALLS_LOG"
        sh "$d/ContextOnly" >/dev/null 2>&1 || { echo "t13b (${_pfm}) recovery failed"; return 1; }
        [ "$(grep -c '^FILTER_CONFIGURE$' "$VIP_CALLS_LOG")" -eq 1 ] \
            && ! grep -q '^ADD \|^DEL ' "$VIP_CALLS_LOG" \
            && [ ! -e "$d/vip.filter" ] \
            || { echo "t13b (${_pfm}) recovery did not reload filter: calls=$(cat "$VIP_CALLS_LOG")"; return 1; }
    done

    # (c) Marker write failure (symlink or non-existent parent dir) -> ZERO addresses modified, partial error.
    mk_unit t13c
    printf 'vtnet0: flags=8843<UP>\n\tinet 192.0.2.10 netmask 0xffffff00\n' > "$u/state/if_vtnet0"
    cat > "$u/cfg.json" <<'EOF'
{
  "interfaces": {
    "wan": {"if": "vtnet0", "enable": "", "ipaddr": "192.0.2.10", "subnet": "24"}
  },
  "virtualip": {
    "vip": [
      {"mode": "ipalias", "interface": "wan", "subnet": "192.0.2.20", "subnet_bits": "24", "descr": "pfcontext ETH0_ALIAS0 #11223344", "uniqid": "u1"}
    ]
  }
}
EOF
    ln -s "$u/target" "$u/vip.filter"
    : > "$u/calls.log"
    _out=$(run_unit_apply "" "$u/vip.filter")
    printf '%s\n' "$_out" | grep -q '^PFCTX_VIP:partial changed=0 added=0 removed=0 skipped=0 errors=1 filter=0$' \
        && [ ! -s "$u/calls.log" ] \
        || { echo "t13c symlink marker allowed mutation: out=[$_out] calls=[$(cat "$u/calls.log")]"; return 1; }
    : > "$u/calls.log"
    _out=$(run_unit_apply "" "$u/no_such_dir/vip.filter")
    printf '%s\n' "$_out" | grep -q '^PFCTX_VIP:partial changed=0 added=0 removed=0 skipped=0 errors=1 filter=0$' \
        && [ ! -s "$u/calls.log" ] \
        || { echo "t13c unwritable marker allowed mutation: out=[$_out] calls=[$(cat "$u/calls.log")]"; return 1; }
    return 0
}

run_case 13 "r3: durable vip.filter before mutation (partial, kill after ADD with PFCTL=YES/NO, marker write fail)" t13
run_cases_wait

echo "SUMMARY: PASS=$PASS_COUNT FAIL=$FAIL_COUNT SKIP=$SKIP_COUNT"
[ "$FAIL_COUNT" -eq 0 ]
