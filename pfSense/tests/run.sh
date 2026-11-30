#!/bin/sh
set -eu

SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
REPO_DIR=$(CDPATH= cd -- "$SCRIPT_DIR/.." && pwd)
TOTAL_PASS=0
TOTAL_FAIL=0
TOTAL_SKIP=0
SUITE_FAIL=0

echo "=== pfcontext test runner ==="
echo "Root: $REPO_DIR"

# Tests must never touch a real pfSense /tmp/config.lock, /tmp/config.cache, or /var/run/pfcontext.lock.
# Use a dedicated 0700 temporary directory for all test locks and cache.
PFCTX_TEST_TMPDIR=$(umask 077 && mktemp -d "${TMPDIR:-/tmp}/pfctx_test_env.XXXXXX")
chmod 700 "$PFCTX_TEST_TMPDIR"
PFCTX_CONFIG_LOCK="$PFCTX_TEST_TMPDIR/config.lock"
PFCTX_CONFIG_CACHE="$PFCTX_TEST_TMPDIR/config.cache"
PFCTX_RUN_LOCK="$PFCTX_TEST_TMPDIR/pfcontext.lock"
PFCTX_EVENT_DIR="$PFCTX_TEST_TMPDIR/events"
PFCTX_BOOT_LOCK="$PFCTX_TEST_TMPDIR/pfcontext.boot.lock"
PFCTX_BOOT_STATE="$PFCTX_TEST_TMPDIR/pfcontext.boot.state"
PFCTX_FIRSTBOOT_FLAG="$PFCTX_TEST_TMPDIR/firstboot"
PFCTX_PKG_BUSY_FILE="$PFCTX_TEST_TMPDIR/pfcontext.pkg.busy"
PFCTX_RESIZE_LOCK="$PFCTX_TEST_TMPDIR/pfcontext.resize.lock"
PFCTX_VAR_ETC_DIR="$PFCTX_TEST_TMPDIR/var_etc"
PFCTX_DNS_PENDING_FILE="$PFCTX_TEST_TMPDIR/pfcontext.dns.pending"
# ContextOnly derives its apply marker from each case's isolated run lock.
# Do not leak a caller's marker path or share one marker across test cases.
unset PFCTX_APPLY_PENDING_FILE
PFCTX_MODULES_DIR="$REPO_DIR/etc/context.d/modules"
mkdir -p "$PFCTX_EVENT_DIR" "$PFCTX_VAR_ETC_DIR"
export PFCTX_TEST_TMPDIR PFCTX_CONFIG_LOCK PFCTX_CONFIG_CACHE PFCTX_RUN_LOCK PFCTX_EVENT_DIR PFCTX_BOOT_LOCK PFCTX_BOOT_STATE PFCTX_FIRSTBOOT_FLAG PFCTX_PKG_BUSY_FILE PFCTX_RESIZE_LOCK PFCTX_VAR_ETC_DIR PFCTX_DNS_PENDING_FILE PFCTX_MODULES_DIR
trap 'rm -rf "$PFCTX_TEST_TMPDIR"' EXIT INT TERM

# ChangePassTool is a pfSsh.php playback fragment without an opening tag. PHP
# otherwise treats it as plain text and falsely reports a successful lint.
php_bin="${PHP_BINARY:-php}"
if ! command -v "$php_bin" >/dev/null 2>&1; then
    echo "ERROR: required PHP CLI not found: $php_bin" >&2
    exit 1
fi
{ printf '%s\n' '<?php'; cat "$REPO_DIR/etc/phpshellsessions/ChangePassTool"; } > "$PFCTX_TEST_TMPDIR/ChangePassTool.php"
if ! "$php_bin" -l "$PFCTX_TEST_TMPDIR/ChangePassTool.php"; then
    echo "ERROR: required PHP lint failed" >&2
    exit 1
fi

for playback in "$REPO_DIR"/etc/phpshellsessions/pfctx*; do
    [ -e "$playback" ] || continue
    { printf '%s\n' '<?php'; cat "$playback"; } > "$PFCTX_TEST_TMPDIR/playback.php"
    if ! "$php_bin" -l "$PFCTX_TEST_TMPDIR/playback.php"; then
        echo "ERROR: required PHP lint failed for $playback" >&2
        exit 1
    fi
done

found_suite=0
for suite in "$SCRIPT_DIR"/test_*.sh; do
    [ -e "$suite" ] || continue
    found_suite=1
    suite_name=$(basename "$suite")
    echo ""
    echo "--- Running $suite_name ---"

    tmp_out="$PFCTX_TEST_TMPDIR/runner_${suite_name}.out"
    suite_rc=0
    sh "$suite" > "$tmp_out" 2>&1 || suite_rc=$?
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

if [ "$found_suite" -eq 0 ]; then
    echo "SKIP: no test suites found in $SCRIPT_DIR"
    [ "${FAIL_ON_SKIP:-0}" != "1" ] || exit 1
    exit 0
fi

echo ""
echo "=== TOTAL SUMMARY: PASS=$TOTAL_PASS FAIL=$TOTAL_FAIL SKIP=$TOTAL_SKIP ==="
[ "$SUITE_FAIL" -eq 0 ] && [ "$TOTAL_FAIL" -eq 0 ] \
    && { [ "${FAIL_ON_SKIP:-0}" != "1" ] || [ "$TOTAL_SKIP" -eq 0 ]; }
