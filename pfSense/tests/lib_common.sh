# shellcheck shell=sh disable=SC2034,SC2154
# =============================================================================
# Module: tests/lib_common.sh
# Purpose: Shared test-only helpers (T-01..T-03) for pfcontext regression suites.
#   Contains ONLY test reporting, polling, event counting, and host binary
#   resolution helpers; never contains production logic or stateful mocks.
# =============================================================================

# Keep direct suite runs (outside tests/run.sh) isolated from host /etc/context.d/loglevel.
if [ -z "${PFCTX_LOGLEVEL_FILE:-}" ]; then
    PFCTX_LOGLEVEL_FILE="${TMPDIR:-/tmp}/pfctx_test_loglevel.$$"
    export PFCTX_LOGLEVEL_FILE
fi

# Print a 4-column tab-separated test result row and update PASS/FAIL/SKIP counters.
# Args: $1 - case number, $2 - title, $3 - status (PASS|FAIL|SKIP), $4 - detail.
report_case() {
    printf '%s\t%s\t%s\t%s\n' "$1" "$2" "$3" "$4"
    case "$3" in
        PASS) PASS_COUNT=$((PASS_COUNT + 1)) ;;
        FAIL) FAIL_COUNT=$((FAIL_COUNT + 1)) ;;
        SKIP) SKIP_COUNT=$((SKIP_COUNT + 1)) ;;
    esac
}

# Wait until path $1 exists, polling every 0.05s up to $2 iterations (default 200).
# Args: $1 - path, $2 - optional max iterations (default 200). Returns: 0 if exists, 1 on timeout.
_wait_for_file_n() {
    _wfi=0
    _wfm="${2:-200}"
    while [ ! -e "$1" ] && [ "$_wfi" -lt "$_wfm" ]; do
        sleep 0.05
        _wfi=$((_wfi + 1))
    done
    [ -e "$1" ]
}

# Wait until path $1 exists, polling every 0.05s up to $2 iterations (default 200).
# Args: $1 - path, $2 - optional max iterations (default 200). Returns: 0 if exists, 1 on timeout.
wait_for_file() {
    _wait_for_file_n "$1" "${2:-200}"
}

# Wait until process $1 exits, polling every 0.05s up to 100 iterations.
# Args: $1 - PID (empty returns 0 immediately). Returns: 0 if exited, 1 if still alive.
wait_for_pid_exit() {
    _wpe_pid="${1:-}"
    [ -n "$_wpe_pid" ] || return 0
    _wpe_i=0
    while kill -0 "$_wpe_pid" 2>/dev/null && [ "$_wpe_i" -lt 100 ]; do
        sleep 0.05
        _wpe_i=$((_wpe_i + 1))
    done
    ! kill -0 "$_wpe_pid" 2>/dev/null
}

# Count matching entries in $PFCTX_EVENT_DIR at maxdepth 1.
# Args: $@ - find predicate arguments. Output: integer count on stdout.
ev_count() {
    find "$PFCTX_EVENT_DIR" -maxdepth 1 "$@" 2>/dev/null | wc -l | awk '{print $1}'
}

# Return the first executable path or PATH command from $@ (direct -x check then command -v).
# Args: $@ - candidate paths or command names. Output: resolved path. Returns: 0 if found, 1 otherwise.
first_executable() {
    for _fe_cand in "$@"; do
        if [ -x "$_fe_cand" ]; then printf '%s' "$_fe_cand"; return 0; fi
        _fe_r=$(command -v "$_fe_cand" 2>/dev/null || true)
        if [ -n "$_fe_r" ] && [ -x "$_fe_r" ]; then printf '%s' "$_fe_r"; return 0; fi
    done
    return 1
}

# Strict variant: skip empty args; resolve absolute paths only via -x, bare names only via PATH.
# Args: $@ - candidate paths or command names. Output: resolved path. Returns: 0 if found, 1 otherwise.
first_executable_strict() {
    for _fes_cand in "$@"; do
        [ -n "$_fes_cand" ] || continue
        case "$_fes_cand" in
            /*) if [ -x "$_fes_cand" ]; then printf '%s' "$_fes_cand"; return 0; fi ;;
            *)
                _fes_r=$(command -v "$_fes_cand" 2>/dev/null || true)
                if [ -n "$_fes_r" ] && [ -x "$_fes_r" ]; then printf '%s' "$_fes_r"; return 0; fi
                ;;
        esac
    done
    return 1
}

# Resolve real xmlstarlet binary respecting XMLSTARLET_BINARY override.
# Output: executable path on stdout. Returns: 0 if found, 1 otherwise.
resolve_xmlstarlet_binary() {
    if [ -n "${XMLSTARLET_BINARY:-}" ]; then
        first_executable "$XMLSTARLET_BINARY"
        return $?
    fi
    first_executable xmlstarlet xml /opt/pf/php-tools/extracted/usr/bin/xmlstarlet
}

# Resolve real PHP CLI binary respecting PHP_BINARY override and caller-supplied fallback candidates.
# Args: $@ - fallback candidate list. Output: executable path on stdout. Returns: 0 if found, 1 otherwise.
resolve_php_binary_from() {
    if [ -n "${PHP_BINARY:-}" ]; then
        first_executable "$PHP_BINARY"
        return $?
    fi
    first_executable "$@"
}

# Run one test case: `run_case <num> <title> <function>`; needs TMPDIR_ROOT.
# The case function passes with exit code 0, skips with skip_case (77 plus marker), and fails otherwise.
# With PFCTX_CASE_JOBS > 1 the case runs in the background (at most that many
# at once) and its result is printed by run_cases_wait, in submission order.
# Only for suites whose cases use separate sandboxes and share no state.
# Without PFCTX_CASE_JOBS the case runs and is reported at once.
_RC_PIDS=""
# True when process $1 no longer runs. An unreaped child shows up as a zombie
# (state Z) and still answers kill -0, so ask ps.
_rc_gone() {
    _rc_state=$(ps -o stat= -p "$1" 2>/dev/null | tr -d '[:space:]')
    case "$_rc_state" in ''|Z*) return 0 ;; esac
    return 1
}

# Mark the running case as skipped: print the skip marker and return 77. A case function uses it as
# `skip_case "reason"; return` (a bare `return` keeps the 77). Only this marker plus exit code 77 is a SKIP;
# a 77 without the marker (a stray exit code of some command) stays a FAIL, so a failure cannot hide as a skip.
# Args: $* - reason, shown in the SKIP row. Output: the marker line on stdout. Returns: 77.
skip_case() {
    printf 'PFCTX_SKIP: %s\n' "$*"
    return 77
}

# Report one finished case. Args: $1 - number, $2 - title, $3 - exit code of the case function,
# $4 - file with its output. Exit code 0 is PASS; 77 with the skip marker in the output is SKIP (the reason
# is the marker text); anything else, including an empty or non-numeric code of a killed worker, is FAIL.
# Output: one result row via report_case (and the case output when PFCTX_DEBUG is set for a FAIL).
_rc_report() {
    case "$3" in
        0)
            report_case "$1" "$2" "PASS" "ok"
            return 0
            ;;
        77)
            if grep -q '^PFCTX_SKIP: ' "$4" 2>/dev/null; then
                report_case "$1" "$2" "SKIP" "$(sed -n 's/^PFCTX_SKIP: //p' "$4" | tail -n 1 | tr '\t' ' ')"
                return 0
            fi
            ;;
    esac
    report_case "$1" "$2" "FAIL" "assertion_failed"
    if [ -n "${PFCTX_DEBUG:-}" ] && [ -f "$4" ]; then
        sed 's/^/    | /' "$4"
    fi
    return 0
}

run_case() {
    _rc_num="$1"; _rc_title="$2"; _rc_fn="$3"
    _rc_jobs="${PFCTX_CASE_JOBS:-1}"
    case "$_rc_jobs" in ''|*[!0-9]*|0) _rc_jobs=1 ;; esac
    if [ "$_rc_jobs" -le 1 ]; then
        _rc_code=0
        ( PFCTX_LOGLEVEL_FILE="$TMPDIR_ROOT/case_${_rc_num}.loglevel"; export PFCTX_LOGLEVEL_FILE; "$_rc_fn" ) > "$TMPDIR_ROOT/case_$_rc_num.out" 2>&1 || _rc_code=$?
        _rc_report "$_rc_num" "$_rc_title" "$_rc_code" "$TMPDIR_ROOT/case_$_rc_num.out"
        return 0
    fi
    # A repeated number would share its result files with the first case.
    if [ -e "$TMPDIR_ROOT/case_$_rc_num.title" ]; then
        echo "run_case: duplicate case number $_rc_num" >&2
        return 1
    fi
    # shellcheck disable=SC2015 # Either write can fail and reject the case.
    printf '%s' "$_rc_title" > "$TMPDIR_ROOT/case_$_rc_num.title" \
        && printf '%s\n' "$_rc_num" >> "$TMPDIR_ROOT/case_order" || {
        echo "run_case: cannot record case $_rc_num" >&2
        return 1
    }
    # Wait for a free slot. Entries of _RC_PIDS are "pid:case"; a case is done
    # when its .rc exists. A worker that died without one (killed) frees its slot
    # too and is reported as a failure by run_cases_wait.
    _rc_polls=0
    while :; do
        _rc_live=""; _rc_n=0
        _rc_polls=$((_rc_polls + 1))
        for _rc_e in $_RC_PIDS; do
            # Look for a dead worker only about once a second (ps costs a fork).
            if [ -e "$TMPDIR_ROOT/case_${_rc_e#*:}.rc" ] \
                || { [ $((_rc_polls % 20)) -eq 0 ] && _rc_gone "${_rc_e%%:*}"; }; then
                wait "${_rc_e%%:*}" 2>/dev/null || true
                continue
            fi
            _rc_live="$_rc_live $_rc_e"; _rc_n=$((_rc_n + 1))
        done
        _RC_PIDS="$_rc_live"
        [ "$_rc_n" -lt "$_rc_jobs" ] && break
        sleep 0.05
    done
    (
        # The raw exit code is kept: run_cases_wait tells PASS (0) and SKIP (77 + marker) from FAIL.
        _rc_st=0
        ( PFCTX_LOGLEVEL_FILE="$TMPDIR_ROOT/case_${_rc_num}.loglevel"; export PFCTX_LOGLEVEL_FILE; "$_rc_fn" ) > "$TMPDIR_ROOT/case_$_rc_num.out" 2>&1 || _rc_st=$?
        printf '%s\n' "$_rc_st" > "$TMPDIR_ROOT/case_$_rc_num.tmp"
        mv "$TMPDIR_ROOT/case_$_rc_num.tmp" "$TMPDIR_ROOT/case_$_rc_num.rc"
    ) &
    _RC_PIDS="$_RC_PIDS $!:$_rc_num"
}

# Wait for the background cases and report them in submission order.
# A case that left no result (killed) is a failure.
run_cases_wait() {
    wait
    _RC_PIDS=""
    [ -f "$TMPDIR_ROOT/case_order" ] || return 0
    while IFS= read -r _rc_num; do
        _rc_title=$(cat "$TMPDIR_ROOT/case_$_rc_num.title")
        _rc_code=$(cat "$TMPDIR_ROOT/case_$_rc_num.rc" 2>/dev/null)
        case "$_rc_code" in ''|*[!0-9]*) _rc_code=1 ;; esac
        _rc_report "$_rc_num" "$_rc_title" "$_rc_code" "$TMPDIR_ROOT/case_$_rc_num.out"
    done < "$TMPDIR_ROOT/case_order"
    rm -f "$TMPDIR_ROOT/case_order"
}
