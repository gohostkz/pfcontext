# shellcheck shell=sh disable=SC2034,SC2154
# =============================================================================
# Module: tests/lib_common.sh
# Purpose: Shared test-only helpers (T-01..T-03) for pfcontext regression suites.
#   Contains ONLY test reporting, polling, event counting, and host binary
#   resolution helpers; never contains production logic or stateful mocks.
# =============================================================================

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
