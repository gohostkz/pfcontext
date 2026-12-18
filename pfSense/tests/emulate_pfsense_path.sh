#!/bin/sh
# =============================================================================
# Script: tests/emulate_pfsense_path.sh
# Purpose: Run a command (a suite or tests/run.sh) on a Linux host with the tool set of pfSense CE:
#   no python3 and no util-linux flock in PATH, and lockf(1) present as the FreeBSD lockf model
#   (tests/fixtures/lockf_freebsd_model.php), so lock.sh takes its lockf branch as it does on pfSense.
#   fsync(1) is present (a model: checks its files, then sync), as /usr/bin/fsync on FreeBSD.
#   T_SYS_PATH (tests/lib_common.sh), the system directories a sandbox puts after its mocks in place of
#   /usr/bin:/bin, is set to a directory laid out like /usr/bin:/bin of pfSense: the same tools without
#   md5/md5sum/sha* (pfSense keeps them in /sbin), python3 and flock, with lockf and fsync.
#   uname -s prints FreeBSD (a model; other fields from the host), so production code takes its pfSense
#   branches: e.g. reload-iface.sh then runs the DNS reload through the host's /etc/inc unless the
#   sandbox gives it PFCTX_DNS_RELOAD_CMD (lib_common.sh does), and fails on Linux where /etc/inc is absent.
#   Host guard: pfSense paths of this host (list in guard_paths) that are created, removed or modified
#   while the command runs fail the run (exit 3) and are printed; so does a changed modification time of
#   a directory quiet on pfSense (guard_quiet_dirs: /etc, /etc/inc, /cf/conf, /var/etc, /etc/context.d,
#   /etc/ssh, /usr/local/etc/rc.d), which catches a file created and removed there during the run.
#   Not caught: a file written and removed again during the run in a busy directory (/tmp, /var/run,
#   /var/log), whose own modification time changes all the time; the guard compares two snapshots and
#   does not trace system calls. --guard-only runs just the guard,
#   without the tool emulation: for a native pfSense host.
# Usage: sh tests/emulate_pfsense_path.sh [--guard-only] <command> [args...]
#   e.g. PHP_BINARY=/path/php sh tests/emulate_pfsense_path.sh sh tests/test_dns.sh
#        sh tests/emulate_pfsense_path.sh --guard-only sh tests/run.sh   (on pfSense)
# Inputs: PATH (the commands to keep), PHP_BINARY (else php from PATH) for the model.
# Outputs: the command's output; exit code of the command, 2 on a setup error, 3 when the command
#   succeeded but the host guard caught a change (a host change after a failed command keeps its code).
#   The guard sees modification times, so a pfSense daemon writing one of these paths during the run is
#   reported too: run it on a quiet host.
# Limits: a script that sets PATH to fixed system directories itself (not through T_SYS_PATH) finds
#   python3, flock and md5sum again there. Signals, timing, sh, sed and stat are Linux ones.
# =============================================================================
set -u

guard_only=0
[ "${1:-}" = "--guard-only" ] && { guard_only=1; shift; }
[ "$#" -gt 0 ] || { echo "usage: $0 [--guard-only] <command> [args...]" >&2; exit 2; }
SCRIPT_DIR=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
# shellcheck source=tests/lib_common.sh disable=SC1091
. "$SCRIPT_DIR/lib_common.sh"

# Host guard (L1): pfSense paths that no test may create, remove or modify on the host running it.
# Not /tmp/config.cache: pfSense rewrites it itself (any WebGUI request, e.g. a scan on WAN), so it
# would fail runs with no test involved; a sandbox's own cache is checked by its suite.
guard_paths="/etc/inc /etc/rc.reload_all /etc/version /etc/resolv.conf /etc/context.d /etc/ssh /etc/devd
/cf/conf /conf /var/etc /tmp/config.lock /tmp/dhcpd.sh /tmp/rules.debug
/var/run/pfcontext.lock /var/run/pfcontext.events /var/run/pfcontext.dns.pending /var/run/pfctlcontext.pid
/var/log/context.log /usr/local/etc/rc.d/pfcontext.sh"
guard_list() {
    for _g in $guard_paths; do
        if [ -e "$_g" ] || [ -L "$_g" ]; then printf '%s\n' "$_g"; fi
    done
}
# Directories quiet on pfSense: an entry created, removed or renamed in one of them changes its
# modification time even when the entry is gone again by the end of the run. PFCTX_T_GUARD_QUIET_DIRS
# replaces the list (a test of the guard itself on a host without these directories).
guard_quiet_dirs="${PFCTX_T_GUARD_QUIET_DIRS:-/etc /etc/inc /cf/conf /var/etc /etc/context.d /etc/ssh /usr/local/etc/rc.d}"
# Args: $1 - guard directory. Output: the changed paths (at most 20 per guarded path).
guard_changes() {
    guard_list > "$1/after" || return 1
    {
        diff "$1/before" "$1/after" | sed -n 's/^[<>] //p'
        while IFS= read -r _g; do
            find "$_g" -newer "$1/start" -print 2>/dev/null | head -n 20
        done < "$1/after"
        for _g in $guard_quiet_dirs; do
            [ -d "$_g" ] || continue
            find "$_g" -prune -newer "$1/start" -print 2>/dev/null \
                | sed 's|$| (directory: an entry was created, removed or renamed)|'
        done
    } | sort -u
}

emu=$(mktemp -d "${TMPDIR:-/tmp}/pfctx_emu.XXXXXX") || exit 2
trap 'rm -rf "$emu"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
mkdir "$emu/guard" || exit 2
guard_list > "$emu/guard/before" || exit 2
: > "$emu/guard/start" || exit 2

run_guarded() {
    _rc=0
    "$@" || _rc=$?
    _chg=$(guard_changes "$emu/guard") || { echo "$0: host guard failed" >&2; exit 2; }
    if [ -s "$emu/guard/uname_prod.log" ]; then
        echo "$0: HOST GUARD: production code asked uname -s, i.e. took its pfSense-host branch (reload-iface.sh: the DNS reload through the host's /etc/inc; set PFCTX_DNS_RELOAD_CMD). Callers:" >&2
        sort -u "$emu/guard/uname_prod.log" | head -n 10 | cut -c1-300 | sed 's/^/  /' >&2
        [ "$_rc" -ne 0 ] || _rc=3
    fi
    if [ -n "$_chg" ]; then
        echo "$0: HOST GUARD: the run changed pfSense paths of this host:" >&2
        printf '%s\n' "$_chg" | sed 's/^/  /' >&2
        [ "$_rc" -ne 0 ] || _rc=3
    fi
    exit "$_rc"
}
[ "$guard_only" -eq 0 ] || run_guarded "$@"

php_bin=$(resolve_php_binary_from php) || { echo "$0: php not found (set PHP_BINARY)" >&2; exit 2; }
t_php_has_pcntl "$php_bin" || { echo "$0: $php_bin has no pcntl (needed by the lockf model)" >&2; exit 2; }
mkdir "$emu/bin" "$emu/sys" || exit 2

# Hash tools pfSense CE does not have anywhere (its md5/sha*/rmd160/skein live in /sbin, see below).
not_on_pfsense() {
    case "$1" in shasum|shasum*|b2sum|md5sum.*) return 0 ;; esac
    return 1
}

# First directory wins, as in PATH. Hidden: what pfSense CE does not have, and the names this script
# installs as models (lockf, fsync): a link to the host's tool there would be written through.
_ifs=$IFS; IFS=:
for dir in $PATH; do
    [ -n "$dir" ] && [ -d "$dir" ] || continue
    for f in "$dir"/*; do
        [ -f "$f" ] && [ -x "$f" ] || continue
        n=${f##*/}
        case "$n" in python|python3|python3.*|flock|lockf|fsync|uname|rm) continue ;; esac
        not_on_pfsense "$n" && continue
        [ -e "$emu/bin/$n" ] || [ -L "$emu/bin/$n" ] || ln -s "$f" "$emu/bin/$n"
    done
done
IFS=$_ifs
# Always bind rm to the system binary (never a PATH wrapper such as rm-guard that
# delegates to the next rm in PATH and would recurse with a suite's rm mock).
rm_bin=$(first_executable_strict /usr/bin/rm /bin/rm) || { echo "$0: system rm not found in /usr/bin or /bin" >&2; exit 2; }
ln -s "$rm_bin" "$emu/bin/rm" || exit 2
rm_real=$(readlink -f "$emu/bin/rm" 2>/dev/null || printf '%s' "$rm_bin")
case "$rm_real" in
    /usr/bin/rm|/bin/rm) ;;
    *) echo "$0: refused non-system rm target: $emu/bin/rm -> $rm_real" >&2; exit 2 ;;
esac
t_lockf_model_install "$php_bin" "$emu/bin" || { echo "$0: cannot install the lockf model" >&2; exit 2; }

# fsync(1) model: fails for a missing file like FreeBSD fsync, else flushes with sync.
sync_bin=$(first_executable_strict sync /bin/sync /usr/bin/sync) || { echo "$0: sync not found" >&2; exit 2; }
# Written only as a new file: never through a link or over an existing file.
rm -f "$emu/bin/fsync" || exit 2
(
    set -C
    {
        printf '#!/bin/sh\n'
        printf 'for _f in "$@"; do [ -e "$_f" ] || { echo "fsync: $_f: No such file or directory" >&2; exit 1; }; done\n'
        printf 'exec "%s"\n' "$sync_bin"
    } > "$emu/bin/fsync"
) && chmod 0755 "$emu/bin/fsync" || exit 2

# uname(1) model: kernel name FreeBSD; any other request goes to the host's uname. A kernel-name request
# from production code (the caller, past a suite's uname mock: ContextOnly, modules/, context.d) is recorded for
# the guard: there production picks its pfSense branch, and reload-iface.sh asks only on its way to the
# host's /etc/inc DNS reload. A new file only.
uname_bin=$(first_executable_strict /usr/bin/uname /bin/uname) || { echo "$0: uname not found" >&2; exit 2; }
ps_bin=$(first_executable_strict /bin/ps /usr/bin/ps || true)
rm -f "$emu/bin/uname" || exit 2
(
    set -C
    sed -e "s|@UNAME@|$uname_bin|" -e "s|@PS@|$ps_bin|" -e "s|@LOG@|$emu/guard/uname_prod.log|" \
        > "$emu/bin/uname" <<'EOF'
#!/bin/sh
case "$*" in
    ""|-s)
        if [ -n "@PS@" ]; then
            # The caller: the nearest ancestor that is not a uname wrapper (a suite's mock uname).
            _p=$PPID; _i=0; _a=""
            while [ "$_i" -lt 4 ] && [ -n "$_p" ] && [ "$_p" -gt 1 ] 2>/dev/null; do
                _a=$("@PS@" -o args= -p "$_p" 2>/dev/null) || { _a=""; break; }
                case "$_a" in */uname|*/uname\ *) ;; *) break ;; esac
                _p=$("@PS@" -o ppid= -p "$_p" 2>/dev/null | tr -d ' ')
                _i=$((_i + 1))
            done
            case "$_a" in
                *ContextOnly*|*/modules/*|*context.d*) printf '%s\n' "$_a" >> "@LOG@" ;;
            esac
        fi
        echo FreeBSD
        exit 0
        ;;
esac
exec "@UNAME@" "$@"
EOF
) && chmod 0755 "$emu/bin/uname" || exit 2

# T_SYS_PATH: /usr/bin and /bin of this host as pfSense has them (first directory wins): without the
# hash tools (md5*, sha1*..sha5*, rmd160*, skein*: /sbin on pfSense; shasum, b2sum: absent there).
for dir in /usr/bin /bin; do
    [ -d "$dir" ] || continue
    for f in "$dir"/*; do
        [ -f "$f" ] && [ -x "$f" ] || continue
        n=${f##*/}
        case "$n" in
            python|python3|python3.*|flock|lockf|fsync|uname|md5|md5*|sha1*|sha2*|sha3*|sha5*|rmd160*|skein*) continue ;;
        esac
        not_on_pfsense "$n" && continue
        [ -e "$emu/sys/$n" ] || [ -L "$emu/sys/$n" ] || ln -s "$f" "$emu/sys/$n"
    done
done
ln -s "$emu/bin/lockf" "$emu/sys/lockf" && ln -s "$emu/bin/fsync" "$emu/sys/fsync" \
    && ln -s "$emu/bin/uname" "$emu/sys/uname" || exit 2
rm_sys_real=$(readlink -f "$emu/sys/rm" 2>/dev/null || true)
case "$rm_sys_real" in
    /usr/bin/rm|/bin/rm) ;;
    *) echo "$0: refused non-system sys rm target: $emu/sys/rm -> $rm_sys_real" >&2; exit 2 ;;
esac

PATH="$emu/bin"; T_SYS_PATH="$emu/sys"; PFCTX_T_EMULATE_PFSENSE=1
export PATH T_SYS_PATH PFCTX_T_EMULATE_PFSENSE
run_guarded "$@"
