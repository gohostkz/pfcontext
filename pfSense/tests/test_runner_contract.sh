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
# run_case()/skip_case() of lib_common.sh: exit code 0 is PASS; skip_case (77 plus the marker line) is SKIP
# with the reason; a bare 77 without the marker and any other code are FAIL. Same rows in the serial and in
# the parallel mode (PFCTX_CASE_JOBS=3).
cp "$SCRIPT_DIR/lib_common.sh" "$T/tests/lib_common.sh"
cat > "$T/rc_cases.sh" <<'CASE'
#!/bin/sh
set -u
SCRIPT_DIR=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
. "$SCRIPT_DIR/tests/lib_common.sh"
PASS_COUNT=0; FAIL_COUNT=0; SKIP_COUNT=0
TMPDIR_ROOT=$(umask 077 && mktemp -d "${TMPDIR:-/tmp}/pfctx_rc_cases.XXXXXX") || exit 1
trap 'rm -rf "$TMPDIR_ROOT"' EXIT
c_pass() { return 0; }
c_skip() { skip_case "needs root"; return; }
c_bare77() { return 77; }
c_fail() { false; }
run_case 1 "pass" c_pass
run_case 2 "skip" c_skip
run_case 3 "bare77" c_bare77
run_case 4 "fail" c_fail
run_cases_wait
echo "SUMMARY: PASS=$PASS_COUNT FAIL=$FAIL_COUNT SKIP=$SKIP_COUNT"
CASE
for _rcc_pair in 4:1 5:3; do
    _rcc_num=${_rcc_pair%%:*}; _rcc_jobs=${_rcc_pair##*:}
    PFCTX_CASE_JOBS=$_rcc_jobs sh "$T/rc_cases.sh" > "$T/rc_cases.$_rcc_jobs.log" 2>&1 || true
    _rcc_rows=$(grep -E '^[0-9]+	' "$T/rc_cases.$_rcc_jobs.log" | cut -f1,3 | tr '\t\n' '= ')
    if [ "$_rcc_rows" = "1=PASS 2=SKIP 3=FAIL 4=FAIL " ] \
        && grep -q '^2	skip	SKIP	needs root$' "$T/rc_cases.$_rcc_jobs.log" \
        && grep -q 'SUMMARY: PASS=1 FAIL=2 SKIP=1' "$T/rc_cases.$_rcc_jobs.log"; then
        report_case "$_rcc_num" "run_case: pass, skip (77 plus marker), bare 77 and a failing case give a failure (jobs=$_rcc_jobs)" PASS ok
    else
        report_case "$_rcc_num" "run_case: pass, skip (77 plus marker), bare 77 and a failing case give a failure (jobs=$_rcc_jobs)" FAIL "rows=$_rcc_rows"
    fi
done
# A SKIP row of a real run_case suite is counted by the runner: FAIL_ON_SKIP=1 rejects it, without it the run passes.
cat > "$T/tests/test_fake.sh" <<'CASE'
#!/bin/sh
set -u
SCRIPT_DIR=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
. "$SCRIPT_DIR/lib_common.sh"
PASS_COUNT=0; FAIL_COUNT=0; SKIP_COUNT=0
TMPDIR_ROOT=$(umask 077 && mktemp -d "${TMPDIR:-/tmp}/pfctx_rc_fake.XXXXXX") || exit 1
trap 'rm -rf "$TMPDIR_ROOT"' EXIT
# Serial, whatever PFCTX_CASE_JOBS the outer environment carries: the rows must be printed at once.
PFCTX_CASE_JOBS=1
c_pass() { return 0; }
c_skip() { skip_case "needs root"; return; }
run_case 1 "pass" c_pass
run_case 2 "skip" c_skip
echo "SUMMARY: PASS=$PASS_COUNT FAIL=$FAIL_COUNT SKIP=$SKIP_COUNT"
[ "$FAIL_COUNT" -eq 0 ]
CASE
rc=0
PHP_BINARY="$PHP_REAL" FAIL_ON_SKIP=1 sh "$T/tests/run.sh" > "$T/skip77.log" 2>&1 || rc=$?
rc_plain=0
# FAIL_ON_SKIP=0 explicitly: the outer environment (a run through run.sh with FAIL_ON_SKIP=1) must not leak in.
PHP_BINARY="$PHP_REAL" FAIL_ON_SKIP=0 sh "$T/tests/run.sh" > "$T/skip77p.log" 2>&1 || rc_plain=$?
if [ "$rc" -ne 0 ] && [ "$rc_plain" -eq 0 ] && grep -q 'SKIP=1' "$T/skip77.log" && grep -q 'SKIP=1' "$T/skip77p.log"; then
    report_case 6 "FAIL_ON_SKIP rejects a skip_case SKIP, a plain run accepts it" PASS ok
else
    report_case 6 "FAIL_ON_SKIP rejects a skip_case SKIP, a plain run accepts it" FAIL "rc=$rc plain=$rc_plain"
fi
echo "SUMMARY: PASS=$PASS_COUNT FAIL=$FAIL_COUNT SKIP=$SKIP_COUNT"
[ "$FAIL_COUNT" -eq 0 ]
