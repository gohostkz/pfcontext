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
if [ -z "$REAL_XMLSTARLET" ]; then
    report_case "0" "Проверка зависимостей (real xmlstarlet)" "SKIP" "xmlstarlet binary not found"
    echo "SUMMARY: PASS=$PASS_COUNT FAIL=$FAIL_COUNT SKIP=$SKIP_COUNT"
    exit 0
fi

TMPDIR_ROOT=$(mktemp -d "${TMPDIR:-/tmp}/pfctx_pfctl.XXXXXX")
trap 'rm -rf "$TMPDIR_ROOT"' EXIT
export PFCTX_LOGLEVEL_FILE="$TMPDIR_ROOT/loglevel"
export PFCTX_LOG="$TMPDIR_ROOT/ctx.log"
export PFCTX_RESOLV_CONF="$TMPDIR_ROOT/resolv.conf"
export PFCTX_PF_PID_FILE="$TMPDIR_ROOT/pfctlcontext.pid"
export PFCTX_CONFIG_XML="$TMPDIR_ROOT/config.xml"
export PFCTX_BACKUP_DIR="$TMPDIR_ROOT/backup"
export PFCTX_CONTEXT_BIN="$TMPDIR_ROOT/ContextOnly"
export PFCTX_RESIZE_BIN="$TMPDIR_ROOT/ResizeZfs"
export PFCTX_FIRSTBOOT_FLAG="$TMPDIR_ROOT/firstboot"

MOCK_BIN="$TMPDIR_ROOT/bin"
HASH_BIN="$TMPDIR_ROOT/hashbin"
mkdir -p "$MOCK_BIN" "$HASH_BIN" "$TMPDIR_ROOT/backup"

# xml (xmlstarlet) wrapper: runs the real xmlstarlet (REAL_XMLSTARLET_BIN) with fault injection;
# MOCK_REAL_XML=1 disables the faults. The target file is the last argument.
#   sel: MOCK_FAIL_XML_SEL_FILE fails; MOCK_FAIL_XML_COUNT_FILE prints 99 and fails a count() query;
#        MOCK_FAIL_XML_HASH_SEL_FILE fails `-c //interfaces`; MOCK_XML_SEL_EXTRA_LINE_FILE adds a line BOGUS.
#   fo:  MOCK_FAIL_XML_FO=1 fails.
#   ed:  MOCK_FAIL_XML_ED_FILE fails; MOCK_NOOP_XML_ED_FILE succeeds without a change. After a successful
#        edit MOCK_ED_DROP_FLAG=<tag> removes that element from every interface and MOCK_ED_DUP_WAN=1
#        appends a full copy of the first wan without its direct flag elements (dup_wan.xsl; only the count of
#        wan itself changes).
cat > "$MOCK_BIN/xml" <<'EOF'
#!/bin/sh
real="${REAL_XMLSTARLET_BIN:?REAL_XMLSTARLET_BIN not set}"
if [ "${MOCK_REAL_XML:-}" = "1" ] || [ "$#" -eq 0 ]; then
    exec "$real" "$@"
fi
for _xt in "$@"; do :; done
_has_v=0; _has_count=0; _has_c=0; _has_ifaces=0
for _xa in "$@"; do
    case "$_xa" in
        -v) _has_v=1 ;;
        -c) _has_c=1 ;;
        count\(*) _has_count=1 ;;
        //interfaces) _has_ifaces=1 ;;
    esac
done
case "$1" in
    sel)
        if [ -n "${MOCK_FAIL_XML_SEL_FILE:-}" ] && [ "$_xt" = "$MOCK_FAIL_XML_SEL_FILE" ]; then
            echo "Simulated xml sel failure" >&2; exit 1
        fi
        if [ "$_has_v$_has_count" = "11" ] && [ -n "${MOCK_FAIL_XML_COUNT_FILE:-}" ] \
            && [ "$_xt" = "$MOCK_FAIL_XML_COUNT_FILE" ]; then
            echo 99; echo "Simulated xml count failure" >&2; exit 1
        fi
        if [ "$_has_c$_has_ifaces" = "11" ] && [ -n "${MOCK_FAIL_XML_HASH_SEL_FILE:-}" ] \
            && [ "$_xt" = "$MOCK_FAIL_XML_HASH_SEL_FILE" ]; then
            echo "Simulated xml sel //interfaces failure" >&2; exit 1
        fi
        if [ -n "${MOCK_XML_SEL_EXTRA_LINE_FILE:-}" ] && [ "$_xt" = "$MOCK_XML_SEL_EXTRA_LINE_FILE" ]; then
            _xo=$("$real" "$@"); _xrc=$?
            printf '%s\nBOGUS\n' "$_xo"
            exit "$_xrc"
        fi
        ;;
    fo)
        if [ "${MOCK_FAIL_XML_FO:-0}" = "1" ]; then
            echo "Simulated xml fo failure" >&2; exit 1
        fi
        ;;
    ed)
        if [ -n "${MOCK_FAIL_XML_ED_FILE:-}" ] && [ "$_xt" = "$MOCK_FAIL_XML_ED_FILE" ]; then
            echo "Simulated xml ed failure" >&2; exit 1
        fi
        if [ -n "${MOCK_NOOP_XML_ED_FILE:-}" ] && [ "$_xt" = "$MOCK_NOOP_XML_ED_FILE" ]; then exit 0; fi
        "$real" "$@" || exit $?
        if [ -n "${MOCK_ED_DROP_FLAG:-}" ]; then
            "$real" ed -L -d "/*/interfaces/*/$MOCK_ED_DROP_FLAG" "$_xt" || exit 1
        fi
        if [ "${MOCK_ED_DUP_WAN:-}" = "1" ] && [ "$("$real" sel -t -v 'count(/*/interfaces/wan)' "$_xt")" != "0" ]; then
            # A full copy of the first wan (attributes and nested elements kept) without its direct
            # blockpriv/blockbogons children, appended to interfaces; the file is rewritten in place.
            _xd="$_xt.dupwan.$$"
            "$real" tr "${0%/*}/dup_wan.xsl" "$_xt" > "$_xd" && cat "$_xd" > "$_xt" || { rm -f "$_xd"; exit 1; }
            rm -f "$_xd"
        fi
        exit 0
        ;;
esac
exec "$real" "$@"
EOF
chmod +x "$MOCK_BIN/xml"

# Used by the xml mock for MOCK_ED_DUP_WAN=1.
cat > "$MOCK_BIN/dup_wan.xsl" <<'EOF'
<?xml version="1.0"?>
<xsl:stylesheet version="1.0" xmlns:xsl="http://www.w3.org/1999/XSL/Transform">
  <xsl:template match="@*|node()">
    <xsl:copy><xsl:apply-templates select="@*|node()"/></xsl:copy>
  </xsl:template>
  <xsl:template match="/*/interfaces">
    <xsl:copy>
      <xsl:apply-templates select="@*|node()"/>
      <xsl:apply-templates select="wan[1]" mode="dup"/>
    </xsl:copy>
  </xsl:template>
  <xsl:template match="wan" mode="dup">
    <xsl:copy>
      <xsl:apply-templates select="@*|node()[not(self::blockpriv or self::blockbogons)]"/>
    </xsl:copy>
  </xsl:template>
</xsl:stylesheet>
EOF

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

cat > "$MOCK_BIN/rc.reload_all" <<'EOF'
#!/bin/sh
[ -n "${RELOAD_ALL_LOG:-}" ] && printf '%s\n' "rc.reload_all $*" >> "$RELOAD_ALL_LOG"
exit 0
EOF
chmod +x "$MOCK_BIN/rc.reload_all"
t_lock_tool_install "$MOCK_BIN" || exit 1
t_hash_tools_install "$HASH_BIN" || exit 1

export REAL_XMLSTARLET_BIN="$REAL_XMLSTARLET"
export PATH="$MOCK_BIN:$HASH_BIN:$T_SYS_PATH"

RELOAD_IFACE_SANDBOX="$TMPDIR_ROOT/reload-iface.sh"
sed -e "s|/etc/rc.reload_all|$MOCK_BIN/rc.reload_all|g" \
    -e "s|/etc/resolv.conf|$TMPDIR_ROOT/resolv.conf|g" \
    -e "s|/var/run/pfctlcontext.pid|$TMPDIR_ROOT/pfctlcontext.pid|g" \
    -e "s|/var/log/context.log|$TMPDIR_ROOT/ctx.log|g" \
    "$RELOAD_IFACE" > "$RELOAD_IFACE_SANDBOX"
RELOAD_IFACE="$RELOAD_IFACE_SANDBOX"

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

# One interface node of config.xml as one line without the whitespace between elements, so a re-indented
# but otherwise equal node compares equal. Every caller dumps a node that exists: a missing node or a dump
# that does not start with that element prints a value unique to this call, so a before/after comparison
# can never pass on two empty or broken dumps.
node_xml_dump() {
    _nxd=$({ MOCK_REAL_XML=1 "$MOCK_BIN/xml" sel -t -c "/*/interfaces/$2" "$1" 2>/dev/null || true; } \
        | tr -d '\n' | sed 's/>[[:space:]]*</></g')
    case "$_nxd" in
        "<$2>"*"</$2>" | "<$2/>") printf '%s\n' "$_nxd" ;;
        *) printf 'node_xml_dump_failed %s %s\n' "$2" "$(od -An -N8 -tx1 /dev/urandom | tr -d ' \n')" ;;
    esac
}

# Build config.xml from the fixture with only the listed interfaces (descr, if vtnetN, ipaddr, subnet);
# wan also gets <wan_priv> blockpriv and <wan_bogon> blockbogons elements.
build_iface_xml() {
    _bix_t="$1"
    _bix_spec="$2"
    _bix_priv="$3"
    _bix_bogon="$4"
    set -- -d '/*/interfaces/*'
    _bix_i=0
    _bix_ifs=$IFS; IFS=,
    for _bix_n in $_bix_spec; do
        [ -n "$_bix_n" ] || continue
        _bix_p="/*/interfaces/$_bix_n"
        set -- "$@" -s '/*/interfaces' -t elem -n "$_bix_n" \
            -s "$_bix_p" -t elem -n descr -v "$(printf '%s' "$_bix_n" | tr '[:lower:]' '[:upper:]')" \
            -s "$_bix_p" -t elem -n if -v "vtnet$_bix_i" \
            -s "$_bix_p" -t elem -n ipaddr -v "10.0.$_bix_i.1" \
            -s "$_bix_p" -t elem -n subnet -v 24
        if [ "$_bix_n" = "wan" ]; then
            _bix_k=0; while [ "$_bix_k" -lt "$_bix_priv" ]; do set -- "$@" -s "$_bix_p" -t elem -n blockpriv -v ""; _bix_k=$((_bix_k + 1)); done
            _bix_k=0; while [ "$_bix_k" -lt "$_bix_bogon" ]; do set -- "$@" -s "$_bix_p" -t elem -n blockbogons -v ""; _bix_k=$((_bix_k + 1)); done
        fi
        _bix_i=$((_bix_i + 1))
    done
    IFS=$_bix_ifs
    MOCK_REAL_XML=1 "$MOCK_BIN/xml" ed "$@" "$FIXTURE_XML" > "$_bix_t"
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
    export RELOAD_ALL_LOG=""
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
    export PFCTX_LOG="$LOG" PFCTX_RESOLV_CONF="$d/resolv.conf" PFCTX_PF_PID_FILE="$d/pfctlcontext.pid"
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
        PATH="$fake_md5sum_dir:$MOCK_BIN:$T_SYS_PATH"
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
        PATH="$fake_md5_dir:$MOCK_BIN:$T_SYS_PATH"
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

# 33: Successful RC_RELOAD_ALL=YES reaches reload-iface.sh and invokes the sandbox rc.reload_all mock (never host /etc/rc.reload_all)
(
    d="$TMPDIR_ROOT/c33"; mkdir -p "$d"
    xml_file="$d/config.xml"; backup_xml_file="$d/backup.xml"; LOG="$d/ctx.log"; PID="$d/net.pid"
    : > "$LOG"; echo add > "$PID"
    build_iface_xml "$xml_file" "wan,lan" 1 1
    cp "$xml_file" "$backup_xml_file"
    reset_env; export RESTART_COUNT_FILE="$d/r.cnt" RELOAD_ALL_LOG="$d/reload_all.log"
    : > "$RELOAD_ALL_LOG"; echo 0 > "$RESTART_COUNT_FILE"
    RC_RELOAD_ALL="YES"
    export RC_RELOAD_ALL
    run_pipeline
    [ "$tail_rc" -eq 0 ] \
        && grep -Fxq 'rc.reload_all start' "$RELOAD_ALL_LOG" \
        && [ "$(cat "$RESTART_COUNT_FILE")" -eq 1 ]
) && report_case "33" "Успешный RC_RELOAD_ALL=YES доходит до reload-iface и вызывает мок rc.reload_all" "PASS" "rc_reload_all_mock_called" || report_case "33" "Успешный RC_RELOAD_ALL=YES доходит до reload-iface и вызывает мок rc.reload_all" "FAIL" "rc_reload_all_mock_missed"

echo "SUMMARY: PASS=$PASS_COUNT FAIL=$FAIL_COUNT SKIP=$SKIP_COUNT"
[ "$FAIL_COUNT" -eq 0 ]
