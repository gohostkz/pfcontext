#!/bin/sh
# =============================================================================
# Script: tests/emulate_pfsense_path.sh
# Purpose: Run a command (a suite or tests/run.sh) on a Linux host with the tool set of pfSense CE:
#   no python3 and no util-linux flock in PATH, and lockf(1) present as the FreeBSD lockf model
#   (tests/fixtures/lockf_freebsd_model.php), so lock.sh takes its lockf branch as it does on pfSense.
# Usage: sh tests/emulate_pfsense_path.sh <command> [args...]
#   e.g. PHP_BINARY=/path/php sh tests/emulate_pfsense_path.sh sh tests/test_dns.sh
# Inputs: PATH (the commands to keep), PHP_BINARY (else php from PATH) for the model.
# Outputs: the command's output; exit code of the command, 2 on a setup error.
# Limits: a script that later sets PATH to fixed system directories (/usr/bin:/bin) finds python3 and
#   flock again there; lock.sh still takes lockf first, as long as the suite's mock directory with its
#   lockf wrapper is in that PATH. Signals and timing are Linux ones.
# =============================================================================
set -u

[ "$#" -gt 0 ] || { echo "usage: $0 <command> [args...]" >&2; exit 2; }
SCRIPT_DIR=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
# shellcheck source=tests/lib_common.sh disable=SC1091
. "$SCRIPT_DIR/lib_common.sh"

php_bin=$(resolve_php_binary_from php) || { echo "$0: php not found (set PHP_BINARY)" >&2; exit 2; }
t_php_has_pcntl "$php_bin" || { echo "$0: $php_bin has no pcntl (needed by the lockf model)" >&2; exit 2; }

emu=$(mktemp -d "${TMPDIR:-/tmp}/pfctx_emu.XXXXXX") || exit 2
trap 'rm -rf "$emu"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
mkdir "$emu/bin" || exit 2

# First directory wins, as in PATH. Hidden: what pfSense CE does not have.
_ifs=$IFS; IFS=:
for dir in $PATH; do
    [ -n "$dir" ] && [ -d "$dir" ] || continue
    for f in "$dir"/*; do
        [ -f "$f" ] && [ -x "$f" ] || continue
        n=${f##*/}
        case "$n" in python|python3|python3.*|flock|lockf) continue ;; esac
        [ -e "$emu/bin/$n" ] || ln -s "$f" "$emu/bin/$n"
    done
done
IFS=$_ifs
t_lockf_model_install "$php_bin" "$emu/bin" || { echo "$0: cannot install the lockf model" >&2; exit 2; }

PATH="$emu/bin"; PFCTX_T_EMULATE_PFSENSE=1
export PATH PFCTX_T_EMULATE_PFSENSE
rc=0
"$@" || rc=$?
exit "$rc"
