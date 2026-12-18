#!/bin/sh
set -eu

SCRIPT_DIR=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
REPO_DIR=$(CDPATH='' cd -- "$SCRIPT_DIR/.." && pwd)
PFCTX_MODULES_DIR="$REPO_DIR/etc/context.d/modules"

# Resolve parallel suite worker count: PFCTX_TEST_JOBS overrides; otherwise half
# of online CPUs (minimum 1). PFCTX_TEST_NCPU overrides CPU count for tests only.
pfctx_resolve_test_jobs() {
    if [ -n "${PFCTX_TEST_JOBS:-}" ]; then
        _j="$PFCTX_TEST_JOBS"
    else
        _ncpu="${PFCTX_TEST_NCPU:-$(getconf _NPROCESSORS_ONLN 2>/dev/null || getconf NPROCESSORS_ONLN 2>/dev/null || sysctl -n hw.ncpu 2>/dev/null || echo 1)}"
        case "$_ncpu" in ''|*[!0-9]*) _ncpu=1 ;; *[1-9]*) ;; *) _ncpu=1 ;; esac
        while [ "${#_ncpu}" -gt 1 ]; do
            case "$_ncpu" in 0*) _ncpu="${_ncpu#0}" ;; *) break ;; esac
        done
        if [ "${#_ncpu}" -gt 4 ]; then _ncpu=1998; fi
        _j=$(( _ncpu / 2 ))
        [ "$_j" -ge 1 ] || _j=1
    fi
    case "$_j" in ''|*[!0-9]*) _j=1 ;; *[1-9]*) ;; *) _j=1 ;; esac
    while [ "${#_j}" -gt 1 ]; do
        case "$_j" in 0*) _j="${_j#0}" ;; *) break ;; esac
    done
    if [ "${#_j}" -gt 3 ]; then _j=999; fi
    printf '%s\n' "$_j"
}

if [ "${1:-}" = "--print-jobs" ]; then
    pfctx_resolve_test_jobs
    exit 0
fi

# Worker mode (internal): run one suite in its own isolated environment.
# Usage: run.sh --one <run-root> <suite>; writes <run-root>/<suite>.out and .rc.
# Tests must never touch a real pfSense /tmp/config.lock, /tmp/config.cache, or
# /var/run/pfcontext.lock. Every suite gets its own 0700 directory for locks,
# cache and events, so suites can run in parallel without sharing any state.
if [ "${1:-}" = "--one" ]; then
    run_root=$2
    suite=$3
    suite_name=$(basename "$suite")
    PFCTX_TEST_TMPDIR="$run_root/$suite_name.d"
    (umask 077 && mkdir "$PFCTX_TEST_TMPDIR")
    chmod 700 "$PFCTX_TEST_TMPDIR"
    PFCTX_CONFIG_LOCK="$PFCTX_TEST_TMPDIR/config.lock"
    PFCTX_CONFIG_CACHE="$PFCTX_TEST_TMPDIR/config.cache"
    PFCTX_RUN_LOCK="$PFCTX_TEST_TMPDIR/pfcontext.lock"
    PFCTX_EVENT_DIR="$PFCTX_TEST_TMPDIR/events"
    PFCTX_BOOT_LOCK="$PFCTX_TEST_TMPDIR/pfcontext.boot.lock"
    PFCTX_BOOT_STATE="$PFCTX_TEST_TMPDIR/pfcontext.boot.state"
    PFCTX_FIRSTBOOT_FLAG="$PFCTX_TEST_TMPDIR/firstboot"
    PFCTX_LOGLEVEL_FILE="$PFCTX_TEST_TMPDIR/loglevel"
    PFCTX_PKG_BUSY_FILE="$PFCTX_TEST_TMPDIR/pfcontext.pkg.busy"
    PFCTX_RESIZE_LOCK="$PFCTX_TEST_TMPDIR/pfcontext.resize.lock"
    PFCTX_VAR_ETC_DIR="$PFCTX_TEST_TMPDIR/var_etc"
    PFCTX_DNS_PENDING_FILE="$PFCTX_TEST_TMPDIR/pfcontext.dns.pending"
    PFCTX_DEVD_RELOAD_FILE="$PFCTX_TEST_TMPDIR/pfcontext.devd.reload"
    PFCTX_DHCP_PENDING="$PFCTX_TEST_TMPDIR/dhcp.cleanup.pending"
    PFCTX_CERT_STATE="$PFCTX_TEST_TMPDIR/webgui.cert.installed"
    PFCTX_SSHKEY_STATE="$PFCTX_TEST_TMPDIR/sshkeys.installed"
    PFCTX_CERT_HOLD="$PFCTX_TEST_TMPDIR/pfcontext.cert.hold"
    # Suites create their scratch directories with mktemp; keeping them under the
    # run root means an interrupted run still removes them.
    TMPDIR="$PFCTX_TEST_TMPDIR"
    # ContextOnly derives its apply marker from each case's isolated run lock.
    # Do not leak a caller's marker path or share one marker across test cases.
    unset PFCTX_APPLY_PENDING_FILE
    mkdir -p "$PFCTX_EVENT_DIR" "$PFCTX_VAR_ETC_DIR"
    export PFCTX_TEST_TMPDIR PFCTX_CONFIG_LOCK PFCTX_CONFIG_CACHE PFCTX_RUN_LOCK PFCTX_EVENT_DIR PFCTX_BOOT_LOCK PFCTX_BOOT_STATE PFCTX_FIRSTBOOT_FLAG PFCTX_LOGLEVEL_FILE PFCTX_PKG_BUSY_FILE PFCTX_RESIZE_LOCK PFCTX_VAR_ETC_DIR PFCTX_DNS_PENDING_FILE PFCTX_DEVD_RELOAD_FILE PFCTX_DHCP_PENDING PFCTX_CERT_STATE PFCTX_SSHKEY_STATE PFCTX_CERT_HOLD TMPDIR PFCTX_MODULES_DIR
    suite_rc=0
    sh "$suite" > "$run_root/$suite_name.out" 2>&1 || suite_rc=$?
    printf '%s\n' "$suite_rc" > "$run_root/$suite_name.rc.tmp"
    mv "$run_root/$suite_name.rc.tmp" "$run_root/$suite_name.rc"
    exit 0
fi

TOTAL_PASS=0
TOTAL_FAIL=0
TOTAL_SKIP=0
SUITE_FAIL=0

echo "=== pfcontext test runner ==="
echo "Root: $REPO_DIR"

PFCTX_RUN_ROOT=$(umask 077 && mktemp -d "${TMPDIR:-/tmp}/pfctx_test_env.XXXXXX")
chmod 700 "$PFCTX_RUN_ROOT"
XARGS_PID=""
# Stop a process and everything below it (suites, cases, mock daemons).
kill_tree() {
    for _kt_c in $(pgrep -P "$1" 2>/dev/null || true); do kill_tree "$_kt_c"; done
    kill -TERM "$1" 2>/dev/null || true
}
cleanup() {
    if [ -n "$XARGS_PID" ]; then
        kill_tree "$XARGS_PID"
        wait "$XARGS_PID" 2>/dev/null || true
    fi
    rm -rf "$PFCTX_RUN_ROOT"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

# ChangePassTool is a pfSsh.php playback fragment without an opening tag. PHP
# otherwise treats it as plain text and falsely reports a successful lint.
php_bin="${PHP_BINARY:-php}"
if ! command -v "$php_bin" >/dev/null 2>&1; then
    echo "ERROR: required PHP CLI not found: $php_bin" >&2
    exit 1
fi
{ printf '%s\n' '<?php'; cat "$REPO_DIR/etc/phpshellsessions/ChangePassTool"; } > "$PFCTX_RUN_ROOT/ChangePassTool.php"
if ! "$php_bin" -l "$PFCTX_RUN_ROOT/ChangePassTool.php"; then
    echo "ERROR: required PHP lint failed" >&2
    exit 1
fi

for playback in "$REPO_DIR"/etc/phpshellsessions/pfctx*; do
    [ -e "$playback" ] || continue
    { printf '%s\n' '<?php'; cat "$playback"; } > "$PFCTX_RUN_ROOT/playback.php"
    if ! "$php_bin" -l "$PFCTX_RUN_ROOT/playback.php"; then
        echo "ERROR: required PHP lint failed for $playback" >&2
        exit 1
    fi
done

# The mock cron/devd cases signal their daemons with SIGHUP. A runner started
# with SIGHUP ignored (nohup, some CI wrappers) passes that to every child and
# makes those cases fail, so say so up front.
if [ "$(sh -c 'kill -HUP $$ && echo ignored' 2>/dev/null || true)" = "ignored" ]; then
    echo "WARNING: SIGHUP is ignored (started under nohup?); the devd/cron reload cases in test_packaging.sh will fail. Run without nohup." >&2
fi

found_suite=0
for suite in "$SCRIPT_DIR"/test_*.sh; do
    [ -e "$suite" ] && found_suite=1
done

if [ "$found_suite" -eq 0 ]; then
    echo "SKIP: no test suites found in $SCRIPT_DIR"
    [ "${FAIL_ON_SKIP:-0}" != "1" ] || exit 1
    exit 0
fi

# Run the suites in parallel, largest file first so the slow ones start early.
# Default is half of online CPUs (minimum 1); PFCTX_TEST_JOBS overrides (1 = sequential).
jobs=$(pfctx_resolve_test_jobs)
# Keep paths intact even when they contain newlines or shell metacharacters.
# shellcheck disable=SC2016 # The worker shell expands its own positional arguments.
for suite in "$SCRIPT_DIR"/test_*.sh; do
    size=$(wc -c 2>/dev/null < "$suite") || size=0
    printf '%s:%s\0' "$size" "$suite"
done | LC_ALL=C sort -z -nr \
    | xargs -0 -n 1 -P "$jobs" sh -c 'exec sh "$1" --one "$2" "${3#*:}"' sh "$0" "$PFCTX_RUN_ROOT" &
XARGS_PID=$!
wait "$XARGS_PID" || true
XARGS_PID=""

# Report in a fixed order. A suite that left no result (killed worker) fails.
for suite in "$SCRIPT_DIR"/test_*.sh; do
    suite_name=$(basename "$suite")
    echo ""
    echo "--- Running $suite_name ---"

    tmp_out="$PFCTX_RUN_ROOT/$suite_name.out"
    suite_rc=1
    if [ -f "$PFCTX_RUN_ROOT/$suite_name.rc" ]; then
        suite_rc=$(cat "$PFCTX_RUN_ROOT/$suite_name.rc")
        case "$suite_rc" in ''|*[!0-9]*) suite_rc=1 ;; esac
    else
        echo "ERROR: suite produced no result: $suite_name" >&2
    fi
    [ -f "$tmp_out" ] || : > "$tmp_out"
    cat "$tmp_out"

    p_cnt=$(grep -cE '^[0-9]+[[:space:]]+.*[[:space:]]PASS([[:space:]]|$)' "$tmp_out" || true)
    f_cnt=$(grep -cE '^[0-9]+[[:space:]]+.*[[:space:]]FAIL([[:space:]]|$)' "$tmp_out" || true)
    s_cnt=$(grep -cE '^[0-9]+[[:space:]]+.*[[:space:]]SKIP([[:space:]]|$)' "$tmp_out" || true)
    rm -f "$tmp_out"

    TOTAL_PASS=$((TOTAL_PASS + p_cnt))
    TOTAL_FAIL=$((TOTAL_FAIL + f_cnt))
    TOTAL_SKIP=$((TOTAL_SKIP + s_cnt))

    if [ "$suite_rc" -ne 0 ] || [ "$f_cnt" -gt 0 ]; then
        SUITE_FAIL=1
    fi
done

echo ""
echo "=== TOTAL SUMMARY: PASS=$TOTAL_PASS FAIL=$TOTAL_FAIL SKIP=$TOTAL_SKIP ==="
[ "$SUITE_FAIL" -eq 0 ] && [ "$TOTAL_FAIL" -eq 0 ] \
    && { [ "${FAIL_ON_SKIP:-0}" != "1" ] || [ "$TOTAL_SKIP" -eq 0 ]; }
