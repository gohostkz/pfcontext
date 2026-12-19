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
# lib_common.sh rejects real context device/label values and sets nonexistent sandbox defaults that env -i keeps.
_ctx_rc=0
PFCTX_CONTEXT_DEV=/dev/cd0 sh -c '. "$1/lib_common.sh"' sh "$SCRIPT_DIR" >/dev/null 2>&1 || _ctx_rc=$?
_ctx_lbl_rc=0
PFCTX_CONTEXT_LABEL=/dev/iso9660/CONTEXT sh -c '. "$1/lib_common.sh"' sh "$SCRIPT_DIR" >/dev/null 2>&1 || _ctx_lbl_rc=$?
_ctx_vars=$(env -i PATH="$PATH" TMPDIR="$T" sh -c '
    . "$1/lib_common.sh" || exit 1
    [ -n "$PFCTX_CONTEXT_DEV" ] && [ "$PFCTX_CONTEXT_DEV" != /dev/cd0 ] || exit 2
    [ -n "$PFCTX_CONTEXT_LABEL" ] && [ "$PFCTX_CONTEXT_LABEL" != /dev/iso9660/CONTEXT ] || exit 3
    [ ! -e "$PFCTX_CONTEXT_DEV" ] && [ ! -e "$PFCTX_CONTEXT_LABEL" ] || exit 4
    case " $T_SANDBOX_ENV_VARS " in *" PFCTX_CONTEXT_DEV "*) ;; *) exit 5 ;; esac
    case " $T_SANDBOX_ENV_VARS " in *" PFCTX_CONTEXT_LABEL "*) ;; *) exit 6 ;; esac
    printf "%s|%s" "$PFCTX_CONTEXT_DEV" "$PFCTX_CONTEXT_LABEL"
' sh "$SCRIPT_DIR" 2>/dev/null) || _ctx_vars=""
if [ "$_ctx_rc" -eq 3 ] && [ "$_ctx_lbl_rc" -eq 3 ] && [ -n "$_ctx_vars" ]; then
    report_case 7 "lib_common: real context device/label rejected, sandbox defaults exported for env -i" PASS ok
else
    report_case 7 "lib_common: real context device/label rejected, sandbox defaults exported for env -i" FAIL "dev_rc=$_ctx_rc label_rc=$_ctx_lbl_rc vars=$_ctx_vars"
fi
# Static check: every full copy or script-head slice of production ContextOnly in test files must
# rewrite the hard-coded /dev/cd0; small excerpts that start below CONTEXT_DEV are not copies.
contextonly_copy_check() {
    awk '
      BEGIN { bad = 0 }
      function check(b, f, ln,    srcn, repn, iscopy, b2) {
        b2 = b
        if (b2 ~ /^[[:space:]]*#/) { return }
        if (b2 ~ /(^|[;&|[:space:]])awk[[:space:]]/) { return }
        srcn = gsub(/[$](CONTEXT_ONLY|_nm_ctx)|[$][{](CONTEXT_ONLY|_nm_ctx)[}]/, "&", b2)
        if (srcn == 0) { return }
        b2 = b
        if (!(b2 ~ /(^|[;&|[:space:]])(sed|cp|cat|tee)([[:space:]]|$)/)) { return }
        if (!(b2 ~ />|>>/) && !(b2 ~ /(^|[;&|[:space:]])cp[[:space:]]/)) { return }
        iscopy = 0
        if (b2 ~ /(^|[;&|[:space:]])(cp|cat|tee)[[:space:]]/) { iscopy = 1 }
        if (b2 ~ /(^|[;&|[:space:]])sed[[:space:]]/) {
            if (b2 !~ /sed[[:space:]]+[^;|]*[[:space:]]-n([[:space:]]|$)/ && b2 !~ /sed[[:space:]]+-n([[:space:]]|$)/) {
                iscopy = 1
            } else if (b2 ~ /sed[[:space:]]+-n[[:space:]]+[^ ]*1,/) {
                iscopy = 1
            }
        }
        if (iscopy) {
            b2 = b
            repn = gsub(/\/dev\/cd0/, "&", b2)
            if (repn < srcn) {
                printf "%s:%d: ContextOnly copy/slice without /dev/cd0 rewrite: %s\n", f, ln, b
                bad = 1
            }
        }
      }
      FNR == 1 { file = FILENAME; start = FNR; buf = "" }
      {
        line = $0
        if (line ~ /\\$/) {
            sub(/\\$/, "", line)
            if (buf == "") { start = FNR }
            buf = buf line " "
            next
        }
        if (buf == "") { start = FNR }
        buf = buf line
        check(buf, file, start)
        buf = ""
      }
      END {
        if (buf != "") { check(buf, file, start) }
        exit bad ? 1 : 0
      }
    ' "$@"
}
# Self-test: 3 copies with 2 rewrites must fail; 3 copies with 3 rewrites must pass.
_ctx_bad_sample="$T/contextonly_bad.sh"
_ctx_good_sample="$T/contextonly_good.sh"
# Build samples without leaving a literal $CONTEXT_ONLY operation in this script itself.
printf 'sed -e "s|/dev/cd0|%s/cd0|g" "$%s" > "%s/ContextOnly1"\n' "$T" "CONTEXT_ONLY" "$T" > "$_ctx_good_sample"
printf 'sed -e "s|/dev/cd0|%s/cd0|g" "$%s" > "%s/ContextOnly2"\n' "$T" "CONTEXT_ONLY" "$T" >> "$_ctx_good_sample"
printf 'sed -e "s|/dev/cd0|%s/cd0|g" "$%s" > "%s/ContextOnly3"\n' "$T" "CONTEXT_ONLY" "$T" >> "$_ctx_good_sample"
cp "$_ctx_good_sample" "$_ctx_bad_sample"
sed '$d' "$_ctx_good_sample" > "$_ctx_bad_sample"
printf 'sed -e "s|/mnt/context|%s/mnt|g" "$%s" > "%s/ContextOnly3"\n' "$T" "CONTEXT_ONLY" "$T" >> "$_ctx_bad_sample"
_ctx_bad_rc=0
_ctx_bad_out=$(contextonly_copy_check "$_ctx_bad_sample") || _ctx_bad_rc=$?
_ctx_good_rc=0
_ctx_good_out=$(contextonly_copy_check "$_ctx_good_sample") || _ctx_good_rc=$?
_ctx_scan_bad=""
for _f in "$SCRIPT_DIR"/test_*.sh "$SCRIPT_DIR/lib_netmock.sh"; do
    [ -f "$_f" ] || continue
    _f_out=$(contextonly_copy_check "$_f") || _ctx_scan_bad="${_ctx_scan_bad}${_f_out}\n"
done
if [ "$_ctx_bad_rc" -ne 0 ] && [ "$_ctx_good_rc" -eq 0 ] && [ -z "$_ctx_scan_bad" ]; then
    report_case 8 "ContextOnly copies/slices: 3 copies with 2 rewrites rejected, 3 with 3 accepted, repo clean" PASS ok
else
    report_case 8 "ContextOnly copies/slices: 3 copies with 2 rewrites rejected, 3 with 3 accepted, repo clean" FAIL "bad_rc=$_ctx_bad_rc good_rc=$_ctx_good_rc bad_out=$_ctx_bad_out repo=$_ctx_scan_bad"
fi

# 9. Default worker count in run.sh is half of online CPUs (minimum 1); PFCTX_TEST_JOBS overrides.
_jobs_bad=""
for _spec in "1:1" "2:1" "3:1" "4:2" "8:4" "16:8"; do
    _nc="${_spec%%:*}"
    _exp="${_spec#*:}"
    _got=$( (unset PFCTX_TEST_JOBS; PFCTX_TEST_NCPU="$_nc" sh "$SCRIPT_DIR/run.sh" --print-jobs 2>&1) ) || _got="rc=$?"
    [ "$_got" = "$_exp" ] || _jobs_bad="${_jobs_bad} ncpu=${_nc}(got=${_got},exp=${_exp})"
done
for _spec in "3:3" "0:1" "000:1" "007:7" "0008:8" "0999:999" "1000:999" "00001000:999" "abc:1"; do
    _ov="${_spec%%:*}"
    _exp="${_spec#*:}"
    _got=$(PFCTX_TEST_JOBS="$_ov" PFCTX_TEST_NCPU="8" sh "$SCRIPT_DIR/run.sh" --print-jobs 2>&1) || _got="rc=$?"
    [ "$_got" = "$_exp" ] || _jobs_bad="${_jobs_bad} jobs=${_ov}(got=${_got},exp=${_exp})"
done
if [ -z "$_jobs_bad" ]; then
    report_case 9 "run.sh default jobs = half of CPUs (min 1) and PFCTX_TEST_JOBS override/clamp" PASS ok
else
    report_case 9 "run.sh default jobs = half of CPUs (min 1) and PFCTX_TEST_JOBS override/clamp" FAIL "$_jobs_bad"
fi

# 10. Static guard: no test script may resolve rm via PATH (a PATH wrapper such as rm-guard
#     would recurse with a suite's mock bin/rm). Must use resolve_system_rm or absolute paths.
rm_path_lookup_check() {
    awk '
        {
            line = $0
            sub(/^[[:space:]]*#.*/, "", line)
            sub(/[[:space:]]+#.*/, "", line)
            if (line ~ /(command[[:space:]]+-v|which|type|first_executable(_strict)?)[[:space:]]+([^[:space:]);|&"]+[[:space:]]+)*rm([[:space:])";|&]|$)/) {
                printf "%s:%d:%s\n", FILENAME, NR, $0
                bad = 1
            }
        }
        END { exit bad ? 1 : 0 }
    ' "$1"
}
_rm_bad_sample="$T/rm_bad.sh"
_rm_good_sample="$T/rm_good.sh"
printf 'REAL_RM=$(%s -v %s)\nREAL_RM2=$(%s %s)\n' "command" "rm" "first_executable" "rm" > "$_rm_bad_sample"
printf 'REAL_RM=$(resolve_system_rm)\nrm_bin=$(first_executable_strict /usr/bin/rm /bin/rm)\n' > "$_rm_good_sample"
_rm_bad_rc=0; _rm_bad_out=$(rm_path_lookup_check "$_rm_bad_sample") || _rm_bad_rc=$?
_rm_good_rc=0; _rm_good_out=$(rm_path_lookup_check "$_rm_good_sample") || _rm_good_rc=$?
_rm_scan_bad=""
for _f in "$SCRIPT_DIR"/*.sh; do
    [ -f "$_f" ] || continue
    _f_out=$(rm_path_lookup_check "$_f") || _rm_scan_bad="${_rm_scan_bad}${_f_out}; "
done
if [ "$_rm_bad_rc" -ne 0 ] && [ "$_rm_good_rc" -eq 0 ] && [ -z "$_rm_scan_bad" ]; then
    report_case 10 "Static guard: no PATH-based rm lookup in tests/*.sh (bad rejected, good accepted, repo clean)" PASS ok
else
    report_case 10 "Static guard: no PATH-based rm lookup in tests/*.sh (bad rejected, good accepted, repo clean)" FAIL "bad_rc=$_rm_bad_rc good_rc=$_rm_good_rc bad_out=$_rm_bad_out good_out=$_rm_good_out repo=$_rm_scan_bad"
fi
echo "SUMMARY: PASS=$PASS_COUNT FAIL=$FAIL_COUNT SKIP=$SKIP_COUNT"
[ "$FAIL_COUNT" -eq 0 ]
