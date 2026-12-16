# shellcheck shell=sh disable=SC2034
# =============================================================================
# Module: lock.sh
# Purpose: Shared POSIX/FreeBSD-compatible primitives for pfcontext:
#   - flock(2) process/config serialization (used by both /var/run/pfcontext.lock
#     and pfSense's /tmp/config.lock without duplicating lock holder logic);
#   - MD5 checksums, pfSense XML validation, file mode/ownership inspection;
#   - runtime fingerprints (net.pid and network interfaces) and atomic deferred
#     event queueing for ContextOnly and ResizeZfs re-runs (namespaced via optional
#     prefix, e.g. "" for ContextOnly and "resize." for ResizeZfs);
#   - pf(4) firewall state inspection, verified enable/disable, and symlink-safe
#     pfctlcontext.pid management shared by reload-iface.sh and pfctl_off;
#   - shared VERSION lookup (pfctx_read_version), unified structured logging
#     with secret redaction and level filtering (pfctx_log_sanitize, pfctx_log,
#     _pfctx_loglevel_read, pfctx_loglevel_apply_inproc, pfctx_loglevel_save,
#     pfctx_loglevel_remove), NTP-skew-immune OS boot identifier (pfctx_boot_id),
#     and pkg(8) transaction busy guard (pfctx_pkg_is_busy) used by
#     rc.d/pfcontext.sh, ContextOnly, ResizeZfs, queue-runner.sh, and pfctl_off;
#   - the execution policy PF_CONTEXT and log level class PF_CONTEXT_LOG_LEVEL
#     from an isolated run of context.sh (pfctx_ctx_policy),
#     shared by ContextOnly, iface-remap.sh, pfctl_off and queue-runner.sh.
# Inputs:
#   TMPDIR - directory for short-lived FIFO/ready/fail handshake directories.
#   LOG / PFCTX_LOG, PFCTX_LOG_DEBUG, PFCTX_LOGLEVEL_FILE, PFCTX_EVENT_TYPE, PFCTX_RUN_ID,
#   PFCTX_VERSION, PFCTX_BOOT_ID, PFCTX_PKG_BUSY_FILE, PFCTX_PKG_BUSY_TTL
#   (optional overrides for testing/determinism).
# Outputs / Exit codes:
#   See individual function headers.
#   Exports PFCTX_ERROR_CLASS / PFCTX_ERROR_REASON via pfctx_set_error_class.
# Dependencies:
#   sh, mkdir, mkfifo, mktemp, rm, chmod, cat, kill, wait, ps, id, mv, awk, sort,
#   lockf (FreeBSD) or flock (Linux) or php (fallback), md5 or md5sum,
#   xml (xmlstarlet), stat, ifconfig, sed, head, tr, date, dirname, grep, pfctl, sysctl,
#   tar (bsdtar, reads context.sh from the context ISO).
# Modified system files:
#   Creates missing lock files without truncation; never removes lock files.
#   Creates/removes temporary handshake dirs under ${TMPDIR:-/tmp}/pfctx_lock.*.
#   Manages 0700 event queue dir and ev.*/inflight.*/retry.*/failed.* files.
#   Creates/removes /var/run/pfctlcontext.pid (or $PFCTX_PF_PID_FILE) atomically.
#   Creates/removes /etc/context.d/loglevel (or $PFCTX_LOGLEVEL_FILE) atomically when called.
# Side effects:
#   Spawns a short-lived background lock holder bound to FIFO fd <fd_num>.
#   Clears in-process logger/policy level state on module load.
# FreeBSD / pfSense specifics:
#   Uses the fd form of lockf(1) (lockf -s -t 0 <fd>, FreeBSD >= 14.1) or flock(1) on an fd
#   owned by the holder process, md5 -q,
#   stat -f '%Mp%Lp' / '%u:%g' / '%i:%m:%z'. On Linux uses flock(1) / stat -c.
# =============================================================================

# Clear in-process log level and policy log-level class on module load so inherited
# environment variables can never influence any entry point.
unset _pfctx_log_level PFCTX_CTX_LOG_LEVEL PFCTX_CTX_TMP_FILE

# Short sleep helper compatible with both GNU/busybox sub-second sleep and strict POSIX sleep.
# Args: none. Returns: 0. Side effects: pauses execution briefly (~50-100ms or 1s fallback).
pfctx_sleep_short() {
    sleep 0.05 2>/dev/null || sleep 0.1 2>/dev/null || sleep 1
}

# Acquire an advisory exclusive flock(2) lock on <lockfile> held by a background holder bound to <fd_num>.
# Args:
#   $1 - path to lock file (must not be a symlink)
#   $2 - timeout in seconds (0 = non-blocking check, >=1 = wait up to N seconds)
#   $3 - parent file descriptor number for FIFO liveness token (e.g. 9 for run lock, 8 for config lock)
#   $4 - state variable prefix (e.g. _pfctx_rl or _cfl); sets <prefix>_dir, <prefix>_pid, <prefix>_file, <prefix>_to
#   $5 - optional permissions mode when creating missing lock file (default 0644)
# Returns:
#   0 - lock acquired and currently held via <fd_num>
#   2 - lock is busy (timeout=0) or timed out (EX_TEMPFAIL=75)
#   3 - lock facility unavailable or invalid lock file path (e.g. symlink / permission error)
# Side effects:
#   Opens <fd_num> read-write to a FIFO; spawns a holder process that closes fd <fd_num>, 5-9 before locking,
#   cleans its handshake directory on FIFO EOF (including parent SIGKILL), and releases the lock on exit.
#   With lockf/flock the holder PID (<prefix>_pid) is the process owning the kernel lock; after ready it
#   ignores HUP/INT/TERM. Use pfctx_flock_is_held to prove ownership before acting on it.
pfctx_flock_acquire() {
    _pfa_file="$1"
    _pfa_to="$2"
    _pfa_fd="$3"
    _pfa_pfx="$4"
    _pfa_mode="${5:-0644}"

    # fd 3 (lock file) and fd 4 (FIFO read end) are private to the holder.
    case "$_pfa_fd" in
        ''|*[!0-9]*|3|4) return 3 ;;
    esac
    case "$_pfa_to" in
        ''|*[!0-9]*) _pfa_to=10 ;;
    esac
    eval "${_pfa_pfx}_file=\$_pfa_file; ${_pfa_pfx}_to=\$_pfa_to"

    if [ -L "$_pfa_file" ]; then
        return 3
    fi
    if [ ! -e "$_pfa_file" ]; then
        # Create missing lock file without truncating an existing one; never unlink it.
        if ( : >> "$_pfa_file" ) 2>/dev/null; then
            chmod "$_pfa_mode" "$_pfa_file" 2>/dev/null || true
        fi
    fi
    [ -f "$_pfa_file" ] && [ ! -L "$_pfa_file" ] || return 3

    if command -v lockf >/dev/null 2>&1; then
        _pfa_backend="lockf"
    elif command -v flock >/dev/null 2>&1; then
        _pfa_backend="flock"
    elif command -v php >/dev/null 2>&1; then
        _pfa_backend="php"
    else
        return 3
    fi

    _pfa_dir=$(umask 077 && mktemp -d "${TMPDIR:-/tmp}/pfctx_lock.XXXXXX" 2>/dev/null) || {
        eval "${_pfa_pfx}_dir=''; ${_pfa_pfx}_pid=''"
        return 3
    }
    if ! mkfifo "$_pfa_dir/fifo" 2>/dev/null; then
        rm -rf "$_pfa_dir" 2>/dev/null || true
        eval "${_pfa_pfx}_dir=''; ${_pfa_pfx}_pid=''"
        return 3
    fi

    # Open read-write FIFO descriptor in parent so the holder sees EOF as soon as parent exits or is killed.
    eval "exec ${_pfa_fd}<>\"\$_pfa_dir/fifo\""

    if [ "$_pfa_backend" = "lockf" ] || [ "$_pfa_backend" = "flock" ]; then
        # The holder subshell ($!) owns the kernel lock itself: it opens the
        # lock file on fd 3 and locks that open file description with the
        # fd form of lockf(1)/flock(1), which exits leaving the lock on fd 3.
        # In FreeBSD command mode only the lockf process holds the lock (its
        # child closes lockfd before exec), so a dead lockf silently dropped
        # the lock while ready and the wrapper PID still claimed ownership.
        # lockf polls with -t 0: its releng/15.0 fd mode busy-loops LOCK_NB for -t N.
        (
            # Open the FIFO read end first, while the inherited fd <fd_num>
            # still guarantees a writer: a later open(O_RDONLY) would block
            # forever if the parent died during the lock wait, leaving an
            # orphan that holds the lock and ignores TERM.
            exec 4<"$_pfa_dir/fifo"
            eval "exec ${_pfa_fd}>&- 5>&- 6>&- 7>&- 8>&- 9>&-"
            command exec 3<"$_pfa_file" 2>/dev/null || { echo 1 > "$_pfa_dir/fail"; exit 1; }
            _pfa_n=0
            while :; do
                _pfa_hrc=0
                if [ "$_pfa_backend" = "lockf" ]; then
                    lockf -s -t 0 3 || _pfa_hrc=$?
                elif [ "$_pfa_to" -eq 0 ]; then
                    flock -x -n -E 75 3 || _pfa_hrc=$?
                else
                    # flock(1) -w waits in the kernel (fair FIFO wakeup); no polling needed.
                    flock -x -E 75 -w "$_pfa_to" 3 || _pfa_hrc=$?
                    break
                fi
                [ "$_pfa_hrc" -eq 75 ] && [ "$_pfa_n" -lt $((_pfa_to * 20)) ] || break
                pfctx_sleep_short
                _pfa_n=$((_pfa_n + 1))
            done
            [ "$_pfa_hrc" -eq 0 ] || { echo "$_pfa_hrc" > "$_pfa_dir/fail"; exit "$_pfa_hrc"; }
            # Once ready, only FIFO EOF (every inherited copy of <fd_num>
            # closed) ends ownership: a process-group HUP/INT/TERM must not
            # drop the lock under a live child mutator (D-02).
            trap '' HUP INT TERM
            echo L > "$_pfa_dir/ready"
            read -r _pfa_x <&4
            rm -rf "$_pfa_dir" 3<&- 4<&- 2>/dev/null || true
        ) >/dev/null 2>&1 &
    else
        (
            eval "exec ${_pfa_fd}>&- 5>&- 6>&- 7>&- 8>&- 9>&-"
            # shellcheck disable=SC2016 # PHP expands its own variables.
            php -r '
                $lockfile = $argv[1]; $dir = $argv[2]; $to = (int)$argv[3];
                $fp = @fopen($lockfile, "c+");
                if (!$fp) { exit(1); }
                if ($to <= 0) {
                    if (!flock($fp, LOCK_EX | LOCK_NB)) { fclose($fp); exit(75); }
                } else {
                    $deadline = microtime(true) + $to;
                    while (!flock($fp, LOCK_EX | LOCK_NB)) {
                        if (microtime(true) >= $deadline) { fclose($fp); exit(75); }
                        usleep(50000);
                    }
                }
                @file_put_contents($dir . "/ready", "L\n");
                $in = fopen($dir . "/fifo", "r");
                if ($in) { fgets($in); fclose($in); }
                exec("rm -rf " . escapeshellarg($dir) . " 2>/dev/null");
                flock($fp, LOCK_UN);
                fclose($fp);
                exit(0);
            ' "$_pfa_file" "$_pfa_dir" "$_pfa_to"
            _pfa_hrc=$?
            [ -e "$_pfa_dir" ] && [ ! -s "$_pfa_dir/ready" ] && echo "$_pfa_hrc" > "$_pfa_dir/fail"
        ) >/dev/null 2>&1 &
    fi

    _pfa_pid=$!
    eval "${_pfa_pfx}_dir=\$_pfa_dir; ${_pfa_pfx}_pid=\$_pfa_pid"

    _pfa_i=0
    if [ "$_pfa_to" -eq 0 ]; then
        _pfa_max=100
    else
        _pfa_max=$((_pfa_to * 20 + 60))
    fi
    while [ "$_pfa_i" -lt "$_pfa_max" ]; do
        if [ -s "$_pfa_dir/ready" ]; then
            return 0
        fi
        if [ -e "$_pfa_dir/fail" ]; then
            _pfa_frc=$(cat "$_pfa_dir/fail" 2>/dev/null || echo 1)
            pfctx_flock_release "$_pfa_fd" "$_pfa_pfx"
            [ "$_pfa_frc" = "75" ] && return 2
            return 3
        fi
        # Detect unexpected holder death before ready/fail without spinning to full timeout (D-19).
        if ! kill -0 "$_pfa_pid" 2>/dev/null; then
            if [ -e "$_pfa_dir/fail" ]; then
                _pfa_frc=$(cat "$_pfa_dir/fail" 2>/dev/null || echo 1)
                pfctx_flock_release "$_pfa_fd" "$_pfa_pfx"
                [ "$_pfa_frc" = "75" ] && return 2
                return 3
            fi
            pfctx_flock_release "$_pfa_fd" "$_pfa_pfx"
            return 3
        fi
        pfctx_sleep_short
        _pfa_i=$((_pfa_i + 1))
    done

    pfctx_flock_release "$_pfa_fd" "$_pfa_pfx"
    return 2
}

# Prove that a lock acquired via pfctx_flock_acquire is still owned right now.
# Args: $1 - state variable prefix. Returns: 0 if the ready holder process is alive, is our
#   direct child, and is not a zombie (an unreaped holder still passes kill -0 after losing the
#   lock), 1 otherwise.
# Side effects: none (reads ps(1) state only).
pfctx_flock_is_held() {
    eval "_pfh_dir=\${${1}_dir:-}; _pfh_pid=\${${1}_pid:-}"
    [ -n "$_pfh_dir" ] && [ -s "$_pfh_dir/ready" ] && [ -n "$_pfh_pid" ] || return 1
    _pfh_st=$(ps -o stat= -o ppid= -p "$_pfh_pid" 2>/dev/null) || return 1
    # shellcheck disable=SC2086 # intentional split of "STAT PPID" into $1 $2
    set -- $_pfh_st
    case "${1:-}" in
        ''|Z*) return 1 ;;
    esac
    # Guard against a recycled PID: the holder must still be our direct child (as in release).
    _pfh_self=$(exec sh -c 'echo "$PPID"' 2>/dev/null)
    [ "${2:-}" = "${_pfh_self:-$$}" ]
}

# Release a lock previously acquired via pfctx_flock_acquire (idempotent, bounded wait on holder, D-19).
# Args:
#   $1 - parent FIFO fd number
#   $2 - state variable prefix
#   $3 - optional mode: "keep_if_held" preserves a live ready holder (and its handshake dir) if a
#        surviving child/mutator still holds <fd_num> open, preventing premature lock release (D-02/D-19).
# Returns: 0. Side effects: closes <fd_num>, waits boundedly for holder exit, removes handshake directory.
pfctx_flock_release() {
    _pfr_fd="$1"
    _pfr_pfx="$2"
    _pfr_mode="${3:-}"
    eval "_pfr_dir=\${${_pfr_pfx}_dir:-}; _pfr_pid=\${${_pfr_pfx}_pid:-}"
    [ -n "${_pfr_dir:-}" ] || return 0
    eval "exec ${_pfr_fd}>&-"
    if [ -n "${_pfr_pid:-}" ]; then
        if [ ! -s "$_pfr_dir/ready" ]; then
            _pfr_self=$(exec sh -c 'echo "$PPID"' 2>/dev/null)
            [ -n "$_pfr_self" ] || _pfr_self="$$"
            _pfr_ppid=$(ps -o ppid= -p "$_pfr_pid" 2>/dev/null | tr -d '[:space:]' || echo "")
            [ "$_pfr_ppid" = "$_pfr_self" ] && kill "$_pfr_pid" 2>/dev/null || true
        fi
        _pfr_w=0
        while kill -0 "$_pfr_pid" 2>/dev/null && [ "$_pfr_w" -lt 40 ]; do
            pfctx_sleep_short
            _pfr_w=$((_pfr_w + 1))
        done
        if kill -0 "$_pfr_pid" 2>/dev/null; then
            if [ "$_pfr_mode" = "keep_if_held" ] && [ -s "$_pfr_dir/ready" ]; then
                # A surviving mutator still holds the FIFO descriptor open; do NOT kill the lock holder
                # or remove $_pfr_dir (the holder self-cleans on FIFO EOF when the mutator exits).
                eval "${_pfr_pfx}_dir=''; ${_pfr_pfx}_pid=''"
                return 0
            fi
            # Guard against recycled PIDs: only signal if still our direct child (subshell-safe, D-19).
            _pfr_self=$(exec sh -c 'echo "$PPID"' 2>/dev/null)
            [ -n "$_pfr_self" ] || _pfr_self="$$"
            _pfr_ppid=$(ps -o ppid= -p "$_pfr_pid" 2>/dev/null | tr -d '[:space:]' || echo "")
            if [ "$_pfr_ppid" = "$_pfr_self" ]; then
                kill -TERM "$_pfr_pid" 2>/dev/null || true
                _pfr_w=0
                while kill -0 "$_pfr_pid" 2>/dev/null && [ "$_pfr_w" -lt 10 ]; do
                    pfctx_sleep_short
                    _pfr_w=$((_pfr_w + 1))
                done
                if kill -0 "$_pfr_pid" 2>/dev/null; then
                    _pfr_ppid=$(ps -o ppid= -p "$_pfr_pid" 2>/dev/null | tr -d '[:space:]' || echo "")
                    [ "$_pfr_ppid" = "$_pfr_self" ] && kill -KILL "$_pfr_pid" 2>/dev/null || true
                fi
            fi
        fi
        wait "$_pfr_pid" 2>/dev/null || true
    fi
    rm -rf "$_pfr_dir" 2>/dev/null || true
    eval "${_pfr_pfx}_dir=''; ${_pfr_pfx}_pid=''"
    return 0
}

# Compute and validate a 32-character hexadecimal MD5 checksum of a readable file.
# Args: $1 - file path. Output: lowercase/hex 32-char MD5 on stdout. Returns: 0 on valid hash, 1 on failure.
pfctx_file_hash() {
    _pfh_file="$1"
    [ -r "$_pfh_file" ] || return 1
    _pfh_val=""
    if command -v md5 >/dev/null 2>&1; then
        _pfh_val=$(md5 -q "$_pfh_file" 2>/dev/null) || return 1
    elif command -v md5sum >/dev/null 2>&1; then
        _pfh_val=$(md5sum "$_pfh_file" 2>/dev/null) || return 1
        _pfh_val=$(printf '%s' "$_pfh_val" | awk '{print $1}')
    else
        return 1
    fi
    case "$_pfh_val" in
        [0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F])
            printf '%s' "$_pfh_val"
            return 0
            ;;
        *)
            return 1
            ;;
    esac
}

# Validate that a file is well-formed pfSense configuration XML (<pfsense> with system and interfaces).
# Args: $1 - XML file path. Returns: 0 if valid, 1 otherwise.
pfctx_validate_xml() {
    _pvv_f="$1"
    [ -s "$_pvv_f" ] || return 1
    xml val -q "$_pvv_f" >/dev/null 2>&1 || return 1
    _pvv_ok=""
    _pvv_ok=$(xml sel -t -v 'boolean(name(/*)="pfsense" and count(/pfsense/system)>=1 and count(/pfsense/interfaces)>=1)' "$_pvv_f" 2>/dev/null) || return 1
    [ "$_pvv_ok" = "true" ]
}

# Count XML nodes matching XPath $1 in file $2 using xmlstarlet.
# Args: $1 - XPath expression, $2 - XML file path.
# Output: non-negative integer count on stdout. Returns: 0 on valid count, 1 on error.
pfctx_xml_count() {
    _pxc_xp="$1"
    _pxc_file="$2"
    _pxc_cnt=""
    _pxc_rc=0
    _pxc_cnt=$(xml sel -t -v "count($_pxc_xp)" "$_pxc_file" 2>/dev/null) || _pxc_rc=$?
    [ "$_pxc_rc" -eq 0 ] || return 1
    case "$_pxc_cnt" in
        ''|*[!0-9]*) return 1 ;;
    esac
    printf '%s' "$_pxc_cnt"
}

# Read octal permission bits of a file (supports GNU stat -c and FreeBSD stat -f).
# Args: $1 - file path. Output: 3-4 octal digits. Returns: 0 on success, 1 on failure.
pfctx_file_mode() {
    _pfm_file="$1"
    _pfm_val=""
    if _pfm_val=$(stat -c '%a' "$_pfm_file" 2>/dev/null); then
        case "$_pfm_val" in
            [0-7][0-7][0-7]|[0-7][0-7][0-7][0-7])
                printf '%s' "$_pfm_val"
                return 0
                ;;
        esac
    fi
    if _pfm_val=$(stat -f '%Mp%Lp' "$_pfm_file" 2>/dev/null); then
        case "$_pfm_val" in
            [0-7][0-7][0-7]|[0-7][0-7][0-7][0-7])
                printf '%s' "$_pfm_val"
                return 0
                ;;
        esac
    fi
    return 1
}

# Read numeric uid:gid ownership of a file (supports GNU stat -c and FreeBSD stat -f).
# Args: $1 - file path. Output: uid:gid. Returns: 0 on success, 1 on failure.
pfctx_file_ug() {
    _pfu_file="$1"
    _pfu_val=""
    if _pfu_val=$(stat -c '%u:%g' "$_pfu_file" 2>/dev/null); then
        case "$_pfu_val" in
            ''|:*|*:|*:*:*) ;;
            *)
                case "${_pfu_val%:*}${_pfu_val#*:}" in
                    ''|*[!0-9]*) ;;
                    *) printf '%s' "$_pfu_val"; return 0 ;;
                esac
                ;;
        esac
    fi
    if _pfu_val=$(stat -f '%u:%g' "$_pfu_file" 2>/dev/null); then
        case "$_pfu_val" in
            ''|:*|*:|*:*:*) ;;
            *)
                case "${_pfu_val%:*}${_pfu_val#*:}" in
                    ''|*[!0-9]*) ;;
                    *) printf '%s' "$_pfu_val"; return 0 ;;
                esac
                ;;
        esac
    fi
    return 1
}

# Produce a fingerprint for net.pid so concurrent devd rewrites ("add"/"rem") during a run are detected.
# Args: $1 - path to net.pid. Output: fingerprint string on stdout. Returns: 0.
pfctx_pid_fingerprint() {
    _pfp_file="$1"
    if [ ! -e "$_pfp_file" ]; then
        printf 'absent'
        return 0
    fi
    _pfp_meta=$(stat -c '%i:%Y:%y:%s' "$_pfp_file" 2>/dev/null || stat -f '%i:%Fm:%z' "$_pfp_file" 2>/dev/null || echo "exists")
    _pfp_body=$(tr -d '\r\n' < "$_pfp_file" 2>/dev/null || echo "")
    printf 'present:%s:%s' "$_pfp_meta" "$_pfp_body"
}

# Produce a compact fingerprint of current network interfaces and MAC addresses via ifconfig.
# Args: none. Output: sorted "iface=mac" list on stdout. Returns: 0.
pfctx_ifaces_fingerprint() {
    _pfi_list=$(ifconfig -l 2>/dev/null || true)
    for _pfi_if in $_pfi_list; do
        _pfi_mac=$(ifconfig "$_pfi_if" 2>/dev/null | awk '/ether/{print $2; exit}')
        printf '%s=%s\n' "$_pfi_if" "${_pfi_mac:-}"
    done | sort | tr '\n' ';'
}

# The isolated run of context.sh for pfctx_ctx_policy. It is the program of `sh -c`: the text of
# context.sh comes on stdin and is read before anything of it runs; context.sh itself then runs in a
# subshell, inside a function (so "return" ends it, as in a sourced file) with stdin from
# /dev/null and fd 3 closed (a command it leaves in the background cannot hold the result open). Its stdout and stderr are discarded by the caller; only fd 3 carries the result:
#   pfctx-policy:start            the shell started and read the text;
#   pfctx-policy:end:<result>     context.sh ran to its last line; result enabled, disabled, invalid.
# The marker _pfctx_end is set by a line appended after the text, so a syntax error, exit, return,
# exec, set -n or an open quote or here-document at the end leave it unset. The caller also needs
# exit status 0 of the whole run (an EXIT trap or a signal after the answer refuses it).
# Limit of the guarantee: context.sh runs in the same shell as the check, so a file that sets
# _pfctx_end itself, writes a forged answer to fd 3 before it is closed for it, or redefines the
# check on purpose is not caught; it is the root-run code of the same ISO that ContextOnly sources. The subshell is parsed as
# a whole before context.sh runs (its aliases cannot change it); its own functions are dropped
# before printf is used; case, unset, exit and ":" are keywords or special builtins that a function
# cannot replace (sh(1)); no external command, PATH, IFS or globbing is used after the run.
# Classification of one PF_CONTEXT value in _pfctx_v, replaced by enabled (empty or YES),
# disabled (NO) or invalid (anything else, also Enable and Disable); blanks around it are ignored,
# case does not matter. Shared by the
# isolated run and pfctx_ctx_value_policy; only keywords and parameter expansion, no commands.
# shellcheck disable=SC2016 # Expanded where it is evaluated, not here.
_PFCTX_CTX_CLASSIFY='    while :; do
        case $_pfctx_v in
            [[:space:]]*) _pfctx_v=${_pfctx_v#?} ;;
            *[[:space:]]) _pfctx_v=${_pfctx_v%?} ;;
            *) break ;;
        esac
    done
    case $_pfctx_v in
        ""|[Yy][Ee][Ss]) _pfctx_v=enabled ;;
        [Nn][Oo]) _pfctx_v=disabled ;;
        *) _pfctx_v=invalid ;;
    esac'

# Classify a PF_CONTEXT value held by this shell (ContextOnly after sourcing context.sh).
# Args: $1 - the value. Output: _pfctx_cvp = enabled, disabled or invalid. Returns: 0 if enabled.
pfctx_ctx_value_policy() {
    _pfctx_v="$1"
    eval "$_PFCTX_CTX_CLASSIFY"
    _pfctx_cvp="$_pfctx_v"
    unset _pfctx_v
    [ "$_pfctx_cvp" = "enabled" ]
}

# shellcheck disable=SC2016 # Expanded by the isolated shell, not here.
_PFCTX_CTX_RUNNER='_pfctx_t=$(cat) || exit 1
printf "%s\n" "pfctx-policy:start" >&3 || exit 1
(
    _pfctx_run() {
        eval "$_pfctx_t
_pfctx_end=1"
    }
    _pfctx_run 3>&-
    \unset -f printf
    case ${_pfctx_end-} in 1) ;; *) \exit 1 ;; esac
    _pfctx_v=${PF_CONTEXT-}
'"$_PFCTX_CTX_CLASSIFY"'
    _pfctx_ll=${PF_CONTEXT_LOG_LEVEL-}
    while :; do
        case $_pfctx_ll in
            [[:space:]]*) _pfctx_ll=${_pfctx_ll#?} ;;
            *[[:space:]]) _pfctx_ll=${_pfctx_ll%?} ;;
            *) break ;;
        esac
    done
    case $_pfctx_ll in
        "") _pfctx_ll=unset ;;
        [Oo][Ff][Ff]) _pfctx_ll=off ;;
        [Ee][Rr][Rr][Oo][Rr]) _pfctx_ll=error ;;
        [Ww][Aa][Rr][Nn]) _pfctx_ll=warn ;;
        [Ii][Nn][Ff][Oo]) _pfctx_ll=info ;;
        [Dd][Ee][Bb][Uu][Gg]) _pfctx_ll=debug ;;
        *) _pfctx_ll=invalid ;;
    esac
    \printf "%s\n" "pfctx-policy:end:$_pfctx_v:$_pfctx_ll" >&3
) </dev/null'

# Read the execution policy PF_CONTEXT (and classified PF_CONTEXT_LOG_LEVEL) of the context, so every entry point (ContextOnly,
# iface-remap.sh, pfctl_off, queue-runner.sh) decides the same way on the same disk. PF_CONTEXT is
# the value the shell gets when it runs context.sh: env -i starts /bin/sh with an empty environment
# (only PATH), the text goes in through a pipe (never a file or an argument), only the result comes
# back (see _PFCTX_CTX_RUNNER). Blanks around the value are ignored, case does not matter: empty or
# YES is enabled, NO is disabled, any other value (Enable and Disable too) is invalid. Enabled and disabled count only
# with the full answer and exit status 0. PF_CONTEXT_LOG_LEVEL is classified inside the same isolated
# shell into off|error|warn|info|debug|unset|invalid (its raw value never leaves the isolated shell),
# and an invalid log level never changes PFCTX_CTX_POLICY. A run that does not reach the end of the file, fails at the
# end or is stopped after PFCTX_CTX_TIMEOUT seconds (a positive whole number, otherwise 10) is
# invalid; a shell or timeout(1) that does not start is unreadable. Reading context.sh (tar, cat)
# has the same limit, separately (so at most twice the limit plus 2 x 2 s for SIGKILL); a read that
# fails or runs out of time is unreadable, or absent for a disk without the CONTEXT label (see
# below). A read blocked inside the kernel (a CD drive that does not answer) cannot be stopped by a
# signal until the driver gives up: timeout(1) then waits as long as the driver does. FreeBSD timeout(1) is the reaper of the run: it waits for
# commands context.sh leaves in the background and stops them at the limit (-k 2: SIGKILL 2 s later). context.sh runs every time
# the policy is read, so it must not depend on the environment and should only assign variables.
# Args: $1 - "file" (a context.sh path: the mounted CD-ROM) or "iso" (the context device or image,
#   read with tar(1), never mounted); $2 - the path; $3 - optional "keep" ("file" mode only: keep
#   the verified 0600 temporary copy in PFCTX_CTX_TMP_FILE when PFCTX_CTX_POLICY=enabled so the caller
#   can source it without a second read).
# Outputs: PFCTX_CTX_POLICY = enabled, disabled, invalid, absent ("iso" only: no context disk) or
#   unreadable (no context.sh could be read or run); PFCTX_CTX_LOG_LEVEL = off|error|warn|info|debug|unset|invalid
#   (published only with enabled/disabled and rc=0, empty otherwise, never exported); PFCTX_CTX_TEXT = the text of context.sh, empty
#   if none was read (may hold secrets: never log or export it, unset it when done); PFCTX_CTX_TMP_FILE = path to the
#   0600 temporary copy in "file" mode (set before cat so signal traps can remove it; deleted and cleared by
#   pfctx_ctx_policy on error, on any non-enabled policy, or when $3 != "keep"; when kept with keep+enabled,
#   the caller owns cleanup on normal exit and signals). In "file" mode, bytes written to the temp copy are
#   compared with stat size of $2 so a short read with rc=0 (FreeBSD cd9660 on a truncated ISO) becomes unreadable.
#   Returns: 0 if enabled, 1 otherwise. Side effects: whatever context.sh does when it runs.
# Inputs: PFCTX_CONTEXT_LABEL (default /dev/iso9660/CONTEXT), only in "iso" mode; PFCTX_CTX_TIMEOUT.
# FreeBSD specifics: bsdtar reads context.sh straight from the ISO 9660 device (-x -O -f). An empty
#   drive still has its device node, so a failed read alone does not prove a context disk: GEOM
#   LABEL (glabel(8)) creates /dev/iso9660/<volume id> for a CD9660 volume it can read, the same
#   node the devd rule of pfcontext waits for. Only with that node a failed read is "unreadable";
#   without it there is no context disk ("absent"), which also covers a damaged disk whose label
#   cannot be read. A readable context.sh needs no label, since kern.geom.label.iso9660.enable=0
#   switches the labels off. env -i and sh -c are POSIX (env(1), sh(1)).
pfctx_ctx_policy() {
    PFCTX_CTX_POLICY="unreadable"
    # unset first: an export flag inherited from the caller's environment would pass state on.
    unset PFCTX_CTX_TEXT PFCTX_CTX_LOG_LEVEL PFCTX_CTX_TMP_FILE _pcp_out _pcp_ll _pcp_exp _pcp_got _pcp_tmp
    PFCTX_CTX_TEXT=""
    PFCTX_CTX_LOG_LEVEL=""
    PFCTX_CTX_TMP_FILE=""
    # Only a positive whole number: 0 means no limit to timeout(1).
    _pcp_to="${PFCTX_CTX_TIMEOUT:-}"
    case "$_pcp_to" in
        ''|*[!0-9]*) _pcp_to=10 ;;
        *) [ "$_pcp_to" -gt 0 ] 2>/dev/null || _pcp_to=10 ;;
    esac
    # Reading is limited as well (a disk that does not answer); no service descriptors either.
    if [ "$1" = "iso" ]; then
        if [ ! -e "$2" ]; then
            PFCTX_CTX_POLICY="absent"
            return 1
        fi
        if ! PFCTX_CTX_TEXT=$(timeout -k 2 "$_pcp_to" tar -xOf "$2" context.sh \
            2>/dev/null 4>&- 5>&- 6>&- 7>&- 8>&- 9>&-); then
            PFCTX_CTX_TEXT=""
            [ -e "${PFCTX_CONTEXT_LABEL:-/dev/iso9660/CONTEXT}" ] || PFCTX_CTX_POLICY="absent"
            return 1
        fi
    else
        [ -f "$2" ] && [ ! -L "$2" ] || return 1
        # Verify bytes read match stat size: FreeBSD cd9660 VFS returns 0 bytes with rc=0 on a truncated ISO.
        # Put GNU stat -c first: on FreeBSD -c is rejected cleanly without stdout, whereas GNU stat -f means --file-system.
        _pcp_exp=$(stat -c '%s' -- "$2" 2>/dev/null || stat -f '%z' -- "$2" 2>/dev/null)
        case "$_pcp_exp" in
            ''|*[!0-9]*) return 1 ;;
        esac
        _pcp_tmp=$(umask 077 && mktemp "${TMPDIR:-/tmp}/pfctx_pol.XXXXXX" 2>/dev/null) || return 1
        PFCTX_CTX_TMP_FILE="$_pcp_tmp"
        if ! timeout -k 2 "$_pcp_to" cat -- "$2" > "$_pcp_tmp" 2>/dev/null 4>&- 5>&- 6>&- 7>&- 8>&- 9>&-; then
            rm -f "$_pcp_tmp" 2>/dev/null || true
            PFCTX_CTX_TMP_FILE=""
            return 1
        fi
        _pcp_got=$(stat -c '%s' -- "$_pcp_tmp" 2>/dev/null || stat -f '%z' -- "$_pcp_tmp" 2>/dev/null)
        if [ "$_pcp_got" != "$_pcp_exp" ]; then
            rm -f "$_pcp_tmp" 2>/dev/null || true
            PFCTX_CTX_TMP_FILE=""
            return 1
        fi
        if ! PFCTX_CTX_TEXT=$(cat -- "$_pcp_tmp" 2>/dev/null); then
            rm -f "$_pcp_tmp" 2>/dev/null || true
            PFCTX_CTX_TMP_FILE=""
            PFCTX_CTX_TEXT=""
            return 1
        fi
        if [ "${3:-}" != "keep" ]; then
            rm -f "$_pcp_tmp" 2>/dev/null || true
            PFCTX_CTX_TMP_FILE=""
        fi
    fi
    # printf is a builtin: the text never becomes an argument of a process. The run gets none of
    # the service descriptors (4-9: run lock, config lock; as for mount), and timeout(1) stops it.
    _pcp_out=$(printf '%s\n' "$PFCTX_CTX_TEXT" \
        | timeout -k 2 "$_pcp_to" \
            env -i PATH=/sbin:/bin:/usr/sbin:/usr/bin:/usr/local/sbin:/usr/local/bin \
            /bin/sh -c "$_PFCTX_CTX_RUNNER" pfctx-policy 3>&1 >/dev/null 2>&1 4>&- 5>&- 6>&- 7>&- 8>&- 9>&-
        printf 'pfctx-policy:rc:%s\n' "$?")
    case "$_pcp_out" in
        "pfctx-policy:start
pfctx-policy:end:enabled:"*"
pfctx-policy:rc:0")
            _pcp_ll="${_pcp_out#pfctx-policy:start
pfctx-policy:end:enabled:}"
            _pcp_ll="${_pcp_ll%
pfctx-policy:rc:0}"
            case "$_pcp_ll" in
                off|error|warn|info|debug|unset|invalid)
                    PFCTX_CTX_POLICY="enabled"
                    PFCTX_CTX_LOG_LEVEL="$_pcp_ll"
                    ;;
                *)
                    PFCTX_CTX_POLICY="invalid"
                    ;;
            esac
            ;;
        "pfctx-policy:start
pfctx-policy:end:disabled:"*"
pfctx-policy:rc:0")
            _pcp_ll="${_pcp_out#pfctx-policy:start
pfctx-policy:end:disabled:}"
            _pcp_ll="${_pcp_ll%
pfctx-policy:rc:0}"
            case "$_pcp_ll" in
                off|error|warn|info|debug|unset|invalid)
                    PFCTX_CTX_POLICY="disabled"
                    PFCTX_CTX_LOG_LEVEL="$_pcp_ll"
                    ;;
                *)
                    PFCTX_CTX_POLICY="invalid"
                    ;;
            esac
            ;;
        "pfctx-policy:start"*) PFCTX_CTX_POLICY="invalid" ;;
        *) PFCTX_CTX_POLICY="unreadable" ;;
    esac
    if [ "$PFCTX_CTX_POLICY" != "enabled" ] && [ -n "${PFCTX_CTX_TMP_FILE:-}" ]; then
        rm -f "$PFCTX_CTX_TMP_FILE" 2>/dev/null || true
        PFCTX_CTX_TMP_FILE=""
    fi
    unset _pcp_out _pcp_ll _pcp_exp _pcp_got _pcp_tmp
    [ "$PFCTX_CTX_POLICY" = "enabled" ]
}

# Return current UNIX epoch seconds, honoring numeric PFCTX_NOW_EPOCH override for deterministic tests.
# Args: none. Output: integer epoch seconds on stdout. Returns: 0.
pfctx_now_epoch() {
    case "${PFCTX_NOW_EPOCH:-}" in
        ''|*[!0-9]*) date +%s 2>/dev/null || echo 0 ;;
        *) printf '%s' "$PFCTX_NOW_EPOCH" ;;
    esac
}

# Record failure classification (TRANSIENT or PERMANENT) and machine-readable reason for queue retries.
# PERMANENT is sticky within a run so a later generic handler never downgrades a hard failure to TRANSIENT.
# Args: $1 - class (TRANSIENT|PERMANENT), $2 - short snake_case reason. Returns: 0.
# Side effects: sets and exports PFCTX_ERROR_CLASS and PFCTX_ERROR_REASON.
pfctx_set_error_class() {
    _psec_cls="${1:-TRANSIENT}"
    _psec_rsn=$(printf '%s' "${2:-unknown_error}" | tr -d '\r\n\t' | tr ' ' '_')
    if [ "${PFCTX_ERROR_CLASS:-}" = "PERMANENT" ] && [ "$_psec_cls" != "PERMANENT" ]; then
        return 0
    fi
    case "$_psec_cls" in
        PERMANENT|TRANSIENT) PFCTX_ERROR_CLASS="$_psec_cls" ;;
        *) PFCTX_ERROR_CLASS="TRANSIENT" ;;
    esac
    PFCTX_ERROR_REASON="$_psec_rsn"
    export PFCTX_ERROR_CLASS PFCTX_ERROR_REASON
    return 0
}

# Validate and prepare the event queue directory with strict 0700 permissions and current-UID ownership.
# Symlinks are always rejected to prevent queue redirection attacks.
# Args: $1 - event directory path. Returns: 0 on valid/prepared dir, 1 on security or creation error.
pfctx_event_dir_prepare() {
    _ped_dir="$1"
    [ -n "$_ped_dir" ] || return 1
    [ ! -L "$_ped_dir" ] || return 1
    if [ ! -e "$_ped_dir" ]; then
        ( umask 077 && mkdir -p "$_ped_dir" ) 2>/dev/null || return 1
    fi
    [ -d "$_ped_dir" ] && [ ! -L "$_ped_dir" ] || return 1
    chmod 0700 "$_ped_dir" 2>/dev/null || return 1
    _ped_my_uid=$(id -u 2>/dev/null || echo "")
    _ped_ug=$(pfctx_file_ug "$_ped_dir" 2>/dev/null || echo "")
    if [ -n "$_ped_my_uid" ] && [ -n "$_ped_ug" ]; then
        [ "${_ped_ug%%:*}" = "$_ped_my_uid" ] || return 1
    fi
    return 0
}

# Read the first value for <key>=<value> from an event metadata file (no external subprocesses).
# Args: $1 - file path, $2 - key name. Output: field value on stdout (empty if absent). Returns: 0.
pfctx_event_read_field() {
    _perf_file="$1"
    _perf_key="$2"
    [ -r "$_perf_file" ] || return 0
    _perf_prefix="${_perf_key}="
    while IFS= read -r _perf_line || [ -n "$_perf_line" ]; do
        case "$_perf_line" in
            "${_perf_prefix}"*)
                printf '%s\n' "${_perf_line#"$_perf_prefix"}"
                return 0
                ;;
        esac
    done 2>/dev/null < "$_perf_file" || true
    return 0
}

# Returns 0 while this apply intent has a future retry.
# Args: apply marker, event directory, current epoch.
pfctx_apply_pending_delayed() {
    _pad_marker="$1"; _pad_dir="$2"; _pad_now="$3"
    [ -f "$_pad_marker" ] && [ ! -L "$_pad_marker" ] || return 1
    _pad_run=$(pfctx_event_read_field "$_pad_marker" run_id)
    [ -n "$_pad_run" ] || return 1
    for _pad_file in "$_pad_dir"/retry.*; do
        [ -f "$_pad_file" ] || continue
        _pad_run_id=$(pfctx_event_read_field "$_pad_file" run_id)
        _pad_origin=$(pfctx_event_read_field "$_pad_file" apply_run_id)
        { [ "$_pad_run" = "$_pad_run_id" ] || [ "$_pad_run" = "$_pad_origin" ]; } || continue
        _pad_due=$(pfctx_event_read_field "$_pad_file" next_retry_at)
        case "$_pad_due" in ''|*[!0-9]*) continue ;; esac
        [ "$_pad_due" -gt "$_pad_now" ] && return 0
    done
    return 1
}

# Atomically write content string $3 to exact target file path $2 inside directory $1 using 077 mktemp + mv.
# Args: $1 - directory, $2 - destination path, $3 - multi-line payload. Returns: 0 on success, 1 on failure.
pfctx_event_write_atomic() {
    _pew_dir="$1"
    _pew_dst="$2"
    _pew_body="$3"
    _pew_tmp=$(umask 077 && mktemp "$_pew_dir/.tmp.$$.XXXXXX" 2>/dev/null) || return 1
    if ! printf '%s\n' "$_pew_body" > "$_pew_tmp" 2>/dev/null; then
        rm -f "$_pew_tmp" 2>/dev/null || true
        return 1
    fi
    if mv -f "$_pew_tmp" "$_pew_dst" 2>/dev/null; then
        return 0
    fi
    rm -f "$_pew_tmp" 2>/dev/null || true
    return 1
}

# Persist the service apply intent for a specific XML checksum before commit or reload.
# Args: $1 marker path, $2 config hash, $3 reload-all flag, $4 interface flag,
# $5 optional SSH input hash, $6 optional previous SSH XML hash.
# Returns: 0 after an atomic write; 1 on unsafe path or failure. Side effect: replaces marker.
pfctx_apply_pending_write() {
    _pap_path="${1:-}"
    _pap_hash="${2:-}"
    _pap_all="${3:-NO}"
    _pap_iface="${4:-NO}"
    [ -n "$_pap_path" ] && [ -n "$_pap_hash" ] || return 1
    [ ! -L "$_pap_path" ] && { [ ! -e "$_pap_path" ] || [ -f "$_pap_path" ]; } || return 1
    _pap_dir=$(dirname -- "$_pap_path")
    [ -d "$_pap_dir" ] && [ ! -L "$_pap_dir" ] || return 1
    _pap_body=$(printf 'pending=1\nreload_all=%s\nreload_iface=%s\nconfig_hash=%s\nrun_id=%s\ncreated_at=%s' \
        "$_pap_all" "$_pap_iface" "$_pap_hash" "${PFCTX_RUN_ID:-0}" "$(pfctx_now_epoch)")
    if [ -n "${5:-}" ]; then
        _pap_body=$(printf '%s\nssh_key_hash=%s\nssh_base_hash=%s' "$_pap_body" "$5" "$6")
    fi
    pfctx_event_write_atomic "$_pap_dir" "$_pap_path" "$_pap_body" || return 1
    if command -v fsync >/dev/null 2>&1; then
        fsync "$_pap_path" 2>/dev/null || true
        fsync "$_pap_dir" 2>/dev/null || true
    fi
    return 0
}

# Internal helper: atomically create a uniquely named file `<dir>/<prefix>.<ts>.<pid>.<seq>` without clobbering.
# Args: $1 - dir, $2 - prefix (ev/retry/failed), $3 - body text.
# Output: created file path on stdout. Returns: 0 on success, 1 on error.
_pfctx_event_unique_write() {
    _peu_dir="$1"
    _peu_pfx="$2"
    _peu_body="$3"
    pfctx_event_dir_prepare "$_peu_dir" || return 1
    _peu_tmp=$(umask 077 && mktemp "$_peu_dir/.tmp.$$.XXXXXX" 2>/dev/null) || return 1
    if ! printf '%s\n' "$_peu_body" > "$_peu_tmp" 2>/dev/null; then
        rm -f "$_peu_tmp" 2>/dev/null || true
        return 1
    fi
    _peu_ts=$(date +%Y%m%d%H%M%S 2>/dev/null || echo "0")
    _peu_seq=0
    while :; do
        _peu_dst="$_peu_dir/${_peu_pfx}.${_peu_ts}.$$.${_peu_seq}"
        if [ ! -e "$_peu_dst" ]; then
            if mv -n "$_peu_tmp" "$_peu_dst" 2>/dev/null || mv -f "$_peu_tmp" "$_peu_dst" 2>/dev/null; then
                if [ ! -e "$_peu_tmp" ] && [ -e "$_peu_dst" ]; then
                    printf '%s' "$_peu_dst"
                    return 0
                fi
            fi
        fi
        _peu_seq=$((_peu_seq + 1))
        if [ "$_peu_seq" -gt 1000 ]; then
            rm -f "$_peu_tmp" 2>/dev/null || true
            return 1
        fi
    done
}

# Atomically enqueue a deferred event file in <event_dir> when another ContextOnly run holds the lock.
# Args:
#   $1 - event directory path
#   $2 - event type (e.g. cdrom, ifattach, ifdetach, manual)
#   $3 - source PID
# Output: path of the created ev.* file on stdout (on success).
# Returns: 0 on success, 1 on failure. Side effects: prepares 0700 event directory and creates ev.* file.
pfctx_enqueue_event() {
    _pq_dir="$1"
    _pq_type="$2"
    _pq_pid="$3"
    _pq_now=$(pfctx_now_epoch)
    _pq_body=$(printf 'state=PENDING\ntype=%s\npid=%s\ncreated_at=%s\nattempts=0\nnext_retry_at=0' "$_pq_type" "$_pq_pid" "$_pq_now")
    _pfctx_event_unique_write "$_pq_dir" "ev" "$_pq_body"
}

# Check without mutating whether <event_dir> has any actionable event ready to process now.
# Considers <ns>ev.*, unclaimed <ns>inflight.* orphans, and <ns>retry.* with next_retry_at <= now_epoch.
# Never treats <ns>failed.* (PERMANENT_FAILED) or future <ns>retry.* (backoff pending) as actionable.
# Args:
#   $1 - event directory path
#   $2 - current UNIX epoch (optional; defaults to pfctx_now_epoch)
#   $3 - space-separated list of inflight.* paths owned by the active run (optional)
#   $4 - optional filename namespace prefix (e.g. "resize." for ResizeZfs; default "")
# Output: "pending_ev" | "inflight_orphan" | "retry_due" on stdout if actionable.
# Returns: 0 if actionable work exists, 1 otherwise.
pfctx_queue_scan_actionable() {
    _pqs_dir="$1"
    _pqs_now="${2:-}"
    _pqs_excl="${3:-}"
    _pqs_ns="${4:-}"
    [ -n "$_pqs_now" ] || _pqs_now=$(pfctx_now_epoch)
    [ -d "$_pqs_dir" ] && [ ! -L "$_pqs_dir" ] || return 1

    for _pqs_f in "$_pqs_dir/${_pqs_ns}"ev.*; do
        if [ -f "$_pqs_f" ]; then
            printf 'pending_ev'
            return 0
        fi
    done
    for _pqs_f in "$_pqs_dir/${_pqs_ns}"inflight.*; do
        [ -f "$_pqs_f" ] || continue
        case " ${_pqs_excl} " in
            *" ${_pqs_f} "*) continue ;;
        esac
        printf 'inflight_orphan'
        return 0
    done
    for _pqs_f in "$_pqs_dir/${_pqs_ns}"retry.*; do
        [ -f "$_pqs_f" ] || continue
        _pqs_nra=$(pfctx_event_read_field "$_pqs_f" "next_retry_at")
        case "$_pqs_nra" in
            ''|*[!0-9]*) _pqs_nra=0 ;;
        esac
        if [ "$_pqs_nra" -le "$_pqs_now" ]; then
            printf 'retry_due'
            return 0
        fi
    done
    return 1
}

# Internal helper: find the highest numeric `attempts` counter across space-separated event files.
# Args: $1 - space-separated list of file paths. Output: non-negative integer on stdout. Returns: 0.
_pfctx_event_max_attempts() {
    _pma_max=0
    for _pma_f in $1; do
        [ -r "$_pma_f" ] || continue
        _pma_a=$(pfctx_event_read_field "$_pma_f" "attempts")
        case "$_pma_a" in
            ''|*[!0-9]*) _pma_a=0 ;;
        esac
        [ "$_pma_a" -gt "$_pma_max" ] && _pma_max="$_pma_a"
    done
    printf '%s' "$_pma_max"
}

# Transition a failed run's claimed events (or create a direct failure record) into PERMANENT_FAILED (<ns>failed.*).
# Retains at most the 5 newest <ns>failed.* diagnostic files and deletes superseded claimed inflight.* files.
# Args: $1 - dir, $2 - claimed list, $3 - event type, $4 - error reason, $5 - attempts (0/empty computes max+1),
#       $6 - optional epoch, $7 - optional namespace prefix (e.g. "resize.").
# Output: created failed.* path on stdout; sets _pfctx_tr_state="PERMANENT_FAILED" and _pfctx_tr_file. Returns: 0 on success, 1 on error.
pfctx_event_transition_permanent() {
    _ptp_dir="$1"
    _ptp_claimed="$2"
    _ptp_type="${3:-manual}"
    _ptp_reason="${4:-permanent_error}"
    _ptp_att="${5:-}"
    _ptp_now="${6:-}"
    _ptp_ns="${7:-}"
    _ptp_apply_run=""
    if [ -z "$_ptp_ns" ] && [ -n "${PFCTX_APPLY_PENDING_FILE:-}" ]; then
        _ptp_apply_run=$(pfctx_event_read_field "$PFCTX_APPLY_PENDING_FILE" run_id)
    fi
    [ -n "$_ptp_now" ] || _ptp_now=$(pfctx_now_epoch)
    case "$_ptp_att" in
        ''|0|*[!0-9]*) _ptp_att=$(($(_pfctx_event_max_attempts "$_ptp_claimed") + 1)) ;;
    esac

    _ptp_body=$(printf 'state=PERMANENT_FAILED\ntype=%s\npid=%s\nattempts=%s\nfailed_at=%s\nerror_class=PERMANENT\nerror_reason=%s\nrun_id=%s\napply_run_id=%s' \
        "$_ptp_type" "$$" "$_ptp_att" "$_ptp_now" "$_ptp_reason" "${PFCTX_RUN_ID:-$$}" "$_ptp_apply_run")
    _ptp_dst=""
    _ptp_dst=$(_pfctx_event_unique_write "$_ptp_dir" "${_ptp_ns}failed" "$_ptp_body") || return 1

    # Remove superseded inflight/retry files ONLY after the failed.* record is safely on disk.
    for _ptp_cf in $_ptp_claimed; do
        [ "$_ptp_cf" = "$_ptp_dst" ] && continue
        rm -f "$_ptp_cf" 2>/dev/null || true
    done

    # The glob orders the timestamped names oldest first and preserves each path.
    set -- "$_ptp_dir/${_ptp_ns}failed."*
    while [ "$#" -gt 5 ]; do
        rm -f "$1" 2>/dev/null || true
        shift
    done

    _pfctx_tr_state="PERMANENT_FAILED"
    _pfctx_tr_file="$_ptp_dst"
    printf '%s' "$_ptp_dst"
    return 0
}

# Transition a transiently failed run's claimed events (or create a direct retry record) into RETRY_PENDING (<ns>retry.*).
# Promotes automatically to PERMANENT_FAILED via pfctx_event_transition_permanent once attempts >= max_retries.
# Args:
#   $1 - event dir, $2 - claimed list, $3 - event type, $4 - error reason,
#   $5 - max_retries, $6 - base_delay (sec), $7 - max_delay (sec), $8 - optional epoch,
#   $9 - optional namespace prefix.
# Output: created retry.* or failed.* path on stdout; sets _pfctx_tr_state and _pfctx_tr_file. Returns: 0 on success, 1 on error.
pfctx_event_transition_retry() {
    _ptr_dir="$1"
    _ptr_claimed="$2"
    _ptr_type="${3:-manual}"
    _ptr_reason="${4:-transient_error}"
    _ptr_max_ret="${5:-5}"
    _ptr_base="${6:-60}"
    _ptr_cap="${7:-300}"
    _ptr_now="${8:-}"
    _ptr_ns="${9:-}"
    _ptr_apply_run=""
    if [ -z "$_ptr_ns" ] && [ -n "${PFCTX_APPLY_PENDING_FILE:-}" ]; then
        _ptr_apply_run=$(pfctx_event_read_field "$PFCTX_APPLY_PENDING_FILE" run_id)
    fi
    [ -n "$_ptr_now" ] || _ptr_now=$(pfctx_now_epoch)

    case "$_ptr_max_ret" in ''|*[!0-9]*) _ptr_max_ret=5 ;; esac
    case "$_ptr_base" in ''|*[!0-9]*) _ptr_base=60 ;; esac
    case "$_ptr_cap" in ''|*[!0-9]*) _ptr_cap=300 ;; esac
    [ "$_ptr_max_ret" -ge 1 ] || _ptr_max_ret=1

    _ptr_max_att=$(_pfctx_event_max_attempts "$_ptr_claimed")
    _ptr_new_att=$((_ptr_max_att + 1))

    if [ "$_ptr_new_att" -ge "$_ptr_max_ret" ]; then
        pfctx_event_transition_permanent "$_ptr_dir" "$_ptr_claimed" "$_ptr_type" "max_retries_exceeded:${_ptr_reason}" "$_ptr_new_att" "$_ptr_now" "$_ptr_ns"
        return $?
    fi

    _ptr_delay=$((_ptr_base * _ptr_new_att))
    [ "$_ptr_delay" -gt "$_ptr_cap" ] && _ptr_delay="$_ptr_cap"
    _ptr_next=$((_ptr_now + _ptr_delay))

    _ptr_body=$(printf 'state=RETRY_PENDING\ntype=%s\npid=%s\nattempts=%s\nnext_retry_at=%s\nlast_error_class=TRANSIENT\nlast_error_reason=%s\nupdated_at=%s\nrun_id=%s\napply_run_id=%s' \
        "$_ptr_type" "$$" "$_ptr_new_att" "$_ptr_next" "$_ptr_reason" "$_ptr_now" "${PFCTX_RUN_ID:-$$}" "$_ptr_apply_run")
    _ptr_dst=""
    _ptr_dst=$(_pfctx_event_unique_write "$_ptr_dir" "${_ptr_ns}retry" "$_ptr_body") || return 1

    # Remove superseded inflight/retry files ONLY after retry.* is safely persisted on disk.
    for _ptr_cf in $_ptr_claimed; do
        [ "$_ptr_cf" = "$_ptr_dst" ] && continue
        rm -f "$_ptr_cf" 2>/dev/null || true
    done

    _pfctx_tr_state="RETRY_PENDING"
    _pfctx_tr_file="$_ptr_dst"
    printf '%s' "$_ptr_dst"
    return 0
}

# Remove stale PERMANENT_FAILED files. A clean run acknowledges only retries it claimed.
# Args: $1 - event directory, $2 - optional namespace, $3 - explicit cutoff to also remove older retries.
# Output: number of removed files. Returns: 0.
pfctx_event_clear_resolved() {
    _pcr_dir="$1"
    _pcr_ns="${2:-}"
    _pcr_cutoff="${3:-}"
    _pcr_cnt=0
    if [ -d "$_pcr_dir" ] && [ ! -L "$_pcr_dir" ]; then
        for _pcr_f in "$_pcr_dir/${_pcr_ns}"failed.*; do
            [ -f "$_pcr_f" ] || continue
            if rm -f "$_pcr_f" 2>/dev/null; then
                _pcr_cnt=$((_pcr_cnt + 1))
            fi
        done
        for _pcr_f in "$_pcr_dir/${_pcr_ns}"retry.*; do
            [ -n "$_pcr_cutoff" ] || break
            [ -f "$_pcr_f" ] || continue
            _pcr_uat=$(pfctx_event_read_field "$_pcr_f" "updated_at")
            case "$_pcr_uat" in
                ''|*[!0-9]*) _pcr_uat=0 ;;
            esac
            [ "$_pcr_uat" -lt "$_pcr_cutoff" ] || continue
            if rm -f "$_pcr_f" 2>/dev/null; then
                _pcr_cnt=$((_pcr_cnt + 1))
            fi
        done
    fi
    printf '%s' "$_pcr_cnt"
    return 0
}

# Query pf(4) firewall operational state via `pfctl -s info`.
# Rejects non-zero exit codes, empty/unparseable output, or ambiguous Enabled+Disabled output.
# Args: none. Output: "ENABLED" or "DISABLED" on stdout. Returns: 0 on valid state, 1 on error.
pfctx_pf_status() {
    _pps_out=""
    _pps_rc=0
    _pps_out=$(pfctl -s info 9>&- 2>/dev/null) || _pps_rc=$?
    [ "$_pps_rc" -eq 0 ] || return 1
    [ -n "$_pps_out" ] || return 1
    _pps_en=0
    _pps_dis=0
    printf '%s\n' "$_pps_out" | grep -Eiq '^[[:space:]]*Status:[[:space:]]*Enabled([[:space:]]|$)' && _pps_en=1
    printf '%s\n' "$_pps_out" | grep -Eiq '^[[:space:]]*Status:[[:space:]]*Disabled([[:space:]]|$)' && _pps_dis=1
    if [ "$_pps_en" -eq 1 ] && [ "$_pps_dis" -eq 0 ]; then
        printf 'ENABLED'
        return 0
    elif [ "$_pps_dis" -eq 1 ] && [ "$_pps_en" -eq 0 ]; then
        printf 'DISABLED'
        return 0
    fi
    return 1
}

# Toggle pf(4) firewall to desired state ("DISABLED" or "ENABLED") and verify actual post-state.
# Args: $1 - desired state ("DISABLED" or "ENABLED").
# Side effects: sets _pfctx_pf_last_rc and _pfctx_pf_last_state; suppresses raw pfctl stdout/stderr.
# Returns: 0 ONLY when pfctl command exited 0 AND pfctx_pf_status confirms desired state; 1 otherwise.
pfctx_pf_set_state() {
    _ppst_want="$1"
    _pfctx_pf_last_rc=1
    _pfctx_pf_last_state="UNKNOWN"
    case "$_ppst_want" in
        DISABLED) _ppst_flag="-d" ;;
        ENABLED)  _ppst_flag="-e" ;;
        *)        return 1 ;;
    esac
    _ppst_rc=0
    pfctl "$_ppst_flag" 9>&- >/dev/null 2>&1 || _ppst_rc=$?
    _pfctx_pf_last_rc="$_ppst_rc"
    _pfctx_pf_last_state=$(pfctx_pf_status 2>/dev/null) || _pfctx_pf_last_state="UNKNOWN"
    [ "$_ppst_rc" -eq 0 ] && [ "$_pfctx_pf_last_state" = "$_ppst_want" ]
}

# Atomically ensure PF disable marker PID file $1 exists as a regular non-symlink file.
# Args: $1 - PID file path.
# Returns: 0 if created, 2 if already present as regular file (idempotent no-op), 1 on symlink/error.
pfctx_pf_pid_ensure() {
    _pppe_file="$1"
    [ -n "$_pppe_file" ] || return 1
    [ ! -L "$_pppe_file" ] || return 1
    if [ -e "$_pppe_file" ]; then
        [ -f "$_pppe_file" ] && return 2
        return 1
    fi
    _pppe_dir=$(dirname -- "$_pppe_file")
    [ -d "$_pppe_dir" ] || return 1
    _pppe_tmp=$(umask 077 && mktemp "${_pppe_dir}/.pfctlcontext.pid.XXXXXX" 2>/dev/null) || return 1
    if ! printf '%s\n' "$$" > "$_pppe_tmp" 2>/dev/null; then
        rm -f "$_pppe_tmp" 2>/dev/null || true
        return 1
    fi
    if [ -L "$_pppe_file" ] || ! mv -f "$_pppe_tmp" "$_pppe_file" 2>/dev/null; then
        rm -f "$_pppe_tmp" 2>/dev/null || true
        return 1
    fi
    [ -f "$_pppe_file" ] && [ ! -L "$_pppe_file" ]
}

# Safely remove PF disable marker PID file $1 (refusing directories, verifying removal).
# Args: $1 - PID file path.
# Returns: 0 if removed, 2 if already absent, 1 if directory or removal failed.
pfctx_pf_pid_remove() {
    _pppr_file="$1"
    [ -n "$_pppr_file" ] || return 1
    if [ ! -e "$_pppr_file" ] && [ ! -L "$_pppr_file" ]; then
        return 2
    fi
    if [ -d "$_pppr_file" ] && [ ! -L "$_pppr_file" ]; then
        return 1
    fi
    rm -f "$_pppr_file" 2>/dev/null || return 1
    [ ! -e "$_pppr_file" ] && [ ! -L "$_pppr_file" ]
}

# Read the pfcontext package version from VERSION file (or $PFCTX_VERSION override).
# Args: $1 - optional directory hint (checked as $1/VERSION and $1/../VERSION).
# Output: trimmed version string on stdout ("unknown" if unreadable). Returns: 0.
pfctx_read_version() {
    _prv_hint="${1:-}"
    if [ -n "${PFCTX_VERSION:-}" ]; then
        printf '%s' "$PFCTX_VERSION"
        return 0
    fi
    _prv_val=""
    if [ -n "$_prv_hint" ]; then
        for _prv_f in "${_prv_hint}/VERSION" "${_prv_hint}/../VERSION"; do
            if [ -r "$_prv_f" ]; then
                _prv_val=$(tr -d '[:space:]' < "$_prv_f" 2>/dev/null || echo "")
                [ -n "$_prv_val" ] && { printf '%s' "$_prv_val"; return 0; }
            fi
        done
    fi
    for _prv_f in "/etc/context.d/VERSION" "./etc/context.d/VERSION"; do
        if [ -r "$_prv_f" ]; then
            _prv_val=$(tr -d '[:space:]' < "$_prv_f" 2>/dev/null || echo "")
            [ -n "$_prv_val" ] && { printf '%s' "$_prv_val"; return 0; }
        fi
    done
    printf 'unknown'
    return 0
}

# Collapse multiline log text to one line and redact confidential data (bcrypt hashes,
# private keys, OpenSSH public key blobs, inline PASSWORD*/bcrypt-hash/authorizedkeys values).
# Args: $1 - message string. Output: sanitized single-line message on stdout. Returns: 0.
pfctx_log_sanitize() {
    _pls_raw="${1:-}"
    [ -n "$_pls_raw" ] || return 0
    # Fast path (0 forks): only for single-line messages without any control char (LF/CR/TAB)
    # and without any trigger substring of the 9 redaction regexes below (conservative
    # case-insensitive superset); on any doubt, fall through to the full tr + sed -E pipeline.
    case "$_pls_raw" in
        *[[:cntrl:]]* \
        |*\$2* \
        |*[pP][rR][iI][vV][aA][tT][eE]* \
        |*[sS][sS][hH]-* \
        |*[eE][cC][dD][sS][aA]-[sS][hH][aA]2-* \
        |*[sS][kK]-* \
        |*[pP][aA][sS][sS][wW][oO][rR][dD]* \
        |*[bB][cC][rR][yY][pP][tT]-[hH][aA][sS][hH]* \
        |*[aA][uU][tT][hH][oO][rR][iI][zZ][eE][dD][kK][eE][yY][sS]*)
            ;;
        *)
            printf '%s\n' "$_pls_raw"
            return 0
            ;;
    esac
    _pls_in=$(printf '%s' "$_pls_raw" | tr '\r\n' '  ')
    [ -n "$_pls_in" ] || return 0
    # shellcheck disable=SC2016 # sed needs literal dollar signs in the bcrypt pattern.
    printf '%s\n' "$_pls_in" | sed -E \
        -e 's/\$2[abyx]\$[0-9][0-9]\$[A-Za-z0-9.\/]{10,}/[REDACTED_HASH]/g' \
        -e 's/-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----.*-----END [A-Z0-9 ]*PRIVATE KEY-----/[REDACTED_PRIVATE_KEY]/g' \
        -e 's/-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----.*/[REDACTED_PRIVATE_KEY]/g' \
        -e 's/((ssh-|ecdsa-sha2-|sk-)[A-Za-z0-9@._-]+)[[:space:]]+[A-Za-z0-9+\/=]{16,}/\1 [REDACTED_SSH_KEY]/g' \
        -e 's/(^|[[:space:](,;:])(PASSWORD|PASSWORD_ROOT|bcrypt-hash|authorizedkeys)="[^"]*"/\1\2="[REDACTED]"/g' \
        -e "s/(^|[[:space:](,;:])(PASSWORD|PASSWORD_ROOT|bcrypt-hash|authorizedkeys)='[^']*'/\\1\\2='[REDACTED]'/g" \
        -e 's/(^|[[:space:](,;:])(PASSWORD|PASSWORD_ROOT|bcrypt-hash|authorizedkeys)=[^"'"'"'[:space:],;)]+/\1\2=[REDACTED]/g' \
        -e 's/<bcrypt-hash>[^<]*<\/bcrypt-hash>/<bcrypt-hash>[REDACTED]<\/bcrypt-hash>/g' \
        -e 's/<authorizedkeys>[^<]*<\/authorizedkeys>/<authorizedkeys>[REDACTED]<\/authorizedkeys>/g'
}

# Read the persisted log level file using shell builtins only (zero external processes, no cache).
# Accepts only a regular non-symlink file containing one single line with one of OFF|ERROR|WARN|INFO|DEBUG.
# Rejects symlinks, directories, FIFOs (never opens non-regular paths) and malformed/multiline content.
# Shell builtins ignore embedded NUL bytes; an external check would violate zero-process-per-write,
# and only root-owned pfcontext writes this file in /etc/context.d.
# Args: none (reads ${PFCTX_LOGLEVEL_FILE:-/etc/context.d/loglevel}).
# Outputs: sets _plr_val on success (empty on failure). Returns: 0 if valid, 1 otherwise.
_pfctx_loglevel_read() {
    _plr_val=""
    _plr_f="${PFCTX_LOGLEVEL_FILE:-/etc/context.d/loglevel}"
    [ -n "$_plr_f" ] && [ ! -L "$_plr_f" ] && [ -f "$_plr_f" ] && [ -r "$_plr_f" ] || return 1
    _plr_l1=""
    _plr_l2=""
    _plr_ok=0
    if {
        if IFS= read -r _plr_l1 || [ -n "$_plr_l1" ]; then
            if ! IFS= read -r _plr_l2 && [ -z "$_plr_l2" ]; then
                _plr_ok=1
            fi
        fi
    } < "$_plr_f" 2>/dev/null; then
        :
    fi
    [ "$_plr_ok" -eq 1 ] || return 1
    case "$_plr_l1" in
        OFF|ERROR|WARN|INFO|DEBUG)
            _plr_val="$_plr_l1"
            return 0
            ;;
    esac
    return 1
}

# Apply the classified context log level to this process only (never modifies the saved file).
# Used by ContextOnly (after post-source PF_CONTEXT re-check) and iface-remap.sh.
# Args: $1 - PFCTX_CTX_POLICY (enabled|disabled|invalid|absent|unreadable),
#       $2 - PFCTX_CTX_LOG_LEVEL (off|error|warn|info|debug|unset|invalid|"").
# Side effects: sets non-exported _pfctx_log_level when policy is enabled or disabled. Returns: 0.
pfctx_loglevel_apply_inproc() {
    case "${1:-}" in
        enabled)
            case "${2:-}" in
                off)   _pfctx_log_level="OFF" ;;
                error) _pfctx_log_level="ERROR" ;;
                warn)  _pfctx_log_level="WARN" ;;
                info)  _pfctx_log_level="INFO" ;;
                debug) _pfctx_log_level="DEBUG" ;;
                unset) _pfctx_log_level="DEFAULT" ;;
                *)     _pfctx_log_level="INFO" ;;
            esac
            ;;
        disabled)
            _pfctx_log_level="DEFAULT"
            ;;
        *)
            ;;
    esac
    return 0
}

# Atomically save a valid uppercase log level to ${PFCTX_LOGLEVEL_FILE:-/etc/context.d/loglevel} (mode 0644).
# Leaves matching regular files untouched (0 forks, mode not re-checked); refuses non-regular targets untouched.
# Args: $1 - uppercase level (OFF|ERROR|WARN|INFO|DEBUG).
# Returns: 0 on success or already matching, 1 on invalid target or write error.
pfctx_loglevel_save() {
    _pls_want="${1:-}"
    case "$_pls_want" in
        OFF|ERROR|WARN|INFO|DEBUG) ;;
        *) return 1 ;;
    esac
    _pls_f="${PFCTX_LOGLEVEL_FILE:-/etc/context.d/loglevel}"
    [ -n "$_pls_f" ] || return 1
    if [ -L "$_pls_f" ] || { [ -e "$_pls_f" ] && [ ! -f "$_pls_f" ]; }; then
        return 1
    fi
    if _pfctx_loglevel_read && [ "$_plr_val" = "$_pls_want" ]; then
        return 0
    fi
    _pls_dir=$(dirname -- "$_pls_f" 2>/dev/null) || return 1
    [ -d "$_pls_dir" ] && [ ! -L "$_pls_dir" ] || return 1
    _pls_tmp=$(umask 022 && mktemp "${_pls_dir}/.loglevel.$$.XXXXXX" 2>/dev/null) || return 1
    if ! printf '%s\n' "$_pls_want" > "$_pls_tmp" 2>/dev/null \
        || ! chmod 0644 "$_pls_tmp" 2>/dev/null \
        || [ -L "$_pls_f" ] || { [ -e "$_pls_f" ] && [ ! -f "$_pls_f" ]; } \
        || ! mv -f "$_pls_tmp" "$_pls_f" 2>/dev/null; then
        rm -f "$_pls_tmp" 2>/dev/null || true
        return 1
    fi
    return 0
}

# Remove ${PFCTX_LOGLEVEL_FILE:-/etc/context.d/loglevel} if it is a regular non-symlink file.
# Already absent -> returns 0 with 0 external processes; non-regular target -> untouched and returns 1.
# Args: none. Returns: 0 if absent or removed, 1 on non-regular target or removal failure.
pfctx_loglevel_remove() {
    _plrm_f="${PFCTX_LOGLEVEL_FILE:-/etc/context.d/loglevel}"
    [ -n "$_plrm_f" ] || return 1
    if [ ! -e "$_plrm_f" ] && [ ! -L "$_plrm_f" ]; then
        return 0
    fi
    if [ -L "$_plrm_f" ] || [ ! -f "$_plrm_f" ]; then
        return 1
    fi
    rm -f "$_plrm_f" 2>/dev/null && [ ! -e "$_plrm_f" ] && [ ! -L "$_plrm_f" ]
}

# Format, redact and append one structured log record without level filtering.
# Used by pfctx_log after passing the level filter and by ContextOnly for unfiltered loglevel I/O warnings.
# Args: $1 - level (INFO|WARN|ERROR|DEBUG), $2 - module name, $3 - result, $4 - rc, $5... - message. Returns: 0.
_pfctx_log_emit() {
    _pl_lvl="${1:-INFO}"
    case "$_pl_lvl" in
        INFO|WARN|ERROR|DEBUG) ;;
        WARNING) _pl_lvl="WARN" ;;
        *) _pl_lvl="INFO" ;;
    esac
    _pl_mod="${2:-pfcontext}"
    _pl_res="${3:-OK}"
    case "$_pl_res" in
        OK|CHANGED|UNCHANGED|SKIPPED|ERROR|PARTIAL|RECOVERED|DEFERRED) ;;
        *) _pl_res="OK" ;;
    esac
    _pl_rc="${4:-0}"
    case "$_pl_rc" in
        ''|*[!0-9]*) _pl_rc=0 ;;
    esac
    shift 4 2>/dev/null || true

    _pl_ver="${PFCTX_VERSION:-}"
    if [ -z "$_pl_ver" ]; then
        _pl_ver=$(pfctx_read_version "${PFCTX_MODULES_DIR:-/etc/context.d/modules}")
    fi
    _pl_run="${PFCTX_RUN_ID:-standalone.$$}"
    _pl_raw_src="${PFCTX_EVENT_TYPE:-manual}"
    case "$_pl_raw_src" in
        ''|*[!A-Za-z0-9_.-]*|_*|*_|*__*)
            _pl_src=$(printf '%s' "$_pl_raw_src" | tr -cs 'A-Za-z0-9_.-' '_' | sed -e 's/^_//' -e 's/_$//')
            ;;
        *)
            _pl_src="$_pl_raw_src"
            ;;
    esac
    [ -n "$_pl_src" ] || _pl_src="manual"
    _pl_ts=$(date '+%Y-%m-%d %H:%M:%S' 2>/dev/null || echo '1970-01-01 00:00:00')
    _pl_target="${LOG:-${PFCTX_LOG:-/var/log/context.log}}"
    _pl_msg=$(pfctx_log_sanitize "$*")

    printf '%s [%s] [pfcontext:%s] [PID:%s] [RUN:%s] [SRC:%s] [%s] [RES:%s] [RC:%s] %s\n' \
        "$_pl_ts" "$_pl_lvl" "$_pl_ver" "$$" "$_pl_run" "$_pl_src" "$_pl_mod" "$_pl_res" "$_pl_rc" "$_pl_msg" \
        >> "$_pl_target" 2>/dev/null || true
    return 0
}

# Write a unified, redacted, single-line structured log record to ${LOG:-${PFCTX_LOG:-/var/log/context.log}}.
# Format: YYYY-MM-DD HH:MM:SS [LEVEL] [pfcontext:VER] [PID:$$] [RUN:RUN_ID] [SRC:SRC] [MODULE] [RES:RESULT] [RC:CODE] message
# Effective level priority (checked with shell builtins only; filtered records launch zero processes):
#   1) in-process accepted context level (_pfctx_log_level, set by ContextOnly / iface-remap.sh);
#   2) saved file ${PFCTX_LOGLEVEL_FILE:-/etc/context.d/loglevel} (read on every call, no cache);
#   3) default: DEBUG when PFCTX_LOG_DEBUG=1, otherwise INFO.
# Args: $1 - level (INFO|WARN|ERROR|DEBUG), $2 - module name, $3 - result (OK|CHANGED|UNCHANGED|SKIPPED|ERROR|PARTIAL|RECOVERED|DEFERRED),
#       $4 - numeric return code, $5... - message text. Returns: 0.
pfctx_log() {
    _pl_lvl="${1:-INFO}"
    case "$_pl_lvl" in
        INFO|WARN|ERROR|DEBUG) ;;
        WARNING) _pl_lvl="WARN" ;;
        *) _pl_lvl="INFO" ;;
    esac
    case "${_pfctx_log_level:-}" in
        OFF|ERROR|WARN|INFO|DEBUG)
            _pl_eff="$_pfctx_log_level"
            ;;
        DEFAULT)
            if [ "${PFCTX_LOG_DEBUG:-0}" = "1" ]; then
                _pl_eff="DEBUG"
            else
                _pl_eff="INFO"
            fi
            ;;
        *)
            if _pfctx_loglevel_read; then
                _pl_eff="$_plr_val"
            elif [ "${PFCTX_LOG_DEBUG:-0}" = "1" ]; then
                _pl_eff="DEBUG"
            else
                _pl_eff="INFO"
            fi
            ;;
    esac
    case "${_pl_eff}:${_pl_lvl}" in
        OFF:*) return 0 ;;
        ERROR:ERROR) ;;
        ERROR:*) return 0 ;;
        WARN:ERROR|WARN:WARN) ;;
        WARN:*) return 0 ;;
        INFO:DEBUG) return 0 ;;
        INFO:*|DEBUG:*) ;;
    esac
    _pfctx_log_emit "$@"
}

# Return an NTP-skew-immune identifier for the current OS boot without relying on uptime/kern.boottime.
# FreeBSD/pfSense does not expose kern.boot_id and avoids kern.boottime (NTP skew), so it relies on
# volatile /var/run being cleared on every reboot via the "varrun" fallback. Honors $PFCTX_BOOT_ID
# (deterministic tests), an optional kern.boot_id sysctl if present, or Linux /proc/sys/kernel/random/boot_id.
# Args: none. Output: non-empty boot identifier string on stdout. Returns: 0.
pfctx_boot_id() {
    _pbi_val=""
    if [ -n "${PFCTX_BOOT_ID:-}" ]; then
        _pbi_val=$(printf '%s' "$PFCTX_BOOT_ID" | tr -d '[:space:]')
        [ -n "$_pbi_val" ] && { printf '%s' "$_pbi_val"; return 0; }
    fi
    if command -v sysctl >/dev/null 2>&1; then
        _pbi_val=$(sysctl -n kern.boot_id 2>/dev/null | tr -d '[:space:]' || echo "")
        [ -n "$_pbi_val" ] && { printf '%s' "$_pbi_val"; return 0; }
    fi
    if [ -r /proc/sys/kernel/random/boot_id ]; then
        _pbi_val=$(tr -d '[:space:]' < /proc/sys/kernel/random/boot_id 2>/dev/null || echo "")
        [ -n "$_pbi_val" ] && { printf '%s' "$_pbi_val"; return 0; }
    fi
    printf 'varrun'
    return 0
}

# Check a live pkg PID, and, when recorded, its process start time to avoid PID reuse.
# Args: $1 PID, $2 optional normalized ps lstart. Returns: 0 for matching live pkg, 1 otherwise.
pfctx_pkg_pid_matches() {
    _ppm_pid="${1:-}"
    _ppm_start="${2:-}"
    case "$_ppm_pid" in ''|*[!0-9]*) return 1 ;; esac
    [ "$_ppm_pid" -gt 1 ] 2>/dev/null && kill -0 "$_ppm_pid" 2>/dev/null || return 1
    _ppm_comm=$(ps -o comm= -p "$_ppm_pid" 2>/dev/null | tr -d '[:space:]')
    # Failure to inspect a live process is ambiguous: keep the guard active.
    [ -n "$_ppm_comm" ] || return 0
    case "${_ppm_comm##*/}" in pkg|pkg-static|'[pkg]'|'[pkg-static]') ;; *) return 1 ;; esac
    if [ -n "$_ppm_start" ]; then
        _ppm_actual=$(TZ=UTC LC_ALL=C ps -o lstart= -p "$_ppm_pid" 2>/dev/null | awk '{$1=$1; print}')
        [ -z "$_ppm_actual" ] || [ "$_ppm_actual" = "$_ppm_start" ] || return 1
    fi
    return 0
}

# Check whether a pfcontext pkg(8) install/upgrade/deinstall transaction is actively in progress.
# Prevents ContextOnly, ResizeZfs, queue-runner.sh, and pfctl_off from racing with pkg file updates.
# A verified live pkg is busy regardless of TTL; stale or PID-reused markers are ignored.
# Args: $1 - busy marker file path (optional; defaults to $PFCTX_PKG_BUSY_FILE or /var/run/pfcontext.pkg.busy).
# Returns: 0 if a live pkg transaction is active, 1 otherwise.
pfctx_pkg_is_busy() {
    _ppb_file="${1:-${PFCTX_PKG_BUSY_FILE:-/var/run/pfcontext.pkg.busy}}"
    [ -n "$_ppb_file" ] || return 1
    [ -f "$_ppb_file" ] && [ ! -L "$_ppb_file" ] || return 1
    # Reject stale busy markers left over from a previous OS boot (PID reuse protection, D-19).
    _ppb_bid=$(pfctx_event_read_field "$_ppb_file" "boot_id")
    if [ -n "$_ppb_bid" ]; then
        _ppb_cur_bid=$(pfctx_boot_id)
        [ "$_ppb_bid" = "$_ppb_cur_bid" ] || return 1
    fi
    _ppb_pid=$(pfctx_event_read_field "$_ppb_file" "pkg_pid")
    case "$_ppb_pid" in
        ''|*[!0-9]*) ;;
        *)
            if [ "$_ppb_pid" -gt 1 ] 2>/dev/null; then
                _ppb_start=$(pfctx_event_read_field "$_ppb_file" "pkg_start")
                pfctx_pkg_pid_matches "$_ppb_pid" "$_ppb_start" && return 0
                return 1
            fi
            ;;
    esac
    _ppb_cat=$(pfctx_event_read_field "$_ppb_file" "created_at")
    case "$_ppb_cat" in
        ''|*[!0-9]*) return 1 ;;
    esac
    _ppb_ttl="${PFCTX_PKG_BUSY_TTL:-300}"
    case "$_ppb_ttl" in
        ''|*[!0-9]*) _ppb_ttl=300 ;;
    esac
    _ppb_now=$(pfctx_now_epoch)
    _ppb_age=$((_ppb_now - _ppb_cat))
    [ "$_ppb_age" -ge 0 ] && [ "$_ppb_age" -lt "$_ppb_ttl" ]
}

# Atomically enqueue a deferred ResizeZfs event file (resize.ev.*) in <event_dir>.
# Used when ResizeZfs is deferred by an active pkg transaction, concurrent resize lock,
# or signal interruption so queue-runner.sh re-runs ResizeZfs automatically without waiting
# for a new external devd/boot event.
# Args:
#   $1 - event directory path
#   $2 - event type (e.g. boot, devd_geom, manual)
#   $3 - source PID
#   $4 - optional deferral reason (default: deferred)
# Output: path of the created resize.ev.* file on stdout (on success).
# Returns: 0 on success, 1 on failure. Side effects: prepares 0700 event dir and creates resize.ev.*.
pfctx_resize_enqueue_event() {
    _prq_dir="$1"
    _prq_type="${2:-manual}"
    _prq_pid="${3:-$$}"
    _prq_reason=$(printf '%s' "${4:-deferred}" | tr -d '\r\n\t' | tr ' ' '_')
    _prq_now=$(pfctx_now_epoch)
    _prq_body=$(printf 'state=PENDING\ntype=%s\npid=%s\nreason=%s\ncreated_at=%s\nattempts=0\nnext_retry_at=0' \
        "$_prq_type" "$_prq_pid" "$_prq_reason" "$_prq_now")
    _pfctx_event_unique_write "$_prq_dir" "resize.ev" "$_prq_body"
}

# List pfcontext-owned IP Alias VIPs from a pfSense config.xml file.
# A /pfsense/virtualip/vip element is owned iff all five conditions hold:
#   1. <descr> matches "pfcontext ETH<x>_ALIAS<y> #<8hex>" (x in 0..50, y in 0..63, no leading zeros);
#   2. <mode> is "ipalias" and <type> is "single";
#   3. <uniqid> is 13 lowercase hex characters;
#   4. <interface>, <subnet> (valid IPv4 or global/ULA IPv6), and <subnet_bits> are non-empty;
#   5. child elements are strictly the 7 allowed leaf tags with no duplicates, extra tags, or control chars.
# Args: $1 - path to config.xml (regular non-symlink file).
# Output: one TAB-separated line per owned VIP on stdout:
#   x<TAB>y<TAB>bucket(ipv4|ipv6_global|ipv6_ula)<TAB>role<TAB>address<TAB>bits<TAB>uniqid<TAB>id8
# Returns: 0 if XML was read and parsed (output may be empty); 1 on missing xml/php/file or invalid XML.
pfctx_own_vips() {
    _pov_xml="${1:-}"
    [ -n "$_pov_xml" ] && [ -f "$_pov_xml" ] && [ ! -L "$_pov_xml" ] && [ -r "$_pov_xml" ] || return 1
    command -v xml >/dev/null 2>&1 || return 1
    command -v php >/dev/null 2>&1 || return 1
    _pov_pyx=$(xml pyx "$_pov_xml" 2>/dev/null) || return 1
    _pov_rc=0
    # shellcheck disable=SC2016 # Fixed PHP program; PYX stream is passed via stdin; exit 42 confirms full parse.
    printf '%s\n' "$_pov_pyx" | php -r '
        $unesc = function (string $s): string {
            return preg_replace_callback("/\\\\(.)/", function ($m) {
                if ($m[1] === "n") return "\n";
                if ($m[1] === "t") return "\t";
                if ($m[1] === "r") return "\r";
                return $m[1];
            }, $s);
        };
        $allowed = ["mode" => true, "interface" => true, "uniqid" => true, "descr" => true, "type" => true, "subnet" => true, "subnet_bits" => true];
        $stack = [];
        $rootSeen = false;
        $inVip = false;
        $vipOk = false;
        $fields = [];
        $curField = null;
        $rawUid = "";
        $inRawUid = false;
        $uidCounts = [];
        $cands = [];
        while (($line = fgets(STDIN)) !== false) {
            $line = rtrim($line, "\r\n");
            if ($line === "") { continue; }
            $kind = $line[0];
            $rest = substr($line, 1);
            if ($kind === "(") {
                if (count($stack) === 0) {
                    if ($rootSeen || $rest !== "pfsense") { exit(1); }
                    $rootSeen = true;
                }
                $stack[] = $rest;
                $d = count($stack);
                if ($d === 3 && $stack[0] === "pfsense" && $stack[1] === "virtualip" && $stack[2] === "vip") {
                    $inVip = true;
                    $vipOk = true;
                    $fields = [];
                    $curField = null;
                    $rawUid = "";
                    $inRawUid = false;
                } elseif ($inVip && $d === 4) {
                    if ($rest === "uniqid") { $inRawUid = true; }
                    if (!isset($allowed[$rest]) || isset($fields[$rest])) {
                        $vipOk = false;
                        $curField = null;
                    } else {
                        $fields[$rest] = "";
                        $curField = $rest;
                    }
                } elseif ($inVip && $d > 4) {
                    $vipOk = false;
                }
            } elseif ($kind === ")") {
                $d = count($stack);
                if ($d === 0) { exit(1); }
                if ($inVip && $d === 4) {
                    $curField = null;
                    $inRawUid = false;
                } elseif ($inVip && $d === 3) {
                    $inVip = false;
                    if ($rawUid !== "") {
                        $uidCounts[$rawUid] = ($uidCounts[$rawUid] ?? 0) + 1;
                    }
                    if ($vipOk && count($fields) === 7) {
                        $badCtrl = false;
                        foreach ($fields as $v) {
                            if (preg_match("/[\x00-\x1f\x7f]/", $v)) { $badCtrl = true; break; }
                        }
                        if (!$badCtrl && $fields["mode"] === "ipalias" && $fields["type"] === "single"
                            && preg_match("/^[0-9a-f]{13}$/", $fields["uniqid"])
                            && preg_match("/^pfcontext ETH(0|[1-9][0-9]*)_ALIAS(0|[1-9][0-9]*) #([0-9a-f]{8})$/", $fields["descr"], $m)
                            && preg_match("/^[a-z][a-z0-9_]*$/", $fields["interface"])
                            && preg_match("/^(0|[1-9][0-9]*)$/", $fields["subnet_bits"])) {
                            $x = (int)$m[1];
                            $y = (int)$m[2];
                            $id8 = $m[3];
                            $bi = (int)$fields["subnet_bits"];
                            $bin = @inet_pton($fields["subnet"]);
                            if ($x <= 50 && $y <= 63 && $bin !== false) {
                                $canon = inet_ntop($bin);
                                $bucket = "";
                                if (strlen($bin) === 4 && $bi >= 1 && $bi <= 32) {
                                    $bucket = "ipv4";
                                } elseif (strlen($bin) === 16 && $bi >= 1 && $bi <= 128) {
                                    $b0 = ord($bin[0]);
                                    if (($b0 & 0xe0) === 0x20) {
                                        $bucket = "ipv6_global";
                                    } elseif (($b0 & 0xfe) === 0xfc) {
                                        $bucket = "ipv6_ula";
                                    }
                                }
                                if ($bucket !== "" && $canon !== false) {
                                    $cands[] = [$fields["uniqid"], $x . "\t" . $y . "\t" . $bucket . "\t" . $fields["interface"] . "\t" . $canon . "\t" . $bi . "\t" . $fields["uniqid"] . "\t" . $id8];
                                }
                            }
                        }
                    }
                }
                array_pop($stack);
            } elseif ($inVip && ($kind === "-" || $kind === "[")) {
                $val = $unesc($rest);
                $d = count($stack);
                if ($d === 3) {
                    if (trim($val) !== "") { $vipOk = false; }
                } elseif ($d === 4) {
                    if ($inRawUid) { $rawUid .= $val; }
                    if ($curField !== null) { $fields[$curField] .= $val; }
                }
            }
        }
        if (!$rootSeen || count($stack) !== 0) { exit(1); }
        foreach ($cands as $c) {
            if (($uidCounts[$c[0]] ?? 0) === 1) {
                echo $c[1] . "\n";
            }
        }
        exit(42);
    ' 2>/dev/null || _pov_rc=$?
    [ "$_pov_rc" -eq 42 ]
}

# Scan config.xml (excluding the target <vip> and non-reference metadata/text elements) for
# references to a VIP by object key (_vip<uniqid>) or canonical IPv4/IPv6 address.
# Decodes base64-encoded custom_options/advanced nodes (e.g. pfSense unbound/custom_options),
# splits on all characters invalid in IP/CIDR/port tokens (including ranges "-"), and refuses
# to hide duplicate-<uniqid> VIPs. Never outputs XML content or node values, only type and path.
# Args: $1 - path to config.xml, $2 - target VIP uniqid (13 hex), $3 - target VIP IP address.
# Output: one TAB-separated line per matching path on stdout: "<uniqid|address><TAB><xpath>".
# Returns: 0 if references exist; 1 if no references exist; 2 on error (caller must treat as referenced).
pfctx_vip_find_refs() {
    _pvr_xml="${1:-}"
    _pvr_uid="${2:-}"
    _pvr_addr="${3:-}"
    [ -n "$_pvr_xml" ] && [ -f "$_pvr_xml" ] && [ ! -L "$_pvr_xml" ] && [ -r "$_pvr_xml" ] || return 2
    [ -n "$_pvr_uid" ] && [ -n "$_pvr_addr" ] || return 2
    command -v xml >/dev/null 2>&1 || return 2
    command -v php >/dev/null 2>&1 || return 2
    _pvr_pyx=$(xml pyx "$_pvr_xml" 2>/dev/null) || return 2
    _pvr_rc=0
    # shellcheck disable=SC2016 # Fixed PHP program; PYX on stdin, target args via --; exit 40=refs, 41=none.
    printf '%s\n' "$_pvr_pyx" | php -r '
        $uid = $argv[1] ?? "";
        $addr = $argv[2] ?? "";
        if (!preg_match("/^[0-9a-f]{13}$/", $uid)) { exit(2); }
        $tbin = @inet_pton($addr);
        if ($tbin === false) { exit(2); }
        $isV4 = (strlen($tbin) === 4);
        $unesc = function (string $s): string {
            return preg_replace_callback("/\\\\(.)/", function ($m) {
                if ($m[1] === "n") return "\n";
                if ($m[1] === "t") return "\t";
                if ($m[1] === "r") return "\r";
                return $m[1];
            }, $s);
        };
        $skip = [
            "descr" => true, "revision" => true, "rrddata" => true,
            "cert" => true, "ca" => true, "prv" => true, "crt" => true,
            "sshdata" => true, "authorizedkeys" => true, "bcrypt-hash" => true,
            "password" => true, "md5-hash" => true, "nt-hash" => true,
            "time" => true, "lastchange" => true,
        ];
        $b64Tags = ["custom_options" => true, "advanced" => true];
        $uidPat = "/(?:^|[^A-Za-z0-9_])_vip" . $uid . "(?=$|[^A-Za-z0-9_])/";
        $hits = [];
        $vipBuf = [];
        $selfMatches = [];
        $inVip = false;
        $vipUidVal = "";
        $inVipUid = false;
        $scanPlain = function (string $text, string $xpath) use ($uidPat, $tbin, $isV4, &$hits, &$vipBuf, &$inVip) {
            if ($text === "") { return; }
            $dst = &$hits;
            if ($inVip) { $dst = &$vipBuf; }
            if (preg_match($uidPat, $text)) {
                $dst["uniqid\t" . $xpath] = true;
            }
            $tokens = preg_split("/[^0-9A-Fa-f.:\/]+/", $text, -1, PREG_SPLIT_NO_EMPTY);
            if ($tokens === false) { return; }
            foreach ($tokens as $tok) {
                $cand = trim($tok, ".");
                if ($cand === "") { continue; }
                $cand = preg_replace("/\/[0-9]{1,3}$/", "", $cand);
                if ($isV4) {
                    $cand = preg_replace("/:[0-9]{1,5}$/", "", $cand);
                    $cand = rtrim($cand, ":");
                } else {
                    if (substr($cand, -1) === ":" && substr($cand, -2) !== "::") {
                        $cand = substr($cand, 0, -1);
                    }
                }
                if ($cand === "") { continue; }
                $bin = @inet_pton($cand);
                if ($bin !== false && $bin === $tbin) {
                    $dst["address\t" . $xpath] = true;
                    break;
                }
            }
        };
        $checkText = function (string $text, string $xpath, string $tag) use ($scanPlain, $b64Tags) {
            if ($text === "") { return; }
            $scanPlain($text, $xpath);
            if (isset($b64Tags[$tag])) {
                $compact = preg_replace("/\s+/", "", $text);
                if ($compact !== "" && strlen($compact) % 4 === 0) {
                    $dec = base64_decode($compact, true);
                    if ($dec !== false && $dec !== "") {
                        $scanPlain($dec, $xpath);
                    }
                }
            }
        };
        $stack = [];
        $paths = [];
        $childCounts = [[]];
        $skipDepth = 0;
        $rootSeen = false;
        $curText = "";
        while (($line = fgets(STDIN)) !== false) {
            $line = rtrim($line, "\r\n");
            if ($line === "") { continue; }
            $kind = $line[0];
            $rest = substr($line, 1);
            if ($kind === "(") {
                $d = count($stack);
                if ($skipDepth === 0 && $curText !== "" && $d > 0) {
                    $checkText($curText, $paths[$d - 1], $stack[$d - 1]);
                }
                $curText = "";
                if ($d === 0) {
                    if ($rootSeen || $rest !== "pfsense") { exit(2); }
                    $rootSeen = true;
                }
                $childCounts[$d][$rest] = ($childCounts[$d][$rest] ?? 0) + 1;
                $idx = $childCounts[$d][$rest];
                $parentPath = ($d === 0) ? "" : $paths[$d - 1];
                $seg = ($d === 0) ? $rest : ($rest . "[" . $idx . "]");
                $stack[] = $rest;
                $paths[] = $parentPath . "/" . $seg;
                $childCounts[] = [];
                if ($skipDepth > 0 || isset($skip[$rest])) {
                    $skipDepth++;
                } elseif ($d === 2 && $stack[0] === "pfsense" && $stack[1] === "virtualip" && $rest === "vip") {
                    $inVip = true;
                    $vipBuf = [];
                    $vipUidVal = "";
                    $inVipUid = false;
                } elseif ($inVip && $d === 3 && $rest === "uniqid") {
                    $inVipUid = true;
                    $vipUidVal = "";
                }
            } elseif ($kind === ")") {
                $d = count($stack);
                if ($d === 0) { exit(2); }
                if ($skipDepth === 0 && $curText !== "") {
                    $checkText($curText, $paths[$d - 1], $stack[$d - 1]);
                }
                $curText = "";
                if ($skipDepth > 0) {
                    $skipDepth--;
                } elseif ($inVip && $d === 4 && $inVipUid) {
                    $inVipUid = false;
                } elseif ($inVip && $d === 3) {
                    if ($vipUidVal === $uid) {
                        $selfMatches[] = $vipBuf;
                    } else {
                        foreach ($vipBuf as $k => $v) { $hits[$k] = true; }
                    }
                    $inVip = false;
                    $vipBuf = [];
                }
                array_pop($stack);
                array_pop($paths);
                array_pop($childCounts);
            } elseif ($kind === "A") {
                $d = count($stack);
                if ($skipDepth === 0 && $d > 0) {
                    $sp = strpos($rest, " ");
                    if ($sp !== false) {
                        $aname = substr($rest, 0, $sp);
                        $aval = $unesc(substr($rest, $sp + 1));
                        $checkText($aval, $paths[$d - 1] . "/@" . $aname, "");
                    }
                }
            } elseif ($kind === "-" || $kind === "[") {
                if ($skipDepth === 0) {
                    $val = $unesc($rest);
                    $curText .= $val;
                    if ($inVipUid) { $vipUidVal .= $val; }
                }
            }
        }
        if (!$rootSeen || count($stack) !== 0) { exit(2); }
        if (count($selfMatches) > 1) {
            foreach ($selfMatches as $buf) {
                foreach ($buf as $k => $v) { $hits[$k] = true; }
            }
        }
        if (empty($hits)) { exit(41); }
        foreach (array_keys($hits) as $line) {
            echo $line . "\n";
        }
        exit(40);
    ' -- "$_pvr_uid" "$_pvr_addr" 2>/dev/null || _pvr_rc=$?
    case "$_pvr_rc" in
        40) return 0 ;;
        41) return 1 ;;
        *) return 2 ;;
    esac
}
