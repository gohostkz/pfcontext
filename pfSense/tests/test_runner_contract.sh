#!/bin/sh
# Isolated tests for the runner's skip policy and mandatory playback PHP lint.
set -u
SCRIPT_DIR=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
. "$SCRIPT_DIR/lib_common.sh"
REPO_DIR=$(CDPATH='' cd -- "$SCRIPT_DIR/.." && pwd)
RUNNER="${PFCTX_RUNNER_SOURCE:-$SCRIPT_DIR/run.sh}"
PHP_REAL=$(first_executable "${PHP_BINARY:-php}" php /opt/pf/php-tools/extracted/usr/bin/php8.3 || true)
PASS_COUNT=0; FAIL_COUNT=0; SKIP_COUNT=0
if [ -z "$PHP_REAL" ]; then
    report_case 0 "runner dependencies" FAIL "PHP required"
    exit 1
fi
T=$(umask 077 && mktemp -d "${TMPDIR:-/tmp}/pfctx_runner_contract.XXXXXX")
trap 'rm -rf "$T"' EXIT
mkdir -p "$T/tests" "$T/etc/phpshellsessions"
cp "$RUNNER" "$T/tests/run.sh"
printf '%s\n' 'echo "ok";' > "$T/etc/phpshellsessions/ChangePassTool"
cat > "$T/tests/test_fake.sh" <<'CASE'
#!/bin/sh
printf '1\tfake\tSKIP\tfixture\n'
CASE
rc=0
PHP_BINARY="$PHP_REAL" FAIL_ON_SKIP=1 sh "$T/tests/run.sh" > "$T/skip.log" 2>&1 || rc=$?
if [ "$rc" -ne 0 ] && grep -q 'SKIP=1' "$T/skip.log"; then
    report_case 1 "FAIL_ON_SKIP rejects a skipped suite" PASS ok
else
    report_case 1 "FAIL_ON_SKIP rejects a skipped suite" FAIL skip_ignored
fi
printf '%s\n' 'function broken( {' > "$T/etc/phpshellsessions/ChangePassTool"
rc=0
PHP_BINARY="$PHP_REAL" sh "$T/tests/run.sh" > "$T/lint.log" 2>&1 || rc=$?
if [ "$rc" -ne 0 ] && grep -q 'lint failed' "$T/lint.log"; then
    report_case 2 "PHP playback lint rejects invalid code" PASS ok
else
    report_case 2 "PHP playback lint rejects invalid code" FAIL php_not_linted
fi
printf '%s\n' 'echo "ok";' > "$T/etc/phpshellsessions/ChangePassTool"
rc=0
PHP_BINARY="$T/missing-php" sh "$T/tests/run.sh" > "$T/php.log" 2>&1 || rc=$?
if [ "$rc" -ne 0 ]; then
    report_case 3 "missing PHP is a failure" PASS ok
else
    report_case 3 "missing PHP is a failure" FAIL php_missing_ignored
fi
echo "SUMMARY: PASS=$PASS_COUNT FAIL=$FAIL_COUNT SKIP=$SKIP_COUNT"
[ "$FAIL_COUNT" -eq 0 ]
