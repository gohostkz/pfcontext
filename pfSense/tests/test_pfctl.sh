#!/bin/sh
set -eu

SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
# shellcheck source=tests/lib_common.sh
. "$SCRIPT_DIR/lib_common.sh"
REPO_DIR=$(CDPATH= cd -- "$SCRIPT_DIR/.." && pwd)

CONTEXT_ONLY="$REPO_DIR/etc/context.d/ContextOnly"
PFCTL_MOD="$REPO_DIR/etc/context.d/modules/pfctl.sh"
SYNC_CONF="$REPO_DIR/etc/context.d/modules/sync-conf.sh"
RELOAD_IFACE="$REPO_DIR/etc/context.d/modules/reload-iface.sh"
FIXTURE_XML="$SCRIPT_DIR/fixtures/config.xml"
PFCTX_MODULES_DIR="${PFCTX_MODULES_DIR:-$REPO_DIR/etc/context.d/modules}"
export PFCTX_MODULES_DIR

PASS_COUNT=0
FAIL_COUNT=0
SKIP_COUNT=0


if ! command -v python3 >/dev/null 2>&1; then
    report_case "0" "Проверка зависимостей (python3)" "SKIP" "python3 not found"
    echo "SUMMARY: PASS=$PASS_COUNT FAIL=$FAIL_COUNT SKIP=$SKIP_COUNT"
    exit 0
fi

if ! command -v md5 >/dev/null 2>&1 && ! command -v md5sum >/dev/null 2>&1; then
    report_case "0" "Проверка зависимостей (md5/md5sum)" "SKIP" "md5 and md5sum not found"
    echo "SUMMARY: PASS=$PASS_COUNT FAIL=$FAIL_COUNT SKIP=$SKIP_COUNT"
    exit 0
fi

for req in "$CONTEXT_ONLY" "$PFCTL_MOD" "$SYNC_CONF" "$RELOAD_IFACE" "$FIXTURE_XML"; do
    if [ ! -f "$req" ]; then
        report_case "0" "Проверка файлов проекта ($req)" "FAIL" "missing_required_file"
        echo "SUMMARY: PASS=$PASS_COUNT FAIL=$FAIL_COUNT SKIP=$SKIP_COUNT"
        exit 1
    fi
done


REAL_XMLSTARLET=$(resolve_xmlstarlet_binary || true)
if [ "${REQUIRE_REAL_XMLSTARLET:-0}" = "1" ] && [ -z "$REAL_XMLSTARLET" ]; then
    report_case "0" "Проверка зависимостей (real xmlstarlet)" "SKIP" "xmlstarlet binary not found (REQUIRE_REAL_XMLSTARLET=1)"
    echo "SUMMARY: PASS=$PASS_COUNT FAIL=$FAIL_COUNT SKIP=$SKIP_COUNT"
    exit 0
fi

TMPDIR_ROOT=$(mktemp -d "${TMPDIR:-/tmp}/pfctx_pfctl.XXXXXX")
trap 'rm -rf "$TMPDIR_ROOT"' EXIT
export PFCTX_LOGLEVEL_FILE="$TMPDIR_ROOT/loglevel"

MOCK_BIN="$TMPDIR_ROOT/bin"
mkdir -p "$MOCK_BIN"

# Wrapper for xml (uses real xmlstarlet when installed unless fault-injected; otherwise Python ElementTree subset)
cat > "$MOCK_BIN/xml" <<'EOF'
#!/usr/bin/env python3
import copy
import os
import subprocess
import sys
import xml.etree.ElementTree as ET

args = sys.argv[1:]
real_bin = os.environ.get('REAL_XMLSTARLET_BIN', '')
real_mode = os.environ.get('MOCK_REAL_XML') == '1'

def check_faults():
    if real_mode or not args:
        return
    subcmd = args[0]
    if subcmd == 'sel':
        target_file = args[-1]
        fail_sel = os.environ.get('MOCK_FAIL_XML_SEL_FILE', '')
        fail_count = os.environ.get('MOCK_FAIL_XML_COUNT_FILE', '')
        fail_hash_sel = os.environ.get('MOCK_FAIL_XML_HASH_SEL_FILE', '')
        is_count = '-v' in args and any(a.startswith('count(') for a in args)
        is_ifaces = '-c' in args and '//interfaces' in args
        if fail_sel and os.path.abspath(target_file) == os.path.abspath(fail_sel):
            sys.stderr.write('Simulated xml sel failure\n')
            sys.exit(1)
        if is_count and fail_count and os.path.abspath(target_file) == os.path.abspath(fail_count):
            print('99')
            sys.stderr.write('Simulated xml count failure\n')
            sys.exit(1)
        if is_ifaces and fail_hash_sel and os.path.abspath(target_file) == os.path.abspath(fail_hash_sel):
            sys.stderr.write('Simulated xml sel //interfaces failure\n')
            sys.exit(1)
    elif subcmd == 'fo':
        if os.environ.get('MOCK_FAIL_XML_FO') == '1':
            sys.stderr.write('Simulated xml fo failure\n')
            sys.exit(1)
    elif subcmd == 'ed':
        target_file = args[-1]
        fail_ed = os.environ.get('MOCK_FAIL_XML_ED_FILE', '')
        noop_ed = os.environ.get('MOCK_NOOP_XML_ED_FILE', '')
        if fail_ed and os.path.abspath(target_file) == os.path.abspath(fail_ed):
            sys.stderr.write('Simulated xml ed failure\n')
            sys.exit(1)
        if noop_ed and os.path.abspath(target_file) == os.path.abspath(noop_ed):
            sys.exit(0)

check_faults()

def after_ed(file_path):
    # Fault injection: side effects of an otherwise successful edit that the post-write verification has to
    # notice. MOCK_ED_DROP_FLAG=<tag> removes that element from every interface; MOCK_ED_DUP_WAN=1 duplicates wan.
    if real_mode:
        return
    drop = os.environ.get('MOCK_ED_DROP_FLAG', '')
    dup_wan = os.environ.get('MOCK_ED_DUP_WAN', '') == '1'
    if not drop and not dup_wan:
        return
    tree = ET.parse(file_path)
    ifaces = tree.getroot().find('interfaces')
    if drop:
        for parent in list(ifaces):
            for child in list(parent):
                if child.tag == drop:
                    parent.remove(child)
    if dup_wan and ifaces.find('wan') is not None:
        # The copy carries no flag elements: only the count of the target interface itself changes.
        dup = copy.deepcopy(ifaces.find('wan'))
        for child in list(dup):
            if child.tag in ('blockpriv', 'blockbogons'):
                dup.remove(child)
        ifaces.append(dup)
    tree.write(file_path, encoding='utf-8', xml_declaration=True)

def sel_extra(file_path):
    # Fault injection: MOCK_XML_SEL_EXTRA_LINE_FILE=<file> makes `sel` on that file print a second, bogus line.
    extra = os.environ.get('MOCK_XML_SEL_EXTRA_LINE_FILE', '')
    return (not real_mode) and bool(extra) and os.path.abspath(file_path) == os.path.abspath(extra)

if real_bin:
    if args and args[0] == 'sel' and sel_extra(args[-1]):
        res = subprocess.run([real_bin] + args, stdout=subprocess.PIPE, universal_newlines=True)
        sys.stdout.write(res.stdout.rstrip('\n') + '\nBOGUS\n')
        sys.exit(res.returncode)
    res = subprocess.run([real_bin] + args)
    if res.returncode == 0 and args and args[0] == 'ed':
        after_ed(args[-1])
    sys.exit(res.returncode)

def find_nodes(root, xpath):
    parts = [p for p in xpath.strip('/').split('/') if p]
    if parts == ['interfaces']:
        return root.findall('./interfaces')
    if len(parts) == 2 and parts[0] == 'interfaces':
        return root.findall('./interfaces/' + parts[1])
    if len(parts) == 3 and parts[0] == 'interfaces':
        return root.findall('./interfaces/' + parts[1] + '/' + parts[2])
    return []

def delete_nodes(root, xpath):
    parts = [p for p in xpath.strip('/').split('/') if p]
    if len(parts) == 3 and parts[0] == 'interfaces':
        for parent in root.findall('./interfaces/' + parts[1]):
            for child in list(parent):
                if child.tag == parts[2]:
                    parent.remove(child)

if args[0] == 'sel':
    file_path = args[-1]
    tree = ET.parse(file_path)
    root = tree.getroot()
    if '-v' in args:
        # Walk the option list: every -v count(...) adds its number, every -o adds its literal text, so the
        # batched `-v count(a) -o " " -v count(b) ...` call of pfctl.sh yields "1 0 0" like the real xml sel.
        out = []
        counted = False
        i = 1
        while i < len(args) - 1:
            if args[i] == '-v' and args[i + 1].startswith('count(') and args[i + 1].endswith(')'):
                out.append(str(len(find_nodes(root, args[i + 1][len('count('):-1]))))
                counted = True
                i += 2
            elif args[i] == '-o':
                out.append(args[i + 1])
                i += 2
            elif args[i] == '-v':
                counted = False
                break
            else:
                i += 1
        if counted:
            if sel_extra(file_path):
                out.append('\nBOGUS')
            print(''.join(out))
            sys.exit(0)
    if '-c' in args:
        idx = args.index('-c')
        xp = args[idx + 1]
        nodes = find_nodes(root, xp)
        if nodes:
            sys.stdout.write(''.join(ET.tostring(n, encoding='unicode') for n in nodes))
            sys.exit(0)
        sys.exit(1)
    sys.exit(1)

elif args[0] == 'fo':
    data = sys.stdin.read()
    if not data.strip():
        sys.exit(1)
    el = ET.fromstring(data)
    try:
        ET.indent(el, space='  ')
    except AttributeError:
        pass
    sys.stdout.write(ET.tostring(el, encoding='unicode'))
    sys.exit(0)

elif args[0] == 'ed':
    file_path = args[-1]
    tree = ET.parse(file_path)
    root = tree.getroot()
    i = 1
    while i < len(args) - 1:
        if args[i] == '-L':
            i += 1
        elif args[i] == '-d':
            xp = args[i + 1]
            delete_nodes(root, xp)
            i += 2
        elif args[i] == '-s':
            # -s <xpath> -t elem -n <name> -v <val>
            xp = args[i + 1]
            name = args[i + 5]
            val = args[i + 7]
            for parent in find_nodes(root, xp):
                sub = ET.SubElement(parent, name)
                if val:
                    sub.text = val
            i += 8
        else:
            i += 1
    tree.write(file_path, encoding='utf-8', xml_declaration=True)
    after_ed(file_path)
    sys.exit(0)

sys.exit(1)
EOF
chmod +x "$MOCK_BIN/xml"

cat > "$MOCK_BIN/pfSsh.php" <<'EOF'
#!/bin/sh
if [ "${1:-}" = "playback" ] && [ "${2:-}" = "restartallwan" ]; then
    if [ -n "${RESTART_COUNT_FILE:-}" ]; then
        cnt=0
        [ -f "$RESTART_COUNT_FILE" ] && cnt=$(cat "$RESTART_COUNT_FILE")
        echo $((cnt + 1)) > "$RESTART_COUNT_FILE"
    fi
fi
exit 0
EOF
chmod +x "$MOCK_BIN/pfSsh.php"

cat > "$MOCK_BIN/pfctl" <<'EOF'
#!/bin/sh
if [ -n "${PFCTL_COUNT_FILE:-}" ]; then
    cnt=0
    [ -f "$PFCTL_COUNT_FILE" ] && cnt=$(cat "$PFCTL_COUNT_FILE")
    echo $((cnt + 1)) > "$PFCTL_COUNT_FILE"
fi
if [ "${1:-}" = "-s" ] && [ "${2:-}" = "info" ]; then
    echo "Status: Enabled"
fi
exit 0
EOF
chmod +x "$MOCK_BIN/pfctl"

export REAL_XMLSTARLET_BIN="$REAL_XMLSTARLET"
export PATH="$MOCK_BIN:$PATH"

TAIL_BLOCK="$TMPDIR_ROOT/tail_block.sh"
sed -n '/^# Remove the PID file after successful completion of operations/,$p' "$CONTEXT_ONLY" > "$TAIL_BLOCK"

xml_count() {
    MOCK_REAL_XML=1 "$MOCK_BIN/xml" sel -t -v "count($1)" "$2"
}

iface_md5() {
    MOCK_REAL_XML=1 "$MOCK_BIN/xml" sel -t -c "//interfaces" "$1" \
        | MOCK_REAL_XML=1 "$MOCK_BIN/xml" fo -n \
        | tr -d '\n' \
        | if command -v md5 >/dev/null 2>&1; then md5; else md5sum | awk '{print $1}'; fi
}

node_xml_dump() {
    python3 - "$1" "$2" <<'PYEOF'
import sys, xml.etree.ElementTree as ET
tree = ET.parse(sys.argv[1])
root = tree.getroot()
el = root.find('./interfaces/' + sys.argv[2])
if el is not None:
    for n in el.iter():
        if n.text is not None and not n.text.strip():
            n.text = None
        if n.tail is not None and not n.tail.strip():
            n.tail = None
    print(ET.tostring(el, encoding='unicode'))
else:
    print('')
PYEOF
}

build_iface_xml() {
    target="$1"
    ifaces_spec="$2"
    wan_priv="$3"
    wan_bogon="$4"
    python3 - "$FIXTURE_XML" "$target" "$ifaces_spec" "$wan_priv" "$wan_bogon" <<'PYEOF'
import sys
import xml.etree.ElementTree as ET

src, dst, spec, priv_cnt, bogon_cnt = sys.argv[1:6]
tree = ET.parse(src)
root = tree.getroot()
ifaces = root.find('interfaces')
for ch in list(ifaces):
    ifaces.remove(ch)

for idx, name in enumerate([s for s in spec.split(',') if s]):
    el = ET.SubElement(ifaces, name)
    ET.SubElement(el, 'descr').text = name.upper()
    ET.SubElement(el, 'if').text = f'vtnet{idx}'
    ET.SubElement(el, 'ipaddr').text = f'10.0.{idx}.1'
    ET.SubElement(el, 'subnet').text = '24'
    if name == 'wan':
        for _ in range(int(priv_cnt)):
            ET.SubElement(el, 'blockpriv')
        for _ in range(int(bogon_cnt)):
            ET.SubElement(el, 'blockbogons')

tree.write(dst, encoding='utf-8', xml_declaration=True)
PYEOF
}

reset_env() {
    export MOCK_FAIL_XML_SEL_FILE=""
    export MOCK_FAIL_XML_COUNT_FILE=""
    export MOCK_FAIL_XML_HASH_SEL_FILE=""
    export MOCK_FAIL_XML_FO=0
    export MOCK_FAIL_XML_ED_FILE=""
    export MOCK_NOOP_XML_ED_FILE=""
    export MOCK_ED_DROP_FLAG=""
    export MOCK_ED_DUP_WAN=""
    export MOCK_XML_SEL_EXTRA_LINE_FILE=""
    export RESTART_COUNT_FILE=""
    export PFCTL_COUNT_FILE=""
    PASSWORD_SYNC_FAILED="NO"
    XML_SYNC_FAILED="NO"
    CONTEXT_ERROR="NO"
    RC_RELOAD_ALL="NO"
    RC_RELOAD_IFACE="NO"
    PFCTL=""
    BLOCK_PRIVATE_NETWORKS="YES"
    BLOCK_BOGON_NETWORKS="YES"
    export PASSWORD_SYNC_FAILED XML_SYNC_FAILED CONTEXT_ERROR RC_RELOAD_ALL RC_RELOAD_IFACE
}

run_pipeline() {
    tail_rc=0
    . "$PFCTL_MOD"
    . "$SYNC_CONF"
    . "$RELOAD_IFACE"
    ( . "$TAIL_BLOCK" ) || tail_rc=$?
}

# 1: Enable blockpriv
(
    d="$TMPDIR_ROOT/c1"; mkdir -p "$d"
    xml_file="$d/config.xml"; backup_xml_file="$d/backup.xml"; LOG="$d/ctx.log"; PID="$d/net.pid"
    : > "$LOG"; echo add > "$PID"
    build_iface_xml "$xml_file" "wan,lan" 0 1
    cp "$xml_file" "$backup_xml_file"
    reset_env; export RESTART_COUNT_FILE="$d/r.cnt"; echo 0 > "$RESTART_COUNT_FILE"
    BLOCK_PRIVATE_NETWORKS="YES"; BLOCK_BOGON_NETWORKS="YES"
    run_pipeline
    [ "$tail_rc" -eq 0 ] && [ "$(xml_count "//interfaces/wan/blockpriv" "$xml_file")" -eq 1 ] \
        && [ "$(xml_count "//interfaces/wan/blockbogons" "$xml_file")" -eq 1 ] \
        && [ "${RC_RELOAD_IFACE}" = "YES" ] && [ "$(cat "$RESTART_COUNT_FILE")" -eq 1 ]
) && report_case "1" "Включение blockpriv" "PASS" "blockpriv=1_reload=YES" || report_case "1" "Включение blockpriv" "FAIL" "unexpected_state"

# 2: Disable blockpriv
(
    d="$TMPDIR_ROOT/c2"; mkdir -p "$d"
    xml_file="$d/config.xml"; backup_xml_file="$d/backup.xml"; LOG="$d/ctx.log"; PID="$d/net.pid"
    : > "$LOG"; echo add > "$PID"
    build_iface_xml "$xml_file" "wan,lan" 1 1
    cp "$xml_file" "$backup_xml_file"
    reset_env; export RESTART_COUNT_FILE="$d/r.cnt"; echo 0 > "$RESTART_COUNT_FILE"
    BLOCK_PRIVATE_NETWORKS="NO"; BLOCK_BOGON_NETWORKS="YES"
    run_pipeline
    [ "$tail_rc" -eq 0 ] && [ "$(xml_count "//interfaces/wan/blockpriv" "$xml_file")" -eq 0 ] \
        && [ "$(xml_count "//interfaces/wan/blockbogons" "$xml_file")" -eq 1 ] \
        && [ "${RC_RELOAD_IFACE}" = "YES" ] && [ "$(cat "$RESTART_COUNT_FILE")" -eq 1 ]
) && report_case "2" "Отключение blockpriv" "PASS" "blockpriv=0_reload=YES" || report_case "2" "Отключение blockpriv" "FAIL" "unexpected_state"

# 3: Enable blockbogons
(
    d="$TMPDIR_ROOT/c3"; mkdir -p "$d"
    xml_file="$d/config.xml"; backup_xml_file="$d/backup.xml"; LOG="$d/ctx.log"; PID="$d/net.pid"
    : > "$LOG"; echo add > "$PID"
    build_iface_xml "$xml_file" "wan,lan" 1 0
    cp "$xml_file" "$backup_xml_file"
    reset_env; export RESTART_COUNT_FILE="$d/r.cnt"; echo 0 > "$RESTART_COUNT_FILE"
    BLOCK_PRIVATE_NETWORKS="YES"; BLOCK_BOGON_NETWORKS="YES"
    run_pipeline
    [ "$tail_rc" -eq 0 ] && [ "$(xml_count "//interfaces/wan/blockbogons" "$xml_file")" -eq 1 ] \
        && [ "$(xml_count "//interfaces/wan/blockpriv" "$xml_file")" -eq 1 ] \
        && [ "${RC_RELOAD_IFACE}" = "YES" ] && [ "$(cat "$RESTART_COUNT_FILE")" -eq 1 ]
) && report_case "3" "Включение blockbogons" "PASS" "blockbogons=1_reload=YES" || report_case "3" "Включение blockbogons" "FAIL" "unexpected_state"

# 4: Disable blockbogons
(
    d="$TMPDIR_ROOT/c4"; mkdir -p "$d"
    xml_file="$d/config.xml"; backup_xml_file="$d/backup.xml"; LOG="$d/ctx.log"; PID="$d/net.pid"
    : > "$LOG"; echo add > "$PID"
    build_iface_xml "$xml_file" "wan,lan" 1 1
    cp "$xml_file" "$backup_xml_file"
    reset_env; export RESTART_COUNT_FILE="$d/r.cnt"; echo 0 > "$RESTART_COUNT_FILE"
    BLOCK_PRIVATE_NETWORKS="YES"; BLOCK_BOGON_NETWORKS="NO"
    run_pipeline
    [ "$tail_rc" -eq 0 ] && [ "$(xml_count "//interfaces/wan/blockbogons" "$xml_file")" -eq 0 ] \
        && [ "$(xml_count "//interfaces/wan/blockpriv" "$xml_file")" -eq 1 ] \
        && [ "${RC_RELOAD_IFACE}" = "YES" ] && [ "$(cat "$RESTART_COUNT_FILE")" -eq 1 ]
) && report_case "4" "Отключение blockbogons" "PASS" "blockbogons=0_reload=YES" || report_case "4" "Отключение blockbogons" "FAIL" "unexpected_state"

# 5: Enable both simultaneously
(
    d="$TMPDIR_ROOT/c5"; mkdir -p "$d"
    xml_file="$d/config.xml"; backup_xml_file="$d/backup.xml"; LOG="$d/ctx.log"; PID="$d/net.pid"
    : > "$LOG"; echo add > "$PID"
    build_iface_xml "$xml_file" "wan,lan" 0 0
    cp "$xml_file" "$backup_xml_file"
    reset_env; export RESTART_COUNT_FILE="$d/r.cnt"; echo 0 > "$RESTART_COUNT_FILE"
    BLOCK_PRIVATE_NETWORKS="YES"; BLOCK_BOGON_NETWORKS="YES"
    run_pipeline
    [ "$tail_rc" -eq 0 ] && [ "$(xml_count "//interfaces/wan/blockpriv" "$xml_file")" -eq 1 ] \
        && [ "$(xml_count "//interfaces/wan/blockbogons" "$xml_file")" -eq 1 ] \
        && [ "${RC_RELOAD_IFACE}" = "YES" ]
) && report_case "5" "Одновременное включение обоих параметров" "PASS" "both=1_reload=YES" || report_case "5" "Одновременное включение обоих параметров" "FAIL" "unexpected_state"

# 6: Disable both simultaneously
(
    d="$TMPDIR_ROOT/c6"; mkdir -p "$d"
    xml_file="$d/config.xml"; backup_xml_file="$d/backup.xml"; LOG="$d/ctx.log"; PID="$d/net.pid"
    : > "$LOG"; echo add > "$PID"
    build_iface_xml "$xml_file" "wan,lan" 1 1
    cp "$xml_file" "$backup_xml_file"
    reset_env; export RESTART_COUNT_FILE="$d/r.cnt"; echo 0 > "$RESTART_COUNT_FILE"
    BLOCK_PRIVATE_NETWORKS="NO"; BLOCK_BOGON_NETWORKS="NO"
    run_pipeline
    [ "$tail_rc" -eq 0 ] && [ "$(xml_count "//interfaces/wan/blockpriv" "$xml_file")" -eq 0 ] \
        && [ "$(xml_count "//interfaces/wan/blockbogons" "$xml_file")" -eq 0 ] \
        && [ "${RC_RELOAD_IFACE}" = "YES" ]
) && report_case "6" "Одновременное отключение обоих параметров" "PASS" "both=0_reload=YES" || report_case "6" "Одновременное отключение обоих параметров" "FAIL" "unexpected_state"

# 7: Repeated application of identical context
(
    d="$TMPDIR_ROOT/c7"; mkdir -p "$d"
    xml_file="$d/config.xml"; backup_xml_file="$d/backup.xml"; LOG="$d/ctx.log"; PID="$d/net.pid"
    : > "$LOG"; echo add > "$PID"
    build_iface_xml "$xml_file" "wan,lan" 0 0
    cp "$xml_file" "$backup_xml_file"
    reset_env; export RESTART_COUNT_FILE="$d/r.cnt"; echo 0 > "$RESTART_COUNT_FILE"
    BLOCK_PRIVATE_NETWORKS="YES"; BLOCK_BOGON_NETWORKS="YES"
    run_pipeline
    calls1=$(cat "$RESTART_COUNT_FILE")

    backup_xml_file="$d/backup2.xml"
    cp "$xml_file" "$backup_xml_file"
    h_before=$(iface_md5 "$backup_xml_file")
    RC_RELOAD_IFACE="NO"
    run_pipeline
    calls2=$(cat "$RESTART_COUNT_FILE")
    [ "$tail_rc" -eq 0 ] && [ "$calls1" -eq 1 ] && [ "$calls2" -eq 1 ] \
        && [ "$hash1" = "$h_before" ] && [ "$hash1" = "$hash2" ] \
        && [ "${RC_RELOAD_IFACE}" = "NO" ] && [ ! -f "$backup_xml_file" ]
) && report_case "7" "Повторное применение одинакового контекста" "PASS" "idempotent_restarts=1_then_0" || report_case "7" "Повторное применение одинакового контекста" "FAIL" "not_idempotent"

# 8: Deduplicate blockpriv
(
    d="$TMPDIR_ROOT/c8"; mkdir -p "$d"
    xml_file="$d/config.xml"; backup_xml_file="$d/backup.xml"; LOG="$d/ctx.log"; PID="$d/net.pid"
    : > "$LOG"; echo add > "$PID"
    build_iface_xml "$xml_file" "wan,lan" 3 1
    cp "$xml_file" "$backup_xml_file"
    reset_env; export RESTART_COUNT_FILE="$d/r.cnt"; echo 0 > "$RESTART_COUNT_FILE"
    BLOCK_PRIVATE_NETWORKS="YES"; BLOCK_BOGON_NETWORKS="YES"
    run_pipeline
    [ "$tail_rc" -eq 0 ] && [ "$(xml_count "//interfaces/wan/blockpriv" "$xml_file")" -eq 1 ] \
        && [ "${RC_RELOAD_IFACE}" = "YES" ]
) && report_case "8" "Устранение дублирующихся blockpriv" "PASS" "dedup_3_to_1" || report_case "8" "Устранение дублирующихся blockpriv" "FAIL" "dedup_failed"

# 9: Deduplicate blockbogons
(
    d="$TMPDIR_ROOT/c9"; mkdir -p "$d"
    xml_file="$d/config.xml"; backup_xml_file="$d/backup.xml"; LOG="$d/ctx.log"; PID="$d/net.pid"
    : > "$LOG"; echo add > "$PID"
    build_iface_xml "$xml_file" "wan,lan" 1 3
    cp "$xml_file" "$backup_xml_file"
    reset_env; export RESTART_COUNT_FILE="$d/r.cnt"; echo 0 > "$RESTART_COUNT_FILE"
    BLOCK_PRIVATE_NETWORKS="YES"; BLOCK_BOGON_NETWORKS="YES"
    run_pipeline
    [ "$tail_rc" -eq 0 ] && [ "$(xml_count "//interfaces/wan/blockbogons" "$xml_file")" -eq 1 ] \
        && [ "${RC_RELOAD_IFACE}" = "YES" ]
) && report_case "9" "Устранение дублирующихся blockbogons" "PASS" "dedup_3_to_1" || report_case "9" "Устранение дублирующихся blockbogons" "FAIL" "dedup_failed"

# 10: Unset parameters default to YES
(
    d="$TMPDIR_ROOT/c10"; mkdir -p "$d"
    xml_file="$d/config.xml"; backup_xml_file="$d/backup.xml"; LOG="$d/ctx.log"; PID="$d/net.pid"
    : > "$LOG"; echo add > "$PID"
    build_iface_xml "$xml_file" "wan,lan" 0 0
    cp "$xml_file" "$backup_xml_file"
    reset_env; export RESTART_COUNT_FILE="$d/r.cnt"; echo 0 > "$RESTART_COUNT_FILE"
    unset BLOCK_PRIVATE_NETWORKS BLOCK_BOGON_NETWORKS
    run_pipeline
    [ "$tail_rc" -eq 0 ] && [ "$(xml_count "//interfaces/wan/blockpriv" "$xml_file")" -eq 1 ] \
        && [ "$(xml_count "//interfaces/wan/blockbogons" "$xml_file")" -eq 1 ]
) && report_case "10" "Отсутствующий параметр" "PASS" "defaults_to_YES" || report_case "10" "Отсутствующий параметр" "FAIL" "default_failed"

# 11: Empty parameters default to YES
(
    d="$TMPDIR_ROOT/c11"; mkdir -p "$d"
    xml_file="$d/config.xml"; backup_xml_file="$d/backup.xml"; LOG="$d/ctx.log"; PID="$d/net.pid"
    : > "$LOG"; echo add > "$PID"
    build_iface_xml "$xml_file" "wan,lan" 0 0
    cp "$xml_file" "$backup_xml_file"
    reset_env; export RESTART_COUNT_FILE="$d/r.cnt"; echo 0 > "$RESTART_COUNT_FILE"
    BLOCK_PRIVATE_NETWORKS=""; BLOCK_BOGON_NETWORKS=""
    run_pipeline
    [ "$tail_rc" -eq 0 ] && [ "$(xml_count "//interfaces/wan/blockpriv" "$xml_file")" -eq 1 ] \
        && [ "$(xml_count "//interfaces/wan/blockbogons" "$xml_file")" -eq 1 ]
) && report_case "11" "Пустой параметр" "PASS" "empty_defaults_to_YES" || report_case "11" "Пустой параметр" "FAIL" "empty_default_failed"

# 12: Invalid parameter value
(
    d="$TMPDIR_ROOT/c12"; mkdir -p "$d"
    xml_file="$d/config.xml"; backup_xml_file="$d/backup.xml"; LOG="$d/ctx.log"; PID="$d/net.pid"
    : > "$LOG"; echo add > "$PID"
    build_iface_xml "$xml_file" "wan,lan" 0 1
    cp "$xml_file" "$backup_xml_file"
    reset_env; export RESTART_COUNT_FILE="$d/r.cnt"; echo 0 > "$RESTART_COUNT_FILE"
    BLOCK_PRIVATE_NETWORKS="INVALID_VAL"; BLOCK_BOGON_NETWORKS="NO"
    run_pipeline
    [ "$tail_rc" -eq 1 ] && [ "${XML_SYNC_FAILED}" = "YES" ] && [ "${CONTEXT_ERROR}" = "YES" ] \
        && [ "$(xml_count "//interfaces/wan/blockpriv" "$xml_file")" -eq 0 ] \
        && [ "$(xml_count "//interfaces/wan/blockbogons" "$xml_file")" -eq 1 ] \
        && [ "$(cat "$RESTART_COUNT_FILE")" -eq 0 ] \
        && grep -q "ERROR: invalid BLOCK_PRIVATE_NETWORKS value" "$LOG"
) && report_case "12" "Некорректное значение параметра" "PASS" "rejected_no_partial_change_rc=1" || report_case "12" "Некорректное значение параметра" "FAIL" "invalid_value_accepted"

# 13: network variable unset
(
    d="$TMPDIR_ROOT/c13"; mkdir -p "$d"
    xml_file="$d/config.xml"; backup_xml_file="$d/backup.xml"; LOG="$d/ctx.log"; PID="$d/net.pid"
    : > "$LOG"; echo add > "$PID"
    build_iface_xml "$xml_file" "wan,lan" 0 0
    cp "$xml_file" "$backup_xml_file"
    reset_env; export RESTART_COUNT_FILE="$d/r.cnt"; echo 0 > "$RESTART_COUNT_FILE"
    unset network
    BLOCK_PRIVATE_NETWORKS="YES"; BLOCK_BOGON_NETWORKS="YES"
    run_pipeline
    [ "$tail_rc" -eq 0 ] && [ "$(xml_count "//interfaces/wan/blockpriv" "$xml_file")" -eq 1 ] \
        && [ "$(xml_count "//interfaces/lan/blockpriv" "$xml_file")" -eq 0 ]
) && report_case "13" "Переменная network не определена" "PASS" "explicit_wan_updated" || report_case "13" "Переменная network не определена" "FAIL" "failed_without_network"

# 14: network variable contains lan
(
    d="$TMPDIR_ROOT/c14"; mkdir -p "$d"
    xml_file="$d/config.xml"; backup_xml_file="$d/backup.xml"; LOG="$d/ctx.log"; PID="$d/net.pid"
    : > "$LOG"; echo add > "$PID"
    build_iface_xml "$xml_file" "wan,lan" 0 0
    cp "$xml_file" "$backup_xml_file"
    lan_before=$(node_xml_dump "$xml_file" "lan")
    reset_env; export RESTART_COUNT_FILE="$d/r.cnt"; echo 0 > "$RESTART_COUNT_FILE"
    network="lan"
    BLOCK_PRIVATE_NETWORKS="YES"; BLOCK_BOGON_NETWORKS="YES"
    run_pipeline
    lan_after=$(node_xml_dump "$xml_file" "lan")
    [ "$tail_rc" -eq 0 ] && [ "$(xml_count "//interfaces/wan/blockpriv" "$xml_file")" -eq 1 ] \
        && [ "$(xml_count "//interfaces/lan/blockpriv" "$xml_file")" -eq 0 ] \
        && [ "$lan_before" = "$lan_after" ]
) && report_case "14" "Переменная network содержит lan" "PASS" "lan_untouched_wan_updated" || report_case "14" "Переменная network содержит lan" "FAIL" "lan_modified"

# 15: network variable contains opt1
(
    d="$TMPDIR_ROOT/c15"; mkdir -p "$d"
    xml_file="$d/config.xml"; backup_xml_file="$d/backup.xml"; LOG="$d/ctx.log"; PID="$d/net.pid"
    : > "$LOG"; echo add > "$PID"
    build_iface_xml "$xml_file" "wan,lan,opt1" 0 0
    cp "$xml_file" "$backup_xml_file"
    opt1_before=$(node_xml_dump "$xml_file" "opt1")
    reset_env; export RESTART_COUNT_FILE="$d/r.cnt"; echo 0 > "$RESTART_COUNT_FILE"
    network="opt1"
    BLOCK_PRIVATE_NETWORKS="YES"; BLOCK_BOGON_NETWORKS="YES"
    run_pipeline
    opt1_after=$(node_xml_dump "$xml_file" "opt1")
    [ "$tail_rc" -eq 0 ] && [ "$(xml_count "//interfaces/wan/blockpriv" "$xml_file")" -eq 1 ] \
        && [ "$(xml_count "//interfaces/opt1/blockpriv" "$xml_file")" -eq 0 ] \
        && [ "$opt1_before" = "$opt1_after" ]
) && report_case "15" "Переменная network содержит opt1" "PASS" "opt1_untouched_wan_updated" || report_case "15" "Переменная network содержит opt1" "FAIL" "opt1_modified"

# 16: WAN missing in XML
(
    d="$TMPDIR_ROOT/c16"; mkdir -p "$d"
    xml_file="$d/config.xml"; backup_xml_file="$d/backup.xml"; LOG="$d/ctx.log"; PID="$d/net.pid"
    : > "$LOG"; echo add > "$PID"
    build_iface_xml "$xml_file" "lan,opt1" 0 0
    cp "$xml_file" "$backup_xml_file"
    lan_before=$(node_xml_dump "$xml_file" "lan")
    opt1_before=$(node_xml_dump "$xml_file" "opt1")
    reset_env; export RESTART_COUNT_FILE="$d/r.cnt"; echo 0 > "$RESTART_COUNT_FILE"
    BLOCK_PRIVATE_NETWORKS="YES"; BLOCK_BOGON_NETWORKS="YES"
    run_pipeline
    [ "$tail_rc" -eq 0 ] && [ "$(xml_count "//interfaces/wan" "$xml_file")" -eq 0 ] \
        && [ "$lan_before" = "$(node_xml_dump "$xml_file" "lan")" ] \
        && [ "$opt1_before" = "$(node_xml_dump "$xml_file" "opt1")" ] \
        && [ "${RC_RELOAD_IFACE}" = "NO" ] && [ "$(cat "$RESTART_COUNT_FILE")" -eq 0 ] \
        && ! grep -q "target interface wan not found" "$LOG"
) && report_case "16" "WAN отсутствует в XML" "PASS" "wan_not_created_lan_opt_untouched" || report_case "16" "WAN отсутствует в XML" "FAIL" "wan_created_or_other_modified"

# 16b: the same skip (no wan role) is still recorded at DEBUG level
(
    d="$TMPDIR_ROOT/c16b"; mkdir -p "$d"
    xml_file="$d/config.xml"; backup_xml_file="$d/backup.xml"; LOG="$d/ctx.log"; PID="$d/net.pid"
    : > "$LOG"; echo add > "$PID"
    build_iface_xml "$xml_file" "lan,opt1" 0 0
    cp "$xml_file" "$backup_xml_file"
    reset_env; export RESTART_COUNT_FILE="$d/r.cnt"; echo 0 > "$RESTART_COUNT_FILE"
    export PFCTX_LOG_DEBUG=1
    BLOCK_PRIVATE_NETWORKS="YES"; BLOCK_BOGON_NETWORKS="YES"
    run_pipeline
    grep -q "target interface wan not found" "$LOG"
) && report_case "16b" "WAN отсутствует в XML: skip логируется на уровне DEBUG" "PASS" "debug_skip_recorded" || report_case "16b" "WAN отсутствует в XML: skip логируется на уровне DEBUG" "FAIL" "debug_skip_missing"

# 17: Config contains WAN, LAN, and multiple OPT interfaces
(
    d="$TMPDIR_ROOT/c17"; mkdir -p "$d"
    xml_file="$d/config.xml"; backup_xml_file="$d/backup.xml"; LOG="$d/ctx.log"; PID="$d/net.pid"
    : > "$LOG"; echo add > "$PID"
    build_iface_xml "$xml_file" "wan,lan,opt1,opt2" 0 0
    cp "$xml_file" "$backup_xml_file"
    lan_before=$(node_xml_dump "$xml_file" "lan")
    opt1_before=$(node_xml_dump "$xml_file" "opt1")
    opt2_before=$(node_xml_dump "$xml_file" "opt2")
    reset_env; export RESTART_COUNT_FILE="$d/r.cnt"; echo 0 > "$RESTART_COUNT_FILE"
    BLOCK_PRIVATE_NETWORKS="YES"; BLOCK_BOGON_NETWORKS="NO"
    run_pipeline
    [ "$tail_rc" -eq 0 ] \
        && [ "$(xml_count "//interfaces/wan/blockpriv" "$xml_file")" -eq 1 ] \
        && [ "$(xml_count "//interfaces/wan/blockbogons" "$xml_file")" -eq 0 ] \
        && [ "$lan_before" = "$(node_xml_dump "$xml_file" "lan")" ] \
        && [ "$opt1_before" = "$(node_xml_dump "$xml_file" "opt1")" ] \
        && [ "$opt2_before" = "$(node_xml_dump "$xml_file" "opt2")" ]
) && report_case "17" "Конфигурация содержит WAN, LAN и несколько OPT-интерфейсов" "PASS" "only_wan_modified" || report_case "17" "Конфигурация содержит WAN, LAN и несколько OPT-интерфейсов" "FAIL" "other_ifaces_modified"

# 18: XML read error (xml sel fails while printing garbage '99')
(
    d="$TMPDIR_ROOT/c18"; mkdir -p "$d"
    xml_file="$d/config.xml"; backup_xml_file="$d/backup.xml"; LOG="$d/ctx.log"; PID="$d/net.pid"
    : > "$LOG"; echo add > "$PID"
    build_iface_xml "$xml_file" "wan,lan" 0 0
    cp "$xml_file" "$backup_xml_file"
    reset_env; export RESTART_COUNT_FILE="$d/r.cnt"; echo 0 > "$RESTART_COUNT_FILE"
    export MOCK_FAIL_XML_COUNT_FILE="$backup_xml_file"
    BLOCK_PRIVATE_NETWORKS="YES"; BLOCK_BOGON_NETWORKS="YES"
    run_pipeline
    [ "$tail_rc" -eq 1 ] && [ "${XML_SYNC_FAILED}" = "YES" ] && [ "${CONTEXT_ERROR}" = "YES" ] \
        && [ "$(xml_count "//interfaces/wan/blockpriv" "$xml_file")" -eq 0 ] \
        && [ "$(cat "$RESTART_COUNT_FILE")" -eq 0 ] && [ -f "$PID" ]
) && report_case "18" "Ошибка чтения XML" "PASS" "partial_count_discarded_rc=1" || report_case "18" "Ошибка чтения XML" "FAIL" "read_error_unhandled"

# 19: XML write error (xml ed fails)
(
    d="$TMPDIR_ROOT/c19"; mkdir -p "$d"
    xml_file="$d/config.xml"; backup_xml_file="$d/backup.xml"; LOG="$d/ctx.log"; PID="$d/net.pid"
    : > "$LOG"; echo add > "$PID"
    build_iface_xml "$xml_file" "wan,lan" 0 0
    cp "$xml_file" "$backup_xml_file"
    reset_env; export RESTART_COUNT_FILE="$d/r.cnt"; echo 0 > "$RESTART_COUNT_FILE"
    export MOCK_FAIL_XML_ED_FILE="$backup_xml_file"
    BLOCK_PRIVATE_NETWORKS="YES"; BLOCK_BOGON_NETWORKS="YES"
    run_pipeline
    [ "$tail_rc" -eq 1 ] && [ "${XML_SYNC_FAILED}" = "YES" ] && [ "${CONTEXT_ERROR}" = "YES" ] \
        && [ "$(xml_count "//interfaces/wan/blockpriv" "$xml_file")" -eq 0 ] \
        && [ "$(cat "$RESTART_COUNT_FILE")" -eq 0 ] && [ -f "$backup_xml_file" ]
) && report_case "19" "Ошибка записи XML" "PASS" "write_error_aborted_rc=1" || report_case "19" "Ошибка записи XML" "FAIL" "write_error_unhandled"

# 20: xml ed returns 0, but no changes occurred
(
    d="$TMPDIR_ROOT/c20"; mkdir -p "$d"
    xml_file="$d/config.xml"; backup_xml_file="$d/backup.xml"; LOG="$d/ctx.log"; PID="$d/net.pid"
    : > "$LOG"; echo add > "$PID"
    build_iface_xml "$xml_file" "wan,lan" 0 0
    cp "$xml_file" "$backup_xml_file"
    reset_env; export RESTART_COUNT_FILE="$d/r.cnt"; echo 0 > "$RESTART_COUNT_FILE"
    export MOCK_NOOP_XML_ED_FILE="$backup_xml_file"
    BLOCK_PRIVATE_NETWORKS="YES"; BLOCK_BOGON_NETWORKS="YES"
    run_pipeline
    [ "$tail_rc" -eq 1 ] && [ "${XML_SYNC_FAILED}" = "YES" ] && [ "${CONTEXT_ERROR}" = "YES" ] \
        && [ "$(xml_count "//interfaces/wan/blockpriv" "$xml_file")" -eq 0 ] \
        && [ "$(cat "$RESTART_COUNT_FILE")" -eq 0 ] \
        && grep -q "post-write verification failed" "$LOG"
) && report_case "20" "XML-команда вернула 0, но изменения отсутствуют" "PASS" "post_verify_caught_noop" || report_case "20" "XML-команда вернула 0, но изменения отсутствуют" "FAIL" "noop_missed"

# 21: Checksum calculation failure
(
    d="$TMPDIR_ROOT/c21"; mkdir -p "$d"
    xml_file="$d/config.xml"; backup_xml_file="$d/backup.xml"; LOG="$d/ctx.log"; PID="$d/net.pid"
    : > "$LOG"; echo add > "$PID"
    build_iface_xml "$xml_file" "wan,lan" 1 1
    cp "$xml_file" "$backup_xml_file"
    reset_env; export RESTART_COUNT_FILE="$d/r.cnt"; echo 0 > "$RESTART_COUNT_FILE"
    export MOCK_FAIL_XML_FO=1
    BLOCK_PRIVATE_NETWORKS="YES"; BLOCK_BOGON_NETWORKS="YES"
    run_pipeline
    [ "$tail_rc" -eq 1 ] && [ "${XML_SYNC_FAILED}" = "YES" ] && [ "${CONTEXT_ERROR}" = "YES" ] \
        && [ "${RC_RELOAD_IFACE}" = "NO" ] && [ "$(cat "$RESTART_COUNT_FILE")" -eq 0 ] \
        && grep -q "failed to calculate interfaces checksum" "$LOG"
) && report_case "21" "Ошибка вычисления контрольной суммы" "PASS" "checksum_fail_aborted_rc=1" || report_case "21" "Ошибка вычисления контрольной суммы" "FAIL" "checksum_fail_unhandled"

# 22: RC_RELOAD_IFACE already set to YES before pfctl.sh
(
    d="$TMPDIR_ROOT/c22"; mkdir -p "$d"
    xml_file="$d/config.xml"; backup_xml_file="$d/backup.xml"; LOG="$d/ctx.log"; PID="$d/net.pid"
    : > "$LOG"; echo add > "$PID"
    build_iface_xml "$xml_file" "wan,lan" 1 1
    cp "$xml_file" "$backup_xml_file"
    reset_env; export RESTART_COUNT_FILE="$d/r.cnt"; echo 0 > "$RESTART_COUNT_FILE"
    RC_RELOAD_IFACE="YES"
    BLOCK_PRIVATE_NETWORKS="YES"; BLOCK_BOGON_NETWORKS="YES"
    run_pipeline
    [ "$tail_rc" -eq 0 ] && [ "$hash1" = "$hash2" ] && [ "${RC_RELOAD_IFACE}" = "YES" ] \
        && [ "$(cat "$RESTART_COUNT_FILE")" -eq 1 ]
) && report_case "22" "RC_RELOAD_IFACE уже установлен в YES" "PASS" "preserved_YES_when_hashes_equal" || report_case "22" "RC_RELOAD_IFACE уже установлен в YES" "FAIL" "reload_flag_reset"

# 23: Interface changes performed before pfctl.sh
(
    d="$TMPDIR_ROOT/c23"; mkdir -p "$d"
    xml_file="$d/config.xml"; backup_xml_file="$d/backup.xml"; LOG="$d/ctx.log"; PID="$d/net.pid"
    : > "$LOG"; echo add > "$PID"
    build_iface_xml "$xml_file" "wan,lan" 1 1
    cp "$xml_file" "$backup_xml_file"
    sed 's|<ipaddr>10.0.1.1</ipaddr>|<ipaddr>10.0.99.1</ipaddr>|' "$backup_xml_file" > "$backup_xml_file.tmp" && mv "$backup_xml_file.tmp" "$backup_xml_file"
    reset_env; export RESTART_COUNT_FILE="$d/r.cnt"; echo 0 > "$RESTART_COUNT_FILE"
    RC_RELOAD_IFACE="NO"
    BLOCK_PRIVATE_NETWORKS="YES"; BLOCK_BOGON_NETWORKS="YES"
    run_pipeline
    [ "$tail_rc" -eq 0 ] && [ "$hash1" != "$hash2" ] && [ "${RC_RELOAD_IFACE}" = "YES" ] \
        && [ "$(cat "$RESTART_COUNT_FILE")" -eq 1 ] && grep -q '10.0.99.1' "$xml_file"
) && report_case "23" "Изменения интерфейсов выполнены до подключения pfctl.sh" "PASS" "detected_diff_reload=YES" || report_case "23" "Изменения интерфейсов выполнены до подключения pfctl.sh" "FAIL" "prior_diff_missed"

# 24: Unchanged XML does not initiate restart
(
    d="$TMPDIR_ROOT/c24"; mkdir -p "$d"
    xml_file="$d/config.xml"; backup_xml_file="$d/backup.xml"; LOG="$d/ctx.log"; PID="$d/net.pid"
    : > "$LOG"; echo add > "$PID"
    build_iface_xml "$xml_file" "wan,lan" 1 1
    cp "$xml_file" "$backup_xml_file"
    reset_env; export RESTART_COUNT_FILE="$d/r.cnt"; echo 0 > "$RESTART_COUNT_FILE"
    RC_RELOAD_IFACE="NO"
    BLOCK_PRIVATE_NETWORKS="YES"; BLOCK_BOGON_NETWORKS="YES"
    run_pipeline
    [ "$tail_rc" -eq 0 ] && [ "$hash1" = "$hash2" ] && [ "${RC_RELOAD_IFACE}" = "NO" ] \
        && [ "$(cat "$RESTART_COUNT_FILE")" -eq 0 ] && [ ! -f "$backup_xml_file" ]
) && report_case "24" "Неизменный XML не инициирует перезапуск" "PASS" "no_reload_on_unchanged_xml" || report_case "24" "Неизменный XML не инициирует перезапуск" "FAIL" "false_reload"

# 25: Error in pfctl.sh prevents saving corrupted XML and unjustified reload/pfctl
(
    d="$TMPDIR_ROOT/c25"; mkdir -p "$d"
    xml_file="$d/config.xml"; backup_xml_file="$d/backup.xml"; LOG="$d/ctx.log"; PID="$d/net.pid"
    : > "$LOG"; echo add > "$PID"
    build_iface_xml "$xml_file" "wan,lan" 0 0
    cp "$xml_file" "$backup_xml_file"
    xml_before=$(cat "$xml_file")
    reset_env
    export RESTART_COUNT_FILE="$d/r.cnt"; echo 0 > "$RESTART_COUNT_FILE"
    export PFCTL_COUNT_FILE="$d/p.cnt"; echo 0 > "$PFCTL_COUNT_FILE"
    # Fail during second tag write (after first tag might have been attempted) via invalid BOGON + valid PRIV,
    # and also test with MOCK_FAIL_XML_HASH_SEL_FILE when blockpriv succeeded
    export MOCK_FAIL_XML_HASH_SEL_FILE="$backup_xml_file"
    RC_RELOAD_ALL="YES"; RC_RELOAD_IFACE="YES"; PFCTL="NO"
    BLOCK_PRIVATE_NETWORKS="YES"; BLOCK_BOGON_NETWORKS="YES"
    run_pipeline
    xml_after=$(cat "$xml_file")
    [ "$tail_rc" -eq 1 ] && [ "${XML_SYNC_FAILED}" = "YES" ] \
        && [ "$xml_before" = "$xml_after" ] \
        && [ "$(cat "$RESTART_COUNT_FILE")" -eq 0 ] \
        && [ "$(cat "$PFCTL_COUNT_FILE")" -eq 0 ] \
        && [ -f "$backup_xml_file" ] && [ -f "$PID" ]
) && report_case "25" "Ошибка pfctl.sh не приводит к сохранению повреждённого XML или необоснованному перезапуску" "PASS" "config_untouched_reload_0_pfctl_0_rc=1" || report_case "25" "Ошибка pfctl.sh не приводит к сохранению повреждённого XML или необоснованному перезапуску" "FAIL" "corrupted_or_reloaded"

# --- Stage 0.4.05 TDD scenarios (26-29) ---

# 26: pfctl.sh resets RC_RELOAD_IFACE=NO directly on early error (before checksum block)
(
    d="$TMPDIR_ROOT/c26"; mkdir -p "$d"
    xml_file="$d/config.xml"; backup_xml_file="$d/backup.xml"; LOG="$d/ctx.log"; PID="$d/net.pid"
    : > "$LOG"; echo add > "$PID"
    build_iface_xml "$xml_file" "wan,lan" 0 0
    cp "$xml_file" "$backup_xml_file"
    reset_env
    RC_RELOAD_IFACE="YES"
    BLOCK_PRIVATE_NETWORKS="INVALID_DIRECT"
    BLOCK_BOGON_NETWORKS="YES"
    . "$PFCTL_MOD"
    [ "${XML_SYNC_FAILED}" = "YES" ] && [ "${CONTEXT_ERROR}" = "YES" ] && [ "${RC_RELOAD_IFACE}" = "NO" ]
) && report_case "26" "Сброс RC_RELOAD_IFACE=NO непосредственно в pfctl.sh при ранней ошибке" "PASS" "pfctl_reset_reload_NO" || report_case "26" "Сброс RC_RELOAD_IFACE=NO непосредственно в pfctl.sh при ранней ошибке" "FAIL" "stale_reload_YES_left"

# 27: md5/md5sum failure or non-hex output is caught in _pfctl_iface_hash
(
    d="$TMPDIR_ROOT/c27"; mkdir -p "$d"
    xml_file="$d/config.xml"; backup_xml_file="$d/backup.xml"; LOG="$d/ctx.log"; PID="$d/net.pid"
    : > "$LOG"; echo add > "$PID"
    build_iface_xml "$xml_file" "wan,lan" 1 1
    cp "$xml_file" "$backup_xml_file"
    reset_env; export RESTART_COUNT_FILE="$d/r.cnt"; echo 0 > "$RESTART_COUNT_FILE"
    fake_md5sum_dir="$d/fakemd5sum"; mkdir -p "$fake_md5sum_dir"
    cat > "$fake_md5sum_dir/md5sum" <<'MDEOF'
#!/bin/sh
echo "deadbeefdeadbeefdeadbeefdeadbeef  -"
exit 1
MDEOF
    chmod +x "$fake_md5sum_dir/md5sum"
    (
        PATH="$fake_md5sum_dir:$MOCK_BIN:/bin:/usr/bin"
        run_pipeline
        [ "$tail_rc" -eq 1 ] && [ "${XML_SYNC_FAILED}" = "YES" ] && [ "${CONTEXT_ERROR}" = "YES" ] \
            && [ "${RC_RELOAD_IFACE}" = "NO" ] && [ "$(cat "$RESTART_COUNT_FILE")" -eq 0 ]
    ) || exit 1

    fake_md5_dir="$d/fakemd5"; mkdir -p "$fake_md5_dir"
    cat > "$fake_md5_dir/md5" <<'MDEOF'
#!/bin/sh
echo "CORRUPTED_NOT_HEX"
exit 0
MDEOF
    chmod +x "$fake_md5_dir/md5"
    (
        reset_env; export RESTART_COUNT_FILE="$d/r.cnt"; echo 0 > "$RESTART_COUNT_FILE"
        PATH="$fake_md5_dir:$MOCK_BIN:/bin:/usr/bin"
        run_pipeline
        [ "$tail_rc" -eq 1 ] && [ "${XML_SYNC_FAILED}" = "YES" ] && [ "${CONTEXT_ERROR}" = "YES" ] \
            && [ "${RC_RELOAD_IFACE}" = "NO" ] && [ "$(cat "$RESTART_COUNT_FILE")" -eq 0 ]
    )
) && report_case "27" "Перехват ошибки md5/md5sum и невалидного дайджеста" "PASS" "md5_failure_caught_rc=1" || report_case "27" "Перехват ошибки md5/md5sum и невалидного дайджеста" "FAIL" "md5_error_masked"

# 28: sync-conf.sh rejects empty/missing backup_xml_file safely
(
    d="$TMPDIR_ROOT/c28"; mkdir -p "$d"
    xml_file="$d/config.xml"; backup_xml_file="$d/backup.xml"; LOG="$d/ctx.log"; PID="$d/net.pid"
    : > "$LOG"; echo add > "$PID"
    build_iface_xml "$xml_file" "wan,lan" 1 1
    : > "$backup_xml_file"
    xml_before=$(cat "$xml_file")
    reset_env; export RESTART_COUNT_FILE="$d/r.cnt"; echo 0 > "$RESTART_COUNT_FILE"
    RC_RELOAD_IFACE="YES"
    . "$SYNC_CONF"
    . "$RELOAD_IFACE"
    tail_rc=0
    ( . "$TAIL_BLOCK" ) || tail_rc=$?
    [ "$tail_rc" -eq 1 ] && [ "${XML_SYNC_FAILED}" = "YES" ] && [ "${CONTEXT_ERROR}" = "YES" ] \
        && [ "${RC_RELOAD_IFACE}" = "NO" ] && [ "$(cat "$RESTART_COUNT_FILE")" -eq 0 ] \
        && [ "$xml_before" = "$(cat "$xml_file")" ] && grep -q "ERROR: missing or empty XML file" "$LOG"
) && report_case "28" "Защита sync-conf.sh при пустом или отсутствующем backup_xml_file" "PASS" "empty_backup_rejected_rc=1" || report_case "28" "Защита sync-conf.sh при пустом или отсутствующем backup_xml_file" "FAIL" "empty_backup_not_flagged"

# 29: End-to-end partial failure (XML_SYNC_FAILED=YES) -> recovery with retained net.pid -> idempotent rerun
(
    d="$TMPDIR_ROOT/c29"; mkdir -p "$d"
    xml_file="$d/config.xml"; backup_xml_file="$d/backup.xml"; LOG="$d/ctx.log"; PID="$d/net.pid"
    : > "$LOG"; echo add > "$PID"
    build_iface_xml "$xml_file" "wan,lan" 0 0
    cp "$xml_file" "$backup_xml_file"
    sed 's|<ipaddr>10.0.1.1</ipaddr>|<ipaddr>10.99.0.1</ipaddr>|' "$backup_xml_file" > "$backup_xml_file.tmp" && mv "$backup_xml_file.tmp" "$backup_xml_file"

    # Step A: Partial failure (xml ed fails on backup_xml_file)
    reset_env; export RESTART_COUNT_FILE="$d/r.cnt"; echo 0 > "$RESTART_COUNT_FILE"
    export MOCK_FAIL_XML_ED_FILE="$backup_xml_file"
    BLOCK_PRIVATE_NETWORKS="YES"; BLOCK_BOGON_NETWORKS="YES"
    run_pipeline
    rc_a=$tail_rc
    restarts_a=$(cat "$RESTART_COUNT_FILE")
    [ "$rc_a" -eq 1 ] && [ "${XML_SYNC_FAILED}" = "YES" ] && [ "$restarts_a" -eq 0 ] \
        && [ -f "$PID" ] && ! grep -q '10.99.0.1' "$xml_file" || exit 1

    # Step B: Recovery run with retained net.pid
    reset_env; export RESTART_COUNT_FILE="$d/r.cnt"
    : > "$LOG"
    backup_xml_file="$d/backup_b.xml"
    cp "$xml_file" "$backup_xml_file"
    sed 's|<ipaddr>10.0.1.1</ipaddr>|<ipaddr>10.99.0.1</ipaddr>|' "$backup_xml_file" > "$backup_xml_file.tmp" && mv "$backup_xml_file.tmp" "$backup_xml_file"
    BLOCK_PRIVATE_NETWORKS="YES"; BLOCK_BOGON_NETWORKS="YES"
    . "$PFCTL_MOD"
    . "$SYNC_CONF"
    . "$RELOAD_IFACE"
    rc_b=0
    ( . "$TAIL_BLOCK" ) || rc_b=$?
    restarts_b=$(cat "$RESTART_COUNT_FILE")
    [ "$rc_b" -eq 0 ] && [ "$restarts_b" -eq 1 ] && [ ! -f "$PID" ] \
        && grep -q '10.99.0.1' "$xml_file" \
        && [ "$(xml_count "//interfaces/wan/blockpriv" "$xml_file")" -eq 1 ] \
        && [ "$(xml_count "//interfaces/wan/blockbogons" "$xml_file")" -eq 1 ] || exit 1

    # Step C: Re-run identical context (must not reload interfaces again)
    reset_env; export RESTART_COUNT_FILE="$d/r.cnt"
    : > "$LOG"
    backup_xml_file="$d/backup_c.xml"
    cp "$xml_file" "$backup_xml_file"
    BLOCK_PRIVATE_NETWORKS="YES"; BLOCK_BOGON_NETWORKS="YES"
    . "$PFCTL_MOD"
    . "$SYNC_CONF"
    . "$RELOAD_IFACE"
    rc_c=0
    ( . "$TAIL_BLOCK" ) || rc_c=$?
    restarts_c=$(cat "$RESTART_COUNT_FILE")
    [ "$rc_c" -eq 0 ] && [ "$hash1" = "$hash2" ] && [ "${RC_RELOAD_IFACE}" = "NO" ] \
        && [ "$restarts_c" -eq 1 ] && [ ! -f "$backup_xml_file" ]
) && report_case "29" "Сквозной сценарий: частичный отказ -> восстановление по net.pid -> идемпотентный повтор" "PASS" "partial_fail_recover_idempotent" || report_case "29" "Сквозной сценарий: частичный отказ -> восстановление по net.pid -> идемпотентный повтор" "FAIL" "e2e_recovery_failed"

# 30: O2 TDD — simultaneous blockpriv dedup + blockbogons delete, mixed UNCHANGED/CHANGED logs, and post-verify on no-op
(
    # (a) Simultaneous dedup of blockpriv (2->1) and delete of blockbogons (2->0) with separate logs
    d="$TMPDIR_ROOT/c30a"; mkdir -p "$d"
    xml_file="$d/config.xml"; backup_xml_file="$d/backup.xml"; LOG="$d/ctx.log"; PID="$d/net.pid"
    : > "$LOG"; echo add > "$PID"
    build_iface_xml "$xml_file" "wan,lan" 2 2
    cp "$xml_file" "$backup_xml_file"
    reset_env; export RESTART_COUNT_FILE="$d/r.cnt"; echo 0 > "$RESTART_COUNT_FILE"
    BLOCK_PRIVATE_NETWORKS="YES"; BLOCK_BOGON_NETWORKS="NO"
    run_pipeline
    [ "$tail_rc" -eq 0 ] \
        && [ "$(xml_count "//interfaces/wan/blockpriv" "$xml_file")" -eq 1 ] \
        && [ "$(xml_count "//interfaces/wan/blockbogons" "$xml_file")" -eq 0 ] \
        && [ "${RC_RELOAD_IFACE}" = "YES" ] && [ "$(cat "$RESTART_COUNT_FILE")" -eq 1 ] \
        && grep -q '\[pfctl\.sh\] \[RES:CHANGED\] \[RC:0\] BLOCK_PRIVATE_NETWORKS (YES) applied to wan (count=1)' "$LOG" \
        && grep -q '\[pfctl\.sh\] \[RES:CHANGED\] \[RC:0\] No BLOCK_BOGON_NETWORKS (NO), removed <blockbogons/> from wan' "$LOG" || exit 1

    # (b) Mixed UNCHANGED (blockpriv=1, YES) + CHANGED (blockbogons=1 -> 0, NO) keeps both separate logs
    d="$TMPDIR_ROOT/c30b"; mkdir -p "$d"
    xml_file="$d/config.xml"; backup_xml_file="$d/backup.xml"; LOG="$d/ctx.log"; PID="$d/net.pid"
    : > "$LOG"; echo add > "$PID"
    build_iface_xml "$xml_file" "wan,lan" 1 1
    cp "$xml_file" "$backup_xml_file"
    reset_env; export RESTART_COUNT_FILE="$d/r.cnt"; echo 0 > "$RESTART_COUNT_FILE"
    BLOCK_PRIVATE_NETWORKS="YES"; BLOCK_BOGON_NETWORKS="NO"
    run_pipeline
    [ "$tail_rc" -eq 0 ] \
        && [ "$(xml_count "//interfaces/wan/blockpriv" "$xml_file")" -eq 1 ] \
        && [ "$(xml_count "//interfaces/wan/blockbogons" "$xml_file")" -eq 0 ] \
        && grep -q '\[pfctl\.sh\] \[RES:UNCHANGED\] \[RC:0\] BLOCK_PRIVATE_NETWORKS (YES) already configured as single <blockpriv/> on wan' "$LOG" \
        && grep -q '\[pfctl\.sh\] \[RES:CHANGED\] \[RC:0\] No BLOCK_BOGON_NETWORKS (NO), removed <blockbogons/> from wan' "$LOG" || exit 1

    # (c) MOCK_NOOP_XML_ED_FILE on second flag delete (blockpriv already matches, blockbogons delete no-ops)
    d="$TMPDIR_ROOT/c30c"; mkdir -p "$d"
    xml_file="$d/config.xml"; backup_xml_file="$d/backup.xml"; LOG="$d/ctx.log"; PID="$d/net.pid"
    : > "$LOG"; echo add > "$PID"
    build_iface_xml "$xml_file" "wan,lan" 1 1
    cp "$xml_file" "$backup_xml_file"
    reset_env; export RESTART_COUNT_FILE="$d/r.cnt"; echo 0 > "$RESTART_COUNT_FILE"
    export MOCK_NOOP_XML_ED_FILE="$backup_xml_file"
    BLOCK_PRIVATE_NETWORKS="YES"; BLOCK_BOGON_NETWORKS="NO"
    run_pipeline
    [ "$tail_rc" -eq 1 ] && [ "${XML_SYNC_FAILED}" = "YES" ] && [ "${CONTEXT_ERROR}" = "YES" ] \
        && [ "${RC_RELOAD_IFACE}" = "NO" ] && [ "$(cat "$RESTART_COUNT_FILE")" -eq 0 ] \
        && [ "$(xml_count "//interfaces/wan/blockbogons" "$xml_file")" -eq 1 ] \
        && grep -q 'post-delete verification failed for <blockbogons/>' "$LOG" || exit 1

    # (d) MOCK_NOOP_XML_ED_FILE when both flags require edits (2,2 -> YES,NO)
    d="$TMPDIR_ROOT/c30d"; mkdir -p "$d"
    xml_file="$d/config.xml"; backup_xml_file="$d/backup.xml"; LOG="$d/ctx.log"; PID="$d/net.pid"
    : > "$LOG"; echo add > "$PID"
    build_iface_xml "$xml_file" "wan,lan" 2 2
    cp "$xml_file" "$backup_xml_file"
    reset_env; export RESTART_COUNT_FILE="$d/r.cnt"; echo 0 > "$RESTART_COUNT_FILE"
    export MOCK_NOOP_XML_ED_FILE="$backup_xml_file"
    BLOCK_PRIVATE_NETWORKS="YES"; BLOCK_BOGON_NETWORKS="NO"
    run_pipeline
    [ "$tail_rc" -eq 1 ] && [ "${XML_SYNC_FAILED}" = "YES" ] && [ "${CONTEXT_ERROR}" = "YES" ] \
        && [ "${RC_RELOAD_IFACE}" = "NO" ] && [ "$(cat "$RESTART_COUNT_FILE")" -eq 0 ] \
        && grep -q 'post-write verification failed for <blockpriv/>' "$LOG"
) && report_case "30" "O2: одновременная дедупликация blockpriv и удаление blockbogons, раздельные логи и post-verify при no-op" "PASS" "dedup_del_logs_and_noop_ok" || report_case "30" "O2: одновременная дедупликация blockpriv и удаление blockbogons, раздельные логи и post-verify при no-op" "FAIL" "batch_flag_contract_failed"

# 31: O2: the batched post-write verification checks all three counts, not only the edited flags
(
    # (a) blockbogons is deleted (CHANGED); the edit also loses blockpriv, which must stay at 1 (UNCHANGED flag)
    d="$TMPDIR_ROOT/c31a"; mkdir -p "$d"
    xml_file="$d/config.xml"; backup_xml_file="$d/backup.xml"; LOG="$d/ctx.log"; PID="$d/net.pid"
    : > "$LOG"; echo add > "$PID"
    build_iface_xml "$xml_file" "wan,lan" 1 1
    cp "$xml_file" "$backup_xml_file"
    reset_env; export RESTART_COUNT_FILE="$d/r.cnt"; echo 0 > "$RESTART_COUNT_FILE"
    export MOCK_ED_DROP_FLAG="blockpriv"
    BLOCK_PRIVATE_NETWORKS="YES"; BLOCK_BOGON_NETWORKS="NO"
    run_pipeline
    [ "$tail_rc" -eq 1 ] && [ "${XML_SYNC_FAILED}" = "YES" ] && [ "${CONTEXT_ERROR}" = "YES" ] \
        && [ "${RC_RELOAD_IFACE}" = "NO" ] && [ "$(cat "$RESTART_COUNT_FILE")" -eq 0 ] \
        && [ "$(xml_count "//interfaces/wan/blockpriv" "$xml_file")" -eq 1 ] \
        && grep -q 'post-write verification failed for <blockpriv/> on wan (count=0)' "$LOG" || exit 1

    # (b) the edit leaves two wan interfaces: the target interface must stay unique
    d="$TMPDIR_ROOT/c31b"; mkdir -p "$d"
    xml_file="$d/config.xml"; backup_xml_file="$d/backup.xml"; LOG="$d/ctx.log"; PID="$d/net.pid"
    : > "$LOG"; echo add > "$PID"
    build_iface_xml "$xml_file" "wan,lan" 1 1
    cp "$xml_file" "$backup_xml_file"
    reset_env; export RESTART_COUNT_FILE="$d/r.cnt"; echo 0 > "$RESTART_COUNT_FILE"
    export MOCK_ED_DUP_WAN="1"
    BLOCK_PRIVATE_NETWORKS="YES"; BLOCK_BOGON_NETWORKS="NO"
    run_pipeline
    [ "$tail_rc" -eq 1 ] && [ "${XML_SYNC_FAILED}" = "YES" ] && [ "${CONTEXT_ERROR}" = "YES" ] \
        && [ "${RC_RELOAD_IFACE}" = "NO" ] && [ "$(cat "$RESTART_COUNT_FILE")" -eq 0 ] \
        && grep -q 'post-write verification failed for target interface wan (count=2)' "$LOG"
) && report_case "31" "O2: post-verify проверяет все три счётчика: неизменяемый флаг и уникальность wan" "PASS" "post_verify_all_counts" || report_case "31" "O2: post-verify проверяет все три счётчика: неизменяемый флаг и уникальность wan" "FAIL" "post_verify_incomplete"

# 32: O2: a multi-line count output ("1 0 1" plus a stray line) is rejected, not read as its first line
(
    d="$TMPDIR_ROOT/c32"; mkdir -p "$d"
    xml_file="$d/config.xml"; backup_xml_file="$d/backup.xml"; LOG="$d/ctx.log"; PID="$d/net.pid"
    : > "$LOG"; echo add > "$PID"
    build_iface_xml "$xml_file" "wan,lan" 0 1
    cp "$xml_file" "$backup_xml_file"
    reset_env; export RESTART_COUNT_FILE="$d/r.cnt"; echo 0 > "$RESTART_COUNT_FILE"
    export MOCK_XML_SEL_EXTRA_LINE_FILE="$backup_xml_file"
    BLOCK_PRIVATE_NETWORKS="YES"; BLOCK_BOGON_NETWORKS="YES"
    run_pipeline
    [ "$tail_rc" -eq 1 ] && [ "${XML_SYNC_FAILED}" = "YES" ] && [ "${CONTEXT_ERROR}" = "YES" ] \
        && [ "${RC_RELOAD_IFACE}" = "NO" ] && [ "$(cat "$RESTART_COUNT_FILE")" -eq 0 ] \
        && [ "$(xml_count "//interfaces/wan/blockpriv" "$backup_xml_file")" -eq 0 ] \
        && grep -q 'failed to verify target interface wan' "$LOG"
) && report_case "32" "O2: многострочный вывод счётчиков отвергается, а не читается по первой строке" "PASS" "multiline_counts_rejected" || report_case "32" "O2: многострочный вывод счётчиков отвергается, а не читается по первой строке" "FAIL" "multiline_counts_accepted"

echo "SUMMARY: PASS=$PASS_COUNT FAIL=$FAIL_COUNT SKIP=$SKIP_COUNT"
[ "$FAIL_COUNT" -eq 0 ]
