#!/bin/sh
# Stage 7.2 (0.4.20): Root-device-based ResizeZfs audit for FreeBSD 15/16 (ZFS & UFS),
# ambiguity safety refusals, strict idempotency, before/after size verification,
# partial-expansion & SIGKILL recovery, concurrent GEOM coalescing, pkg deferral &
# automatic DEFERRED/rc=75 reprocessing without new external events (43 cases).
set -u

SCRIPT_DIR=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
# shellcheck source=tests/lib_common.sh
. "$SCRIPT_DIR/lib_common.sh"
REPO_DIR=$(CDPATH='' cd -- "$SCRIPT_DIR/.." && pwd)
SRC_DIR="${PFCTX_SRC_DIR:-$REPO_DIR}"

CONTEXT_ONLY="$SRC_DIR/etc/context.d/ContextOnly"
RC_SERVICE="$SRC_DIR/usr/local/etc/rc.d/pfcontext.sh"
DEVD_CONF="$SRC_DIR/etc/devd/context.conf"
CHANGEPASS="$SRC_DIR/etc/phpshellsessions/ChangePassTool"
FIXTURE_XML="$SCRIPT_DIR/fixtures/config.xml"

PASS_COUNT=0
FAIL_COUNT=0
SKIP_COUNT=0


first_executable() { first_executable_strict "$@"; }

PHP_REAL=$(first_executable "${PHP_BINARY:-php}" php php8.3 /opt/pf/php-tools/extracted/usr/bin/php8.3 || true)
REAL_XMLSTARLET=$(first_executable "${XMLSTARLET_BINARY:-xmlstarlet}" xmlstarlet xml /opt/pf/php-tools/extracted/usr/bin/xmlstarlet || true)
REAL_MD5SUM=$(first_executable md5sum || true)

if [ -z "$PHP_REAL" ] || [ -z "$REAL_XMLSTARLET" ] || [ -z "$T_LOCK_BIN" ] || [ -z "$REAL_MD5SUM" ]; then
    report_case "0" "Проверка зависимостей (php, xmlstarlet, lockf|flock, md5sum)" "SKIP" "dependency_missing"
    echo "SUMMARY: PASS=$PASS_COUNT FAIL=$FAIL_COUNT SKIP=$SKIP_COUNT"
    exit 0
fi

# Cases use separate sandboxes: run up to 4 of them at once (PFCTX_CASE_JOBS=1: one by one).
PFCTX_CASE_JOBS="${PFCTX_CASE_JOBS:-4}"
TMPDIR_ROOT=$(umask 077 && mktemp -d "${TMPDIR:-/tmp}/pfctx_rz72.XXXXXX")
trap 'rm -rf "$TMPDIR_ROOT"' EXIT

# Host guard (L2): pfSense files of the host that this suite must never create, remove or modify.
# The listing, the size/mtime/ctime of every path and the entries newer than the suite start are
# compared at the end; a difference is reported as a FAIL instead of a silent host leak. A pure read
# cannot be seen this way, so every PHP run and the DNS reload are pinned to the sandbox below.
# /tmp/config.cache is deliberately NOT guarded: pfSense itself rewrites it (an open web GUI on a public
# WAN is enough - scanners), so it would fail every run without a test involved.
HOST_GUARD_PATHS="/etc/inc /etc/version /etc/resolv.conf /etc/context.d /etc/ssh /cf/conf /var/etc
/tmp/config.lock /tmp/dhcpd.sh /tmp/rules.debug /usr/local/sbin/pfSsh.php
/usr/local/etc/rc.d/pfcontext.sh /var/log/context.log"
# Print the fingerprint of the guarded host paths; $1 - stamp file, entries newer than it are listed.
host_guard_fp() {
    for _hgf in $HOST_GUARD_PATHS; do
        if [ -e "$_hgf" ] || [ -L "$_hgf" ]; then
            printf '%s %s\n' "$_hgf" "$(stat -c '%s.%Y.%Z' "$_hgf" 2>/dev/null || stat -f '%z.%m.%c' "$_hgf" 2>/dev/null || echo '?')"
            [ -d "$_hgf" ] || continue
            find "$_hgf" -newer "$1" -print 2>/dev/null | head -n 20
        else
            printf '%s absent\n' "$_hgf"
        fi
    done
}
: > "$TMPDIR_ROOT/host.guard.start"
host_guard_fp "$TMPDIR_ROOT/host.guard.start" > "$TMPDIR_ROOT/host.guard.before"

LOG_LINE_RE='^[0-9]{4}-[0-9]{2}-[0-9]{2} [0-9]{2}:[0-9]{2}:[0-9]{2} \[(INFO|WARN|ERROR|DEBUG)\] \[pfcontext:[^]]+\] \[PID:[0-9]+\] \[RUN:[^]]+\] \[SRC:[^]]+\] \[[^]]+\] \[RES:(OK|CHANGED|UNCHANGED|SKIPPED|ERROR|PARTIAL|RECOVERED|DEFERRED)\] \[RC:[0-9]+\] .+$'

assert_all_lines_unified() {
    _alu_file="$1"
    [ -s "$_alu_file" ] || return 1
    _alu_bad=$(grep -Ev "$LOG_LINE_RE" "$_alu_file" || true)
    if [ -n "$_alu_bad" ]; then
        printf 'Non-conforming log line(s):\n%s\n' "$_alu_bad" >&2
        return 1
    fi
    return 0
}

resize_lock_free() { _wl=0; while ! t_lock_try "$PFCTX_RESIZE_LOCK" 2>/dev/null && [ "$_wl" -lt 40 ]; do sleep 0.05; _wl=$((_wl + 1)); done; t_lock_try "$PFCTX_RESIZE_LOCK"; }
run_lock_free() { t_lock_try "$PFCTX_RUN_LOCK"; }
mutating_calls_count() {
    if [ ! -f "$d/cmds.log" ]; then echo 0; return 0; fi
    grep -cE '^(gpart recover|gpart resize|zpool online|growfs -y)' "$d/cmds.log" || true
}

state_get() {
    sed -n "s/^${1}=//p" "$d/storage.state" 2>/dev/null | head -n 1
}

state_set() {
    _sg_k="$1"
    _sg_v="$2"
    awk -v k="$_sg_k" -v v="$_sg_v" '
        BEGIN { done=0 }
        index($0, k "=") == 1 { print k "=" v; done=1; next }
        { print }
        END { if (!done) print k "=" v }
    ' "$d/storage.state" > "$d/storage.state.tmp" && mv -f "$d/storage.state.tmp" "$d/storage.state"
}

setup_sandbox() {
    d="$TMPDIR_ROOT/$1"
    BIN="$d/bin"
    MODDIR="$d/modules"
    LOG="$d/var/log/context.log"
    XML="$d/cf/conf/config.xml"
    CTX="$d/mnt/context.sh"

    mkdir -p "$BIN" "$MODDIR" "$d/cf/conf/backup" "$d/mnt" "$d/var/run/pfcontext.events" \
        "$d/var/log" "$d/etc_ctx" "$d/etc_var" "$d/root_ssh" "$d/inc" "$d/tmp"

    cp -R "$SRC_DIR/etc/context.d/modules/." "$MODDIR/"
    cp "$SRC_DIR/etc/context.d/VERSION" "$d/etc_ctx/VERSION"
    chmod +x "$MODDIR/ResizeZfs" "$MODDIR/queue-runner.sh" "$MODDIR/pfctl_off" 2>/dev/null || true

    cp "$FIXTURE_XML" "$XML"
    printf 'state=INITIALIZED\n' > "$d/etc_ctx/firstboot"
    printf 'Enabled\n' > "$d/pf_state"
    printf 'old-host\n' > "$d/hostname"
    : > "$LOG"
    : > "$d/cmds.log"
    : > "$d/seq.log"
    : > "$d/mount.lines"
    : > "$d/glabel.lines"
    : > "$d/storage.state"

    sed -e "s|^PATH=.*|PATH=\"$BIN:\$PATH\"|" \
        -e "s|/mnt/context/context\.sh|$CTX|g" \
        -e "s|/mnt/context|$d/mnt|g" \
        -e "s|/cf/conf/config\.xml|$XML|g" \
        -e "s|/cf/conf/backup|$d/cf/conf/backup|g" \
        -e "s|/etc/context\.d/modules/|$MODDIR/|g" \
        -e "s|/etc/context\.d/net\.pid|$d/etc_ctx/net.pid|g" \
        -e "s|/dev/cd0|$d/cd0|g" \
        "$CONTEXT_ONLY" > "$d/ContextOnly"
    chmod +x "$d/ContextOnly"

    for _mexec in ResizeZfs pfctl_off queue-runner.sh; do
        sed -e "s|^PATH=.*|PATH=\"$BIN:\$PATH\"|" \
            -e "s|^export PATH=.*|export PATH=\"$BIN:\$PATH\"|" \
            -e "s|/var/log/context\.log|$LOG|g" \
            "$MODDIR/$_mexec" > "$MODDIR/${_mexec}.tmp" && mv -f "$MODDIR/${_mexec}.tmp" "$MODDIR/$_mexec"
        chmod +x "$MODDIR/$_mexec"
    done

    cp "$RC_SERVICE" "$d/pfcontext.sh"
    sed -e "s|^PATH=.*|PATH=\"$BIN:\$PATH\"|" "$d/pfcontext.sh" > "$d/pfcontext.sh.tmp" && mv -f "$d/pfcontext.sh.tmp" "$d/pfcontext.sh"
    chmod +x "$d/pfcontext.sh"

    _real_sed=$(command -v sed)
    _real_mv=$(command -v mv)
    _real_uname=$(command -v uname)

    cat > "$d/inc/config.inc" <<EOF
<?php
\$g = [];
function config_del_path(\$path) {}
function write_config(\$desc) { return ['written' => true]; }
EOF
    cat > "$d/inc/auth.inc" <<'EOF'
<?php
function index_users() { return []; }
function getUserEntry($username) { return ['item' => null]; }
function local_user_set_password(&$user_item_config, $password) { return true; }
function local_user_set($user) { return true; }
function is_account_disabled($username) { return false; }
function is_account_expired($username) { return false; }
EOF
    cat > "$d/inc/functions.inc" <<'EOF'
<?php
if (!function_exists('gettext')) { function gettext($s) { return $s; } }
EOF
    cat > "$d/inc/pfSsh_runner.php" <<EOF
<?php
\$code = file_get_contents('$CHANGEPASS');
eval(\$code);
EOF

    cat > "$BIN/$T_LOCK_TOOL" <<EOF
#!/bin/sh
exec "$T_LOCK_BIN" "\$@"
EOF
    cat > "$BIN/php" <<EOF
#!/bin/sh
# The host php.ini stays (pcntl is needed by the signal tests), but auto_prepend_file/auto_append_file
# are cleared: pfSense's php.ini must not load /etc/inc/config.inc (and /tmp/config.cache) into a test.
exec "$PHP_REAL" -d auto_prepend_file= -d auto_append_file= "\$@"
EOF
    cat > "$BIN/xml" <<EOF
#!/bin/sh
exec "$REAL_XMLSTARLET" "\$@"
EOF
    cat > "$BIN/sed" <<EOF
#!/bin/sh
if [ "$T_SED_GNU" = "1" ] && [ "\${1:-}" = "-i" ] && [ "\${2:-}" = "" ]; then
    shift 2
    exec "$_real_sed" -i "\$@"
fi
exec "$_real_sed" "\$@"
EOF
    cat > "$BIN/mv" <<EOF
#!/bin/sh
exec "$_real_mv" "\$@"
EOF
    cat > "$BIN/uname" <<EOF
#!/bin/sh
if [ "\${1:-}" = "-n" ]; then
    cat "$d/hostname" 2>/dev/null || echo "old-host"
    exit 0
fi
exec "$_real_uname" "\$@"
EOF
    cat > "$BIN/hostname" <<EOF
#!/bin/sh
if [ "\$#" -ge 1 ]; then
    printf '%s\n' "\$1" > "$d/hostname"
else
    cat "$d/hostname" 2>/dev/null || echo "old-host"
fi
exit 0
EOF
    cat > "$BIN/ifconfig" <<'EOF'
#!/bin/sh
if [ "${1:-}" = "-l" ]; then echo ""; fi
exit 0
EOF
    cat > "$BIN/netstat" <<'EOF'
#!/bin/sh
echo "Routing tables"
echo "Internet:"
echo "Destination        Gateway            Netif"
exit 0
EOF
    cat > "$BIN/route" <<'EOF'
#!/bin/sh
exit 0
EOF
    cat > "$BIN/pfSsh.php" <<EOF
#!/bin/sh
if [ "\${1:-}" = "playback" ] && [ "\${2:-}" = "restartallwan" ]; then exit 0; fi
"$PHP_REAL" -d auto_prepend_file= -d auto_append_file= -d "include_path=$d/inc" "$d/inc/pfSsh_runner.php" "\$@"
EOF
    # Tripwire for the pfSense DNS reload through /etc/inc (must never reach the host's PHP API).
    cat > "$BIN/dns-php-tripwire" <<'EOF'
#!/bin/sh
printf '%s\n' "FORBIDDEN dns php tripwire $*" >> "${FORBIDDEN_OPS_LOG:-/dev/null}"
exit 1
EOF
    cat > "$BIN/rc.reload_all" <<'EOF'
#!/bin/sh
exit 0
EOF
    cat > "$BIN/pfctl" <<EOF
#!/bin/sh
if [ "\${1:-}" = "-s" ] && [ "\${2:-}" = "info" ]; then
    echo "Status: \$(cat "$d/pf_state" 2>/dev/null || echo Enabled)"
    exit 0
fi
if [ "\${1:-}" = "-d" ]; then
    echo "Disabled" > "$d/pf_state"
elif [ "\${1:-}" = "-e" ]; then
    echo "Enabled" > "$d/pf_state"
fi
exit 0
EOF

    # Stateful FreeBSD storage mocks (mount, glabel, gpart, zpool, growfs, df)
    cat > "$BIN/mount" <<EOF
#!/bin/sh
if [ "\${1:-}" = "-p" ]; then
    echo "mount -p" >> "$d/cmds.log"
    if [ "\${MOCK_MOUNT_P_FAIL:-0}" = "1" ]; then
        echo "mount: permission denied" >&2
        exit 1
    fi
    cat "$d/mount.lines"
    exit 0
fi
if [ "\${1:-}" = "-t" ]; then exit 0; fi
if [ -n "\${MOCK_MNT_MOUNTED:-}" ]; then echo "/dev/cd0 on $d/mnt (cd9660, read-only)"; fi
exit 0
EOF
    cat > "$BIN/umount" <<'EOF'
#!/bin/sh
exit 0
EOF
    cat > "$BIN/glabel" <<EOF
#!/bin/sh
echo "glabel \$*" >> "$d/cmds.log"
if [ "\${MOCK_GLABEL_FAIL:-0}" = "1" ]; then
    echo "glabel: Class not found" >&2
    exit 1
fi
if [ "\${1:-}" = "status" ]; then
    cat "$d/glabel.lines"
    exit 0
fi
exit 0
EOF
    cat > "$BIN/gpart" <<EOF
#!/bin/sh
_sf="$d/storage.state"
_get() { sed -n "s/^\${1}=//p" "\$_sf" 2>/dev/null | head -n 1; }
_set() {
    awk -v k="\$1" -v v="\$2" 'BEGIN{d=0} index(\$0,k"=")==1{print k"="v;d=1;next} {print} END{if(!d)print k"="v}' "\$_sf" > "\$_sf.tmp" && mv -f "\$_sf.tmp" "\$_sf"
}
echo "gpart \$*" >> "$d/cmds.log"
_sub="\${1:-}"
case "\$_sub" in
    show)
        _disk="\${2:-}"
        if [ -z "\$_disk" ]; then
            _disks=\$(_get ALL_DISKS)
            for _dk in \$_disks; do
                _sch=\$(_get "DISK_\${_dk}_SCHEME")
                _tot=\$(_get "DISK_\${_dk}_TOTAL")
                _cor=\$(_get "DISK_\${_dk}_CORRUPT")
                _ct=""
                [ "\$_cor" = "1" ] && _ct="  [CORRUPT]"
                printf '=>      40  %s  %s  %s  (20G)%s\n' "\$_tot" "\$_dk" "\$_sch" "\$_ct"
            done
            exit 0
        fi
        _sch=\$(_get "DISK_\${_disk}_SCHEME")
        [ -n "\$_sch" ] || { echo "gpart: No such geom: \$_disk." >&2; exit 1; }
        _tot=\$(_get "DISK_\${_disk}_TOTAL")
        _cor=\$(_get "DISK_\${_disk}_CORRUPT")
        _ct=""
        [ "\$_cor" = "1" ] && _ct="  [CORRUPT]"
        if [ "\$_sch" = "GPT" ]; then
            printf '=>      40  %s  %s  GPT  (20G)%s\n' "\$_tot" "\$_disk" "\$_ct"
            _dend=\$((40 + _tot))
        else
            printf '=>      63  %s  %s  %s  (20G)%s\n' "\$_tot" "\$_disk" "\$_sch" "\$_ct"
            _dend=\$((63 + _tot))
        fi
        _cur=40
        _parts=\$(_get "DISK_\${_disk}_PARTS")
        for _pi in \$_parts; do
            _ps=\$(_get "PART_\${_disk}_\${_pi}_START")
            _pz=\$(_get "PART_\${_disk}_\${_pi}_SIZE")
            _pt=\$(_get "PART_\${_disk}_\${_pi}_TYPE")
            if [ "\$_ps" -gt "\$_cur" ]; then
                printf '        %s  %s       - free -  (gap)\n' "\$_cur" "\$((_ps - _cur))"
            fi
            printf '        %s  %s     %s  %s  (part)\n' "\$_ps" "\$_pz" "\$_pi" "\$_pt"
            _cur=\$((_ps + _pz))
        done
        _vis_end=\$(_get "DISK_\${_disk}_VISIBLE_END")
        [ -n "\$_vis_end" ] || _vis_end="\$_dend"
        if [ "\$_vis_end" -gt "\$_cur" ]; then
            printf '        %s  %s       - free -  (free)\n' "\$_cur" "\$((_vis_end - _cur))"
        fi
        if [ -n "\${MOCK_GPART_SHOW_HOOK:-}" ]; then
            sh -c "\$MOCK_GPART_SHOW_HOOK" sh "\$_disk"
        fi
        exit 0
        ;;
    recover)
        _disk="\${2:-}"
        if [ "\${MOCK_RECOVER_FAIL:-0}" = "1" ]; then
            echo "gpart: recovering '\$_disk' failed: Operation not permitted" >&2
            exit 1
        fi
        if [ "\${MOCK_RECOVER_NO_EFFECT:-0}" != "1" ]; then
            _set "DISK_\${_disk}_CORRUPT" "0"
            _tot=\$(_get "DISK_\${_disk}_TOTAL")
            _set "DISK_\${_disk}_VISIBLE_END" "\$((40 + _tot))"
        fi
        echo "\$_disk recovered"
        exit 0
        ;;
    resize)
        _idx="\${3:-}"
        _disk="\${4:-}"
        if [ "\${MOCK_RESIZE_FAIL:-0}" = "1" ]; then
            echo "gpart: geom '\$_disk': Operation not permitted" >&2
            exit 1
        fi
        if [ "\${MOCK_RESIZE_ENOSPC:-0}" = "1" ]; then
            echo "gpart: autofill: No space left on device" >&2
            exit 1
        fi
        if [ "\${MOCK_RESIZE_NO_EFFECT:-0}" = "1" ]; then
            echo "\${_disk}p\${_idx} resized"
            exit 0
        fi
        if [ -n "\${MOCK_RESIZE_HOOK:-}" ]; then
            sh -c "\$MOCK_RESIZE_HOOK" sh "\$_disk" "\$_idx"
        fi
        _ps=\$(_get "PART_\${_disk}_\${_idx}_START")
        _pz=\$(_get "PART_\${_disk}_\${_idx}_SIZE")
        _tot=\$(_get "PART_\${_disk}_\${_idx}_NEXT")
        _dend=\$((40 + \$(_get "DISK_\${_disk}_TOTAL")))
        if [ -z "\$_tot" ]; then _tot="\$_dend"; fi
        _newz=\$((_tot - _ps))
        if [ "\$_newz" -le "\$_pz" ]; then
            echo "\${_disk}p\${_idx} unchanged"
            exit 0
        fi
        _set "PART_\${_disk}_\${_idx}_SIZE" "\$_newz"
        _pool=\$(_get "PART_\${_disk}_\${_idx}_POOL")
        if [ -n "\$_pool" ]; then
            if [ "\$(_get "POOL_\${_pool}_AUTOEXPAND")" = "1" ]; then
                _ns=\$(_get "POOL_\${_pool}_TARGET_SIZE")
                [ -n "\$_ns" ] && _set "POOL_\${_pool}_SIZE" "\$_ns"
                _set "POOL_\${_pool}_EXPAND" "0"
            else
                _cur_sz=\$(_get "POOL_\${_pool}_SIZE")
                _tgt_sz=\$(_get "POOL_\${_pool}_TARGET_SIZE")
                if [ -n "\$_tgt_sz" ] && [ "\$_tgt_sz" -gt "\$_cur_sz" ]; then
                    _set "POOL_\${_pool}_EXPAND" "\$((_tgt_sz - _cur_sz))"
                fi
            fi
        fi
        echo "\${_disk}p\${_idx} resized"
        if [ "\${MOCK_KILL_AFTER_RESIZE:-0}" = "1" ] && [ ! -e "$d/killed_once" ]; then
            : > "$d/killed_once"
            kill -9 "\$PPID" 2>/dev/null || true
            sleep 1
        fi
        exit 0
        ;;
esac
exit 0
EOF
    cat > "$BIN/zpool" <<EOF
#!/bin/sh
_sf="$d/storage.state"
_get() { sed -n "s/^\${1}=//p" "\$_sf" 2>/dev/null | head -n 1; }
_set() {
    awk -v k="\$1" -v v="\$2" 'BEGIN{d=0} index(\$0,k"=")==1{print k"="v;d=1;next} {print} END{if(!d)print k"="v}' "\$_sf" > "\$_sf.tmp" && mv -f "\$_sf.tmp" "\$_sf"
}
echo "zpool \$*" >> "$d/cmds.log"
_sub="\${1:-}"
case "\$_sub" in
    list)
        _pool=""
        for _a in "\$@"; do _pool="\$_a"; done
        [ "\$_pool" = "name,health,size,expandsize" ] && _pool=""
        if [ -z "\$_pool" ]; then
            for _p in \$(_get ALL_POOLS); do
                _h=\$(_get "POOL_\${_p}_HEALTH")
                _s=\$(_get "POOL_\${_p}_SIZE")
                _e=\$(_get "POOL_\${_p}_EXPAND")
                [ "\$_e" = "0" ] && _e="-"
                printf '%s\t%s\t%s\t%s\n' "\$_p" "\$_h" "\$_s" "\$_e"
            done
        else
            _h=\$(_get "POOL_\${_pool}_HEALTH")
            [ -n "\$_h" ] || { echo "cannot open '\$_pool': no such pool" >&2; exit 1; }
            _s=\$(_get "POOL_\${_pool}_SIZE")
            _e=\$(_get "POOL_\${_pool}_EXPAND")
            [ "\$_e" = "0" ] && _e="-"
            printf '%s\t%s\t%s\t%s\n' "\$_pool" "\$_h" "\$_s" "\$_e"
        fi
        exit 0
        ;;
    status)
        _pool=""
        for _a in "\$@"; do _pool="\$_a"; done
        _stfile=\$(_get "POOL_\${_pool}_STATUS_FILE")
        [ -f "\$_stfile" ] || { echo "cannot open '\$_pool': no such pool" >&2; exit 1; }
        cat "\$_stfile"
        exit 0
        ;;
    online)
        _pool="\${3:-}"
        _dev="\${4:-}"
        if [ "\${MOCK_ZPOOL_FAIL:-0}" = "1" ]; then
            echo "cannot expand \$_dev: operation failed" >&2
            exit 1
        fi
        if [ "\${MOCK_ZPOOL_NO_EFFECT:-0}" = "1" ]; then
            exit 0
        fi
        _tgt=\$(_get "POOL_\${_pool}_TARGET_SIZE")
        [ -n "\$_tgt" ] && _set "POOL_\${_pool}_SIZE" "\$_tgt"
        _set "POOL_\${_pool}_EXPAND" "0"
        exit 0
        ;;
esac
exit 0
EOF
    cat > "$BIN/growfs" <<EOF
#!/bin/sh
_sf="$d/storage.state"
_get() { sed -n "s/^\${1}=//p" "\$_sf" 2>/dev/null | head -n 1; }
_set() {
    awk -v k="\$1" -v v="\$2" 'BEGIN{d=0} index(\$0,k"=")==1{print k"="v;d=1;next} {print} END{if(!d)print k"="v}' "\$_sf" > "\$_sf.tmp" && mv -f "\$_sf.tmp" "\$_sf"
}
echo "growfs \$*" >> "$d/cmds.log"
_mode="grow"
_dev=""
for _a in "\$@"; do
    case "\$_a" in
        -N) _mode="probe" ;;
        -y) _mode="grow" ;;
        *) _dev="\$_a" ;;
    esac
done
_cur=\$(_get UFS_BLOCKS)
_max=\$(_get UFS_MAX_BLOCKS)
# On real FreeBSD 15/16, passing /dev/<phys> instead of '/' when '/' is mounted via
# a GEOM label fails with EPERM because geom_label holds an exclusive write consumer.
if [ "\$_dev" != "/" ] && grep -Eq '^/dev/(gpt|gptid|ufs|ufsid|diskid)/' "$d/mount.lines" 2>/dev/null; then
    echo "growfs: \$_dev: Operation not permitted" >&2
    exit 1
fi
if [ "\${MOCK_GROWFS_NOT_LARGER:-0}" = "1" ]; then
    echo "growfs: requested size 20GB is not larger than the current size 20GB" >&2
    exit 1
fi
if [ "\$_mode" = "probe" ]; then
    if [ "\${MOCK_GROWFS_PROBE_FAIL:-0}" = "1" ]; then
        echo "growfs: cannot inspect \$_dev" >&2
        exit 1
    fi
    if [ "\$_cur" -ge "\$_max" ]; then
        echo "growfs: requested size 20GB is equal to the current filesystem size 20GB" >&2
        exit 0
    fi
    echo "new file systemsize is: \$((_max * 2)) sectors"
    exit 0
fi
if [ "\${MOCK_GROWFS_FAIL:-0}" = "1" ]; then
    echo "growfs: Operation not permitted" >&2
    exit 1
fi
if [ "\${MOCK_GROWFS_NO_EFFECT:-0}" = "1" ]; then
    exit 0
fi
if [ "\$_cur" -ge "\$_max" ]; then
    echo "growfs: requested size 20GB is equal to the current filesystem size 20GB" >&2
    exit 0
fi
_set UFS_BLOCKS "\$_max"
echo "super-block backups (for fsck_ffs -b #) at: 123456"
exit 0
EOF
    cat > "$BIN/df" <<EOF
#!/bin/sh
_sf="$d/storage.state"
_get() { sed -n "s/^\${1}=//p" "\$_sf" 2>/dev/null | head -n 1; }
echo "df \$*" >> "$d/cmds.log"
if [ "\${MOCK_DF_FAIL:-0}" = "1" ]; then
    exit 1
fi
_blk=\$(_get UFS_BLOCKS)
_src=\$(_get UFS_DF_SRC)
[ -n "\$_blk" ] || _blk=1000000
[ -n "\$_src" ] || _src="/dev/nda0p2"
echo "Filesystem 1K-blocks Used Avail Capacity Mounted on"
printf '%s %s 500000 %s 25%% /\n' "\$_src" "\$_blk" "\$((_blk - 500000))"
exit 0
EOF

    # Default diskinfo(8): 512-byte sectors, so every test is hermetic on FreeBSD where the real
    # diskinfo exists and would fail on the mock device names (vtbd1, nda0, ada0). Tests that need
    # 4Kn (t22, t42) or a failure (t24, t26) overwrite this file after setup_sandbox.
    cat > "$BIN/diskinfo" <<'EOF'
#!/bin/sh
printf '%s\t512\t0\t0\t0\t0\n' "${1:-}"
exit 0
EOF

    chmod +x "$BIN"/*
    t_hash_tools_install "$BIN" || return 1

    export TMPDIR="$d/tmp" PFCTX_LOG="$LOG" PFCTX_MODULES_DIR="$MODDIR" \
        PFCTX_RUN_LOCK="$d/var/run/pfcontext.lock" PFCTX_EVENT_DIR="$d/var/run/pfcontext.events" \
        PFCTX_RESIZE_LOCK="$d/var/run/pfcontext.resize.lock" PFCTX_PKG_BUSY_FILE="$d/var/run/pfcontext.pkg.busy" \
        PFCTX_BOOT_LOCK="$d/var/run/pfcontext.boot.lock" PFCTX_BOOT_STATE="$d/var/run/pfcontext.boot.state" \
        PFCTX_FIRSTBOOT_FLAG="$d/etc_ctx/firstboot" PFCTX_LOGLEVEL_FILE="$d/etc_ctx/loglevel" PFCTX_CONFIG_LOCK="$d/var/run/config.lock" \
        PFCTX_CONFIG_CACHE="$d/var/run/config.cache" PFCTX_PF_PID_FILE="$d/var/run/pfctlcontext.pid" \
        PFCTX_RESOLV_CONF="$d/resolv.conf" PFCTX_VAR_ETC_DIR="$d/etc_var" \
        PFCTX_DNS_PENDING_FILE="$d/var/run/pfcontext.dns.pending" AUTHORIZED_KEYS_FILE="$d/root_ssh/authorized_keys" \
        PFCTX_PFSENSE_INC_DIR="$d/pfsense_inc_absent" PFCTX_DNS_PHP_BIN="$BIN/dns-php-tripwire" \
        PFCTX_BOOT_ID="boot-72" PFCTX_RESIZE_BIN="$MODDIR/ResizeZfs" PFCTX_CONTEXT_BIN="$d/ContextOnly" \
        PFCTX_MAX_RETRIES=3 PFCTX_RETRY_BASE_DELAY=60 PFCTX_RETRY_MAX_DELAY=300 \
        PFCTX_NOW_EPOCH=1000 PFCTX_NO_ENQUEUE_ON_BUSY=0
    unset MOCK_MOUNT_P_FAIL MOCK_GLABEL_FAIL MOCK_RECOVER_FAIL MOCK_RECOVER_NO_EFFECT \
          MOCK_RESIZE_FAIL MOCK_RESIZE_ENOSPC MOCK_RESIZE_NO_EFFECT MOCK_RESIZE_HOOK \
          MOCK_GPART_SHOW_HOOK MOCK_KILL_AFTER_RESIZE MOCK_ZPOOL_FAIL MOCK_ZPOOL_NO_EFFECT \
          MOCK_GROWFS_PROBE_FAIL MOCK_GROWFS_FAIL MOCK_GROWFS_NO_EFFECT MOCK_DF_FAIL \
          PFCTX_GEOM_CDEV PFCTX_LOCK_INHERITED 2>/dev/null || true
}

init_zfs_single() {
    _disk="${1:-vtbd1}"
    _pool="${2:-pfSense}"
    _part="${3:-4}"
    _free="${4:-20971520}"
    _corrupt="${5:-0}"
    _cur_pool_sz="${6:-20000000000}"
    _tgt_pool_sz="${7:-30000000000}"
    _p_size=40000000
    _tot=$((411200 + _p_size + _free))
    _vis=$_tot
    [ "$_corrupt" = "1" ] && _vis=$((411200 + _p_size))
    cat > "$d/mount.lines" <<EOF
${_pool}/ROOT/default / zfs rw,noatime 0 0
devfs /dev devfs rw 0 0
EOF
    cat > "$d/${_pool}.status" <<EOF
  pool: ${_pool}
 state: ONLINE
config:

	NAME        STATE     READ WRITE CKSUM
	${_pool}    ONLINE       0     0     0
	  /dev/${_disk}p${_part}  ONLINE       0     0     0
	logs
	  /dev/nvd9p1  ONLINE    0     0     0
	cache
	  /dev/nvd9p2  ONLINE    0     0     0
	spares
	  /dev/nvd9p3  AVAIL

errors: No known data errors
EOF
    cat > "$d/storage.state" <<EOF
ALL_DISKS=${_disk}
ALL_POOLS=${_pool}
DISK_${_disk}_SCHEME=GPT
DISK_${_disk}_TOTAL=${_tot}
DISK_${_disk}_CORRUPT=${_corrupt}
DISK_${_disk}_VISIBLE_END=$((40 + _vis))
DISK_${_disk}_PARTS=1 2 3 ${_part}
PART_${_disk}_1_START=40
PART_${_disk}_1_SIZE=532480
PART_${_disk}_1_TYPE=efi
PART_${_disk}_2_START=532520
PART_${_disk}_2_SIZE=1024
PART_${_disk}_2_TYPE=freebsd-boot
PART_${_disk}_3_START=533544
PART_${_disk}_3_SIZE=1048576
PART_${_disk}_3_TYPE=freebsd-swap
PART_${_disk}_${_part}_START=1582120
PART_${_disk}_${_part}_SIZE=${_p_size}
PART_${_disk}_${_part}_TYPE=freebsd-zfs
PART_${_disk}_${_part}_POOL=${_pool}
POOL_${_pool}_HEALTH=ONLINE
POOL_${_pool}_SIZE=${_cur_pool_sz}
POOL_${_pool}_TARGET_SIZE=${_tgt_pool_sz}
POOL_${_pool}_EXPAND=0
POOL_${_pool}_AUTOEXPAND=0
POOL_${_pool}_STATUS_FILE=$d/${_pool}.status
EOF
}

init_ufs_single() {
    _disk="${1:-nda0}"
    _part="${2:-2}"
    _free="${3:-10485760}"
    _corrupt="${4:-0}"
    _cur_blk="${5:-10000000}"
    _max_blk="${6:-15000000}"
    _mount_dev="${7:-/dev/${_disk}p${_part}}"
    _p_size=20000000
    _tot=$((532480 + _p_size + _free))
    _vis=$_tot
    [ "$_corrupt" = "1" ] && _vis=$((532480 + _p_size))
    cat > "$d/mount.lines" <<EOF
${_mount_dev} / ufs rw 1 1
devfs /dev devfs rw 0 0
EOF
    cat > "$d/storage.state" <<EOF
ALL_DISKS=${_disk}
ALL_POOLS=
DISK_${_disk}_SCHEME=GPT
DISK_${_disk}_TOTAL=${_tot}
DISK_${_disk}_CORRUPT=${_corrupt}
DISK_${_disk}_VISIBLE_END=$((40 + _vis))
DISK_${_disk}_PARTS=1 ${_part}
PART_${_disk}_1_START=40
PART_${_disk}_1_SIZE=532480
PART_${_disk}_1_TYPE=efi
PART_${_disk}_${_part}_START=532520
PART_${_disk}_${_part}_SIZE=${_p_size}
PART_${_disk}_${_part}_TYPE=freebsd-ufs
UFS_BLOCKS=${_cur_blk}
UFS_MAX_BLOCKS=${_max_blk}
UFS_DF_SRC=${_mount_dev}
EOF
}

# ---------------------------------------------------------------- 1
# Multi-disk ZFS: vtbd0 (data pool 'backup') + vtbd1 (root pool 'pfSense') -> expands ONLY vtbd1p4 & pfSense
t01() {
    setup_sandbox t01
    init_zfs_single vtbd1 pfSense 4 20971520 1 20000000000 30000000000
    cat > "$d/backup.status" <<'EOF'
  pool: backup
 state: ONLINE
config:

	NAME        STATE     READ WRITE CKSUM
	backup      ONLINE       0     0     0
	  /dev/vtbd0p1  ONLINE       0     0     0

errors: No known data errors
EOF
    state_set ALL_DISKS "vtbd0 vtbd1"
    state_set ALL_POOLS "backup pfSense"
    state_set DISK_vtbd0_SCHEME GPT
    state_set DISK_vtbd0_TOTAL 20000000
    state_set DISK_vtbd0_CORRUPT 1
    state_set DISK_vtbd0_VISIBLE_END 10000040
    state_set DISK_vtbd0_PARTS 1
    state_set PART_vtbd0_1_START 40
    state_set PART_vtbd0_1_SIZE 10000000
    state_set PART_vtbd0_1_TYPE freebsd-zfs
    state_set POOL_backup_HEALTH ONLINE
    state_set POOL_backup_SIZE 10000000000
    state_set POOL_backup_EXPAND 0
    state_set POOL_backup_STATUS_FILE "$d/backup.status"

    PATH="$BIN:$PATH" sh "$MODDIR/ResizeZfs" || return 1
    assert_all_lines_unified "$LOG" || return 1
    grep -q '\[ResizeZfs\] \[RES:CHANGED\] \[RC:0\]' "$LOG" \
        && grep -q '^gpart recover vtbd1$' "$d/cmds.log" \
        && grep -q '^gpart resize -i 4 vtbd1$' "$d/cmds.log" \
        && grep -q '^zpool online -e pfSense /dev/vtbd1p4$' "$d/cmds.log" \
        && ! grep -qE 'vtbd0|backup' "$d/cmds.log" \
        && [ "$(state_get POOL_pfSense_SIZE)" = "30000000000" ] \
        && [ "$(state_get DISK_vtbd0_CORRUPT)" = "1" ]
}

# ---------------------------------------------------------------- 2
# Multi-disk UFS with GEOM labels (/dev/gpt/rootfs, /dev/ufsid/*, /dev/diskid/*)
t02() {
    # (a) /dev/gpt/rootfs -> nda0p2 (while vtbd9 is unrelated GPT disk)
    setup_sandbox t02a
    init_ufs_single nda0 2 10485760 0 10000000 15000000 "/dev/gpt/rootfs"
    state_set ALL_DISKS "vtbd9 nda0"
    state_set DISK_vtbd9_SCHEME GPT
    state_set DISK_vtbd9_TOTAL 50000000
    state_set DISK_vtbd9_PARTS 1
    state_set PART_vtbd9_1_START 40
    state_set PART_vtbd9_1_SIZE 10000000
    state_set PART_vtbd9_1_TYPE freebsd-ufs
    printf '     gpt/rootfs  N/A  nda0p2\n' > "$d/glabel.lines"
    PATH="$BIN:$PATH" sh "$MODDIR/ResizeZfs" || return 1
    assert_all_lines_unified "$LOG" \
        && grep -q '\[ResizeZfs\] \[RES:CHANGED\] \[RC:0\]' "$LOG" \
        && grep -q '^gpart resize -i 2 nda0$' "$d/cmds.log" \
        && grep -q '^growfs -y /$' "$d/cmds.log" \
        && ! grep -q 'vtbd9' "$d/cmds.log" \
        && [ "$(state_get UFS_BLOCKS)" = "15000000" ] || return 1

    # (b) /dev/ufsid/... -> da1p2
    setup_sandbox t02b
    init_ufs_single da1 2 10485760 0 10000000 15000000 "/dev/ufsid/64a1b2c3d4e5f601"
    printf 'ufsid/64a1b2c3d4e5f601  N/A  da1p2\n' > "$d/glabel.lines"
    PATH="$BIN:$PATH" sh "$MODDIR/ResizeZfs" || return 1
    assert_all_lines_unified "$LOG" \
        && grep -q '^growfs -y /$' "$d/cmds.log" \
        && grep -q '\[ResizeZfs\] \[RES:CHANGED\] \[RC:0\]' "$LOG" || return 1

    # (c) /dev/diskid/DISK-123p2 where glabel lists whole-disk diskid/DISK-123 -> vtbd2
    setup_sandbox t02c
    init_ufs_single vtbd2 2 10485760 0 10000000 15000000 "/dev/diskid/DISK-XYZ123p2"
    printf 'diskid/DISK-XYZ123  N/A  vtbd2\n' > "$d/glabel.lines"
    PATH="$BIN:$PATH" sh "$MODDIR/ResizeZfs" || return 1
    assert_all_lines_unified "$LOG" \
        && grep -q '^gpart resize -i 2 vtbd2$' "$d/cmds.log" \
        && grep -q '^growfs -y /$' "$d/cmds.log" \
        && grep -q '\[ResizeZfs\] \[RES:CHANGED\] \[RC:0\]' "$LOG"
}

# ---------------------------------------------------------------- 3
# Ambiguity & unsafe topology refusals: exit 1, resize.failed.*, 0 mutating commands
t03() {
    _refuse_check() {
        _rc=0
        PATH="$BIN:$PATH" sh "$MODDIR/ResizeZfs" || _rc=$?
        [ "$_rc" -eq 1 ] \
            && [ "$(mutating_calls_count)" -eq 0 ] \
            && [ "$(ev_count -name 'resize.failed.*')" -eq 1 ] \
            && assert_all_lines_unified "$LOG" \
            && grep -q '\[ERROR\].*\[ResizeZfs\]' "$LOG"
    }

    # (a) ZFS mirror
    setup_sandbox t03a
    init_zfs_single vtbd0 pfSense 4 1000000 0
    cat > "$d/pfSense.status" <<'EOF'
  pool: pfSense
 state: ONLINE
config:

	NAME        STATE     READ WRITE CKSUM
	pfSense     ONLINE       0     0     0
	  mirror-0  ONLINE       0     0     0
	    /dev/vtbd0p4  ONLINE   0     0     0
	    /dev/vtbd1p4  ONLINE   0     0     0

errors: No known data errors
EOF
    _refuse_check || return 1

    # (b) ZFS multi-vdev stripe
    setup_sandbox t03b
    init_zfs_single vtbd0 pfSense 4 1000000 0
    cat > "$d/pfSense.status" <<'EOF'
  pool: pfSense
 state: ONLINE
config:

	NAME        STATE     READ WRITE CKSUM
	pfSense     ONLINE       0     0     0
	  /dev/vtbd0p4  ONLINE   0     0     0
	  /dev/vtbd1p4  ONLINE   0     0     0

errors: No known data errors
EOF
    _refuse_check || return 1

    # (c) Unhealthy ZFS pool (DEGRADED)
    setup_sandbox t03c
    init_zfs_single vtbd0 pfSense 4 1000000 0
    state_set POOL_pfSense_HEALTH DEGRADED
    _refuse_check || return 1

    # (d) GELI-encrypted root (/dev/vtbd0p4.eli)
    setup_sandbox t03d
    init_ufs_single vtbd0 4 1000000 0 1000 2000 "/dev/vtbd0p4.eli"
    _refuse_check || return 1

    # (e) Generic glabel (/dev/label/rootfs stores metadata in last sector)
    setup_sandbox t03e
    init_ufs_single vtbd0 2 1000000 0 1000 2000 "/dev/label/rootfs"
    printf 'label/rootfs  N/A  vtbd0p2\n' > "$d/glabel.lines"
    _refuse_check || return 1

    # (f) MBR / BSD slice (/dev/vtbd0s1a)
    setup_sandbox t03f
    init_ufs_single vtbd0 2 1000000 0 1000 2000 "/dev/vtbd0s1a"
    _refuse_check || return 1

    # (g) Partition type mismatch (mount reports ufs, GPT partition is freebsd-swap)
    setup_sandbox t03g
    init_ufs_single vtbd0 2 1000000 0 1000 2000 "/dev/vtbd0p2"
    state_set PART_vtbd0_2_TYPE freebsd-swap
    _refuse_check || return 1

    # (h) Ambiguous glabel (2 components) and ambiguous mount -p (2 '/' mounts)
    setup_sandbox t03h1
    init_ufs_single vtbd0 2 1000000 0 1000 2000 "/dev/gpt/rootfs"
    printf 'gpt/rootfs  N/A  vtbd0p2\ngpt/rootfs  N/A  vtbd1p2\n' > "$d/glabel.lines"
    _refuse_check || return 1

    setup_sandbox t03h2
    init_ufs_single vtbd0 2 1000000 0 1000 2000 "/dev/vtbd0p2"
    printf '/dev/vtbd1p2 / ufs rw 1 1\n' >> "$d/mount.lines"
    _refuse_check || return 1

    # (i) ZFS special vdev class -> refused
    setup_sandbox t03i
    init_zfs_single vtbd0 pfSense 4 1000000 0
    cat > "$d/pfSense.status" <<'EOF'
  pool: pfSense
 state: ONLINE
config:

	NAME        STATE     READ WRITE CKSUM
	pfSense     ONLINE       0     0     0
	  /dev/vtbd0p4  ONLINE   0     0     0
	special
	  /dev/nvd0p1   ONLINE   0     0     0

errors: No known data errors
EOF
    _refuse_check
}

# ---------------------------------------------------------------- 4
# Blocking partition after root (p2 freebsd-ufs followed by p3 freebsd-swap, free space after p3)
t04() {
    setup_sandbox t04
    init_ufs_single ada0 2 0 0 10000000 10000000 "/dev/ada0p2"
    state_set DISK_ada0_PARTS "1 2 3"
    state_set DISK_ada0_TOTAL 40000000
    state_set DISK_ada0_VISIBLE_END 40000040
    state_set PART_ada0_3_START 20532520
    state_set PART_ada0_3_SIZE 2097152
    state_set PART_ada0_3_TYPE freebsd-swap

    PATH="$BIN:$PATH" sh "$MODDIR/ResizeZfs" || return 1
    assert_all_lines_unified "$LOG" \
        && [ "$(mutating_calls_count)" -eq 0 ] \
        && grep -q '\[WARN\].*\[ResizeZfs\] \[RES:SKIPPED\] \[RC:0\]' "$LOG" \
        && ! grep -q '\[RES:CHANGED\]' "$LOG"
}

# ---------------------------------------------------------------- 5
# Idempotency on ZFS: only the repeatable zpool online -e runs (no gpart, no queue records), RES:UNCHANGED, rc=0
t05() {
    setup_sandbox t05
    init_zfs_single vtbd0 pfSense 4 0 0 20000000000 20000000000
    PATH="$BIN:$PATH" sh "$MODDIR/ResizeZfs" || return 1
    assert_all_lines_unified "$LOG" \
        && [ "$(mutating_calls_count)" -eq 1 ] \
        && grep -q '^zpool online -e pfSense /dev/vtbd0p4$' "$d/cmds.log" \
        && [ "$(ev_count -name 'resize.*')" -eq 0 ] \
        && grep -q '\[ResizeZfs\] \[RES:UNCHANGED\] \[RC:0\]' "$LOG"
}

# ---------------------------------------------------------------- 6
# Strict idempotency on UFS: growfs -N says equal -> 0 growfs -y / gpart calls, RES:UNCHANGED, rc=0
t06() {
    setup_sandbox t06
    init_ufs_single nda0 2 0 0 10000000 10000000 "/dev/nda0p2"
    PATH="$BIN:$PATH" sh "$MODDIR/ResizeZfs" || return 1
    assert_all_lines_unified "$LOG" \
        && [ "$(mutating_calls_count)" -eq 0 ] \
        && grep -q '^growfs -N /$' "$d/cmds.log" \
        && grep -q '\[ResizeZfs\] \[RES:UNCHANGED\] \[RC:0\]' "$LOG"
}

# ---------------------------------------------------------------- 7
# Before/after actual size verification catches silent non-growth
t07() {
    # (a) zpool online -e exits 0 yet size unchanged & expandsize > 0 -> ERROR, rc=1
    setup_sandbox t07a
    init_zfs_single vtbd0 pfSense 4 20971520 0 20000000000 30000000000
    export MOCK_ZPOOL_NO_EFFECT=1
    _rc=0; PATH="$BIN:$PATH" sh "$MODDIR/ResizeZfs" || _rc=$?
    [ "$_rc" -eq 1 ] && assert_all_lines_unified "$LOG" \
        && grep -q '\[ERROR\].*\[ResizeZfs\] \[RES:ERROR\] \[RC:1\]' "$LOG" \
        && ! grep -q '\[RES:CHANGED\]' "$LOG" || return 1

    # (b) growfs -y exits 0 yet df -k / blocks unchanged -> ERROR, rc=1
    setup_sandbox t07b
    init_ufs_single nda0 2 10485760 0 10000000 15000000 "/dev/nda0p2"
    export MOCK_GROWFS_NO_EFFECT=1
    _rc=0; PATH="$BIN:$PATH" sh "$MODDIR/ResizeZfs" || _rc=$?
    [ "$_rc" -eq 1 ] && assert_all_lines_unified "$LOG" \
        && grep -q '\[ERROR\].*\[ResizeZfs\] \[RES:ERROR\] \[RC:1\]' "$LOG" \
        && ! grep -q '\[RES:CHANGED\]' "$LOG" || return 1

    # (c) gpart recover exits 0 yet [CORRUPT] remains -> ERROR, rc=1
    setup_sandbox t07c
    init_zfs_single vtbd0 pfSense 4 20971520 1 20000000000 30000000000
    export MOCK_RECOVER_NO_EFFECT=1
    _rc=0; PATH="$BIN:$PATH" sh "$MODDIR/ResizeZfs" || _rc=$?
    [ "$_rc" -eq 1 ] && assert_all_lines_unified "$LOG" \
        && grep -q '\[ERROR\].*\[ResizeZfs\] \[RES:ERROR\] \[RC:1\]' "$LOG" \
        && ! grep -q 'gpart resize' "$d/cmds.log" || return 1

    # (d) gpart resize rc=1 ENOSPC when >= 2048 free sectors remain -> ERROR, rc=1 (never false UNCHANGED)
    unset MOCK_RECOVER_NO_EFFECT
    setup_sandbox t07d
    init_zfs_single vtbd0 pfSense 4 20971520 0 20000000000 30000000000
    export MOCK_RESIZE_ENOSPC=1
    _rc=0; PATH="$BIN:$PATH" sh "$MODDIR/ResizeZfs" || _rc=$?
    [ "$_rc" -eq 1 ] && assert_all_lines_unified "$LOG" \
        && grep -q '\[ERROR\].*\[ResizeZfs\] \[RES:ERROR\] \[RC:1\]' "$LOG" \
        && ! grep -q 'RES:UNCHANGED' "$LOG"
}

# ---------------------------------------------------------------- 8
# OpenZFS autoexpand=on: gpart resize already expands pool before zpool online -e
t08() {
    setup_sandbox t08
    init_zfs_single vtbd0 pfSense 4 20971520 0 20000000000 30000000000
    state_set POOL_pfSense_AUTOEXPAND 1
    PATH="$BIN:$PATH" sh "$MODDIR/ResizeZfs" || return 1
    assert_all_lines_unified "$LOG" \
        && grep -q '\[ResizeZfs\] \[RES:CHANGED\] \[RC:0\]' "$LOG" \
        && [ "$(state_get POOL_pfSense_SIZE)" = "30000000000" ]
}

# ---------------------------------------------------------------- 9
# Partial expansion recovery (ZFS): GPT already resized (FREE=0), expandsize > 0 -> RECOVERED
t09() {
    setup_sandbox t09
    init_zfs_single vtbd0 pfSense 4 0 0 20000000000 30000000000
    state_set POOL_pfSense_EXPAND 10000000000
    PATH="$BIN:$PATH" sh "$MODDIR/ResizeZfs" || return 1
    assert_all_lines_unified "$LOG" \
        && ! grep -qE '^gpart (recover|resize)' "$d/cmds.log" \
        && grep -q '^zpool online -e pfSense /dev/vtbd0p4$' "$d/cmds.log" \
        && grep -q '\[ResizeZfs\] \[RES:RECOVERED\] \[RC:0\]' "$LOG" \
        && [ "$(state_get POOL_pfSense_SIZE)" = "30000000000" ]
}

# ---------------------------------------------------------------- 10
# Partial expansion recovery (UFS): GPT already resized (FREE=0), growfs -N growable -> RECOVERED
t10() {
    setup_sandbox t10
    init_ufs_single nda0 2 0 0 10000000 15000000 "/dev/nda0p2"
    PATH="$BIN:$PATH" sh "$MODDIR/ResizeZfs" || return 1
    assert_all_lines_unified "$LOG" \
        && ! grep -qE '^gpart (recover|resize)' "$d/cmds.log" \
        && grep -q '^growfs -y /$' "$d/cmds.log" \
        && grep -q '\[ResizeZfs\] \[RES:RECOVERED\] \[RC:0\]' "$LOG" \
        && [ "$(state_get UFS_BLOCKS)" = "15000000" ] || return 1

    # Sub-cylinder (< 2048 sector) partition delta where growfs -y / exits 1 "not larger than" -> UNCHANGED, rc=0
    setup_sandbox t10b
    init_ufs_single nda0 2 512 0 10000000 10000000 "/dev/nda0p2"
    export MOCK_GROWFS_NOT_LARGER=1
    PATH="$BIN:$PATH" sh "$MODDIR/ResizeZfs" || return 1
    assert_all_lines_unified "$LOG" \
        && grep -q '\[ResizeZfs\] \[RES:UNCHANGED\] \[RC:0\]' "$LOG" \
        && ! grep -q '\[ERROR\]' "$LOG"
}

# ---------------------------------------------------------------- 11
# Partial expansion recovery after gpart recover only (not CORRUPT, FREE > 0)
t11() {
    setup_sandbox t11
    init_zfs_single vtbd0 pfSense 4 20971520 0 20000000000 30000000000
    PATH="$BIN:$PATH" sh "$MODDIR/ResizeZfs" || return 1
    assert_all_lines_unified "$LOG" \
        && ! grep -q '^gpart recover' "$d/cmds.log" \
        && grep -q '^gpart resize -i 4 vtbd0$' "$d/cmds.log" \
        && grep -q '^zpool online -e pfSense /dev/vtbd0p4$' "$d/cmds.log" \
        && grep -q '\[ResizeZfs\] \[RES:CHANGED\] \[RC:0\]' "$LOG"
}

# ---------------------------------------------------------------- 12
# SIGKILL mid-operation recovery without new external event via queue-runner.sh
t12() {
    setup_sandbox t12
    init_zfs_single vtbd0 pfSense 4 20971520 0 20000000000 30000000000
    export MOCK_KILL_AFTER_RESIZE=1
    _rc=0
    PATH="$BIN:$PATH" sh "$MODDIR/ResizeZfs" || _rc=$?
    unset MOCK_KILL_AFTER_RESIZE

    [ "$_rc" -ne 0 ] \
        && resize_lock_free \
        && [ "$(ev_count -name 'resize.inflight.*')" -eq 1 ] \
        && [ "$(state_get POOL_pfSense_SIZE)" = "20000000000" ] || return 1

    # queue-runner.sh recovers orphaned resize.inflight.* automatically without a new devd event
    PATH="$BIN:$PATH" sh "$MODDIR/queue-runner.sh" || return 1
    assert_all_lines_unified "$LOG" \
        && [ "$(ev_count -name 'resize.*')" -eq 0 ] \
        && [ "$(state_get POOL_pfSense_SIZE)" = "30000000000" ] \
        && grep -q '\[queue-runner.sh\] \[RES:RECOVERED\]' "$LOG" \
        && grep -q '\[ResizeZfs\] \[RES:RECOVERED\] \[RC:0\]' "$LOG"
}

# ---------------------------------------------------------------- 13
# SIGTERM while holding PFCTX_RESIZE_LOCK keeps the resize.inflight.* marker, releases fd 6, recovers via queue-runner
t13() {
    setup_sandbox t13
    init_zfs_single vtbd0 pfSense 4 20971520 0 20000000000 30000000000
    cat > "$d/sig_hook.sh" <<EOF
if mkdir "$d/sig_once" 2>/dev/null; then : > "$d/sig.ready"; while [ ! -e "$d/sig.go" ]; do sleep 0.05; done; fi
EOF
    export MOCK_GPART_SHOW_HOOK=". $d/sig_hook.sh"
    t_php_has_pcntl "$PHP_REAL" || { skip_case "php has no pcntl: cannot reset SIGTERM for the background run"; return; }
    t_exec_dfl "$PHP_REAL" TERM "$MODDIR/ResizeZfs" &
    _rzp=$!
    wait_for_file "$d/sig.ready" || { : > "$d/sig.go"; kill "$_rzp" 2>/dev/null; return 1; }
    kill -TERM "$_rzp"
    : > "$d/sig.go"
    _trc=0; wait "$_rzp" 2>/dev/null || _trc=$?
    unset MOCK_GPART_SHOW_HOOK

    [ "$_trc" -eq 143 ] \
        && resize_lock_free \
        && [ "$(ev_count -name 'resize.ev.*')" -eq 0 ] \
        && [ "$(ev_count -name 'resize.inflight.*')" -eq 1 ] || return 1

    PATH="$BIN:$PATH" sh "$MODDIR/queue-runner.sh" || return 1
    assert_all_lines_unified "$LOG" \
        && [ "$(ev_count -name 'resize.*')" -eq 0 ] \
        && [ "$(state_get POOL_pfSense_SIZE)" = "30000000000" ]
}

# ---------------------------------------------------------------- 14
# Concurrent GEOM SIZECHANGE events: #2 returns 75 + enqueues resize.ev.*, queue-runner then grows the pool to 40G
t14() {
    setup_sandbox t14
    init_zfs_single vtbd0 pfSense 4 20971520 0 20000000000 30000000000
    cat > "$d/rz_hook.sh" <<EOF
if mkdir "$d/conc_once" 2>/dev/null; then : > "$d/rz1.ready"; while [ ! -e "$d/rz1.go" ]; do sleep 0.05; done; fi
EOF
    export MOCK_RESIZE_HOOK=". $d/rz_hook.sh"
    PFCTX_EVENT_TYPE=devd_geom PFCTX_GEOM_CDEV=vtbd0 PATH="$BIN:$PATH" sh "$MODDIR/ResizeZfs" &
    _p1=$!
    wait_for_file "$d/rz1.ready" || { : > "$d/rz1.go"; kill "$_p1" 2>/dev/null; return 1; }

    # While #1 is resizing 20G -> 30G, disk expands again 30G -> 40G and #2 fires
    state_set DISK_vtbd0_TOTAL 82553640
    state_set DISK_vtbd0_VISIBLE_END 82553680
    state_set POOL_pfSense_TARGET_SIZE 40000000000
    _rc2=0
    PFCTX_EVENT_TYPE=devd_geom PFCTX_GEOM_CDEV=vtbd0 PATH="$BIN:$PATH" sh "$MODDIR/ResizeZfs" || _rc2=$?
    : > "$d/rz1.go"
    wait "$_p1" || return 1

    [ "$_rc2" -eq 75 ] \
        && resize_lock_free \
        && [ "$(ev_count -name 'resize.ev.*')" -eq 1 ] \
        && grep -q '\[RES:DEFERRED\] \[RC:75\]' "$LOG" || return 1
    PATH="$BIN:$PATH" sh "$MODDIR/queue-runner.sh" || return 1
    assert_all_lines_unified "$LOG" \
        && [ "$(ev_count -name 'resize.*')" -eq 0 ] \
        && [ "$(state_get POOL_pfSense_SIZE)" = "40000000000" ]
}

# ---------------------------------------------------------------- 15
# One pass per run: an event that arrives during it stays queued and is finished by queue-runner.sh
t15() {
    setup_sandbox t15
    init_zfs_single vtbd0 pfSense 4 20971520 0 20000000000 30000000000
    cat > "$d/rz_hook.sh" <<EOF
if mkdir "$d/s0" 2>/dev/null; then
    printf 'state=PENDING\ntype=devd_geom\npid=100\nreason=late\ncreated_at=1001\nattempts=0\nnext_retry_at=0\n' > "$PFCTX_EVENT_DIR/resize.ev.1001.100.0"
fi
EOF
    export MOCK_GPART_SHOW_HOOK=". $d/rz_hook.sh"
    PATH="$BIN:$PATH" sh "$MODDIR/ResizeZfs" || return 1
    unset MOCK_GPART_SHOW_HOOK
    # One pass only: the event that arrived during it stays queued.
    [ "$(grep -c '^zpool online -e' "$d/cmds.log")" -eq 1 ] \
        && [ "$(ev_count -name 'resize.ev.*')" -eq 1 ] \
        && [ "$(ev_count -name 'resize.inflight.*')" -eq 0 ] || return 1
    state_set DISK_vtbd0_TOTAL 102553640
    state_set DISK_vtbd0_VISIBLE_END 102553680
    state_set POOL_pfSense_TARGET_SIZE 50000000000
    PATH="$BIN:$PATH" sh "$MODDIR/queue-runner.sh" || return 1
    assert_all_lines_unified "$LOG" \
        && [ "$(ev_count -name 'resize.*')" -eq 0 ] \
        && [ "$(state_get POOL_pfSense_SIZE)" = "50000000000" ]
}

# ---------------------------------------------------------------- 16
# pkg transaction DEFERRED/rc=75 -> automatic recovery via queue-runner.sh without new external event
t16() {
    setup_sandbox t16
    init_zfs_single vtbd0 pfSense 4 20971520 0 20000000000 30000000000
    cp "$(command -v sleep)" "$BIN/pkg"
    "$BIN/pkg" 15 &
    _pkg_pid=$!
    wait_for_process_comm "$_pkg_pid" pkg || { kill "$_pkg_pid" 2>/dev/null; wait "$_pkg_pid" 2>/dev/null; return 1; }
    printf 'pkg_pid=%s\nphase=upgrade\ncreated_at=%s\n' "$_pkg_pid" "$(pfctx_now_epoch 2>/dev/null || echo 1000)" > "$PFCTX_PKG_BUSY_FILE"

    _rc=0
    PFCTX_EVENT_TYPE=devd_geom PATH="$BIN:$PATH" sh "$MODDIR/ResizeZfs" || _rc=$?
    [ "$_rc" -eq 75 ] \
        && [ "$(mutating_calls_count)" -eq 0 ] \
        && [ "$(ev_count -name 'resize.ev.*')" -eq 1 ] \
        && grep -q '\[RES:DEFERRED\] \[RC:75\]' "$LOG" || { kill "$_pkg_pid" 2>/dev/null; return 1; }

    # While pkg is still active, queue-runner must skip cleanly without dropping resize.ev.*
    PATH="$BIN:$PATH" sh "$MODDIR/queue-runner.sh" || { kill "$_pkg_pid" 2>/dev/null; return 1; }
    [ "$(ev_count -name 'resize.ev.*')" -eq 1 ] && [ "$(mutating_calls_count)" -eq 0 ] || { kill "$_pkg_pid" 2>/dev/null; return 1; }

    # pkg finishes -> queue-runner automatically runs ResizeZfs with NO new devd event!
    kill "$_pkg_pid" 2>/dev/null || true
    wait "$_pkg_pid" 2>/dev/null || true
    rm -f "$PFCTX_PKG_BUSY_FILE"

    PATH="$BIN:$PATH" sh "$MODDIR/queue-runner.sh" || return 1
    assert_all_lines_unified "$LOG" \
        && [ "$(ev_count -name 'resize.*')" -eq 0 ] \
        && [ "$(state_get POOL_pfSense_SIZE)" = "30000000000" ]
}

# ---------------------------------------------------------------- 17
# Strict ResizeZfs -> ContextOnly order on boot AND on deferred queue-runner recovery
t17() {
    setup_sandbox t17
    init_zfs_single vtbd0 pfSense 4 20971520 0 20000000000 30000000000
    cat > "$CTX" <<'EOF'
SET_HOSTNAME="order-72"
EOF
    cat > "$d/rz_wrap" <<EOF
#!/bin/sh
_r=0
"$MODDIR/ResizeZfs" "\$@" || _r=\$?
echo "RZ:\$_r" >> "$d/seq.log"
exit "\$_r"
EOF
    cat > "$d/ctx_wrap" <<EOF
#!/bin/sh
_r=0
"$d/ContextOnly" "\$@" || _r=\$?
echo "CTX:\$_r" >> "$d/seq.log"
exit "\$_r"
EOF
    chmod +x "$d/rz_wrap" "$d/ctx_wrap"

    # (a) Active pkg.busy during boot -> both deferred (75), boot state=DEFERRED, both queued
    cp "$(command -v sleep)" "$BIN/pkg"
    "$BIN/pkg" 15 &
    _pkg_pid=$!
    wait_for_process_comm "$_pkg_pid" pkg || { kill "$_pkg_pid" 2>/dev/null; wait "$_pkg_pid" 2>/dev/null; return 1; }
    printf 'pkg_pid=%s\nphase=install\ncreated_at=1000\n' "$_pkg_pid" > "$PFCTX_PKG_BUSY_FILE"
    PFCTX_RESIZE_BIN="$d/rz_wrap" PFCTX_CONTEXT_BIN="$d/ctx_wrap" sh "$d/pfcontext.sh" start || { kill "$_pkg_pid" 2>/dev/null; return 1; }
    _wi=0
    while [ "$_wi" -lt 100 ]; do
        grep -q 'state=DEFERRED' "$PFCTX_BOOT_STATE" 2>/dev/null && break
        sleep 0.05
        _wi=$((_wi + 1))
    done
    grep -q 'state=DEFERRED' "$PFCTX_BOOT_STATE" \
        && [ "$(ev_count -name 'resize.ev.*')" -ge 1 ] \
        && [ "$(ev_count -name 'ev.*')" -ge 1 ] || { kill "$_pkg_pid" 2>/dev/null; return 1; }

    kill "$_pkg_pid" 2>/dev/null || true
    wait "$_pkg_pid" 2>/dev/null || true
    rm -f "$PFCTX_PKG_BUSY_FILE"
    : > "$d/seq.log"

    # (b) queue-runner executes ResizeZfs strictly before ContextOnly
    PFCTX_RESIZE_BIN="$d/rz_wrap" PFCTX_CONTEXT_BIN="$d/ctx_wrap" sh "$MODDIR/queue-runner.sh" || return 1
    _seq=$(tr '\n' ',' < "$d/seq.log")
    [ "$_seq" = "RZ:0,CTX:0," ] \
        && [ "$(ev_count -name 'resize.*')" -eq 0 ] \
        && [ "$(ev_count -name 'ev.*')" -eq 0 ] \
        && [ "$(state_get POOL_pfSense_SIZE)" = "30000000000" ] \
        && [ "$(cat "$d/hostname")" = "order-72" ] || return 1

    # (c) ResizeZfs failure in queue-runner does NOT block queued ContextOnly
    : > "$d/seq.log"
    printf 'state=PENDING\ntype=boot\npid=1\nreason=test\ncreated_at=1000\nattempts=0\nnext_retry_at=0\n' > "$PFCTX_EVENT_DIR/resize.ev.1"
    printf 'state=PENDING\ntype=boot\npid=1\ncreated_at=1000\nattempts=0\nnext_retry_at=0\n' > "$PFCTX_EVENT_DIR/ev.1"
    cat > "$CTX" <<'EOF'
SET_HOSTNAME="ctx-after-rz-fail"
EOF
    export MOCK_MOUNT_P_FAIL=1
    _qrc=0
    PFCTX_RESIZE_BIN="$d/rz_wrap" PFCTX_CONTEXT_BIN="$d/ctx_wrap" sh "$MODDIR/queue-runner.sh" || _qrc=$?
    unset MOCK_MOUNT_P_FAIL
    _seq2=$(tr '\n' ',' < "$d/seq.log")
    assert_all_lines_unified "$LOG" \
        && [ "$_qrc" -ne 0 ] && [ "$_seq2" = "RZ:1,CTX:0," ] && [ "$(cat "$d/hostname")" = "ctx-after-rz-fail" ]
}

# ---------------------------------------------------------------- 18
# Transient error backoff (resize.retry.* -> resize.failed.*) & permanent failure non-looping
t18() {
    setup_sandbox t18
    init_zfs_single vtbd0 pfSense 4 20971520 0 20000000000 30000000000
    export PFCTX_MAX_RETRIES=2
    export PFCTX_RETRY_BASE_DELAY=60
    export PFCTX_NOW_EPOCH=1000
    export MOCK_ZPOOL_FAIL=1

    _rc1=0; PATH="$BIN:$PATH" sh "$MODDIR/ResizeZfs" || _rc1=$?
    [ "$_rc1" -eq 1 ] && [ "$(ev_count -name 'resize.retry.*')" -eq 1 ] && [ "$(ev_count -name 'resize.failed.*')" -eq 0 ] || return 1

    # Before next_retry_at=1060 -> queue-runner must NOT launch ResizeZfs
    : > "$d/cmds.log"
    export PFCTX_NOW_EPOCH=1030
    PATH="$BIN:$PATH" sh "$MODDIR/queue-runner.sh" || return 1
    [ ! -s "$d/cmds.log" ] || return 1

    # At next_retry_at=1060 -> attempt 2 hits max_retries=2 -> promoted to resize.failed.*
    export PFCTX_NOW_EPOCH=1060
    _rc2=0; PATH="$BIN:$PATH" sh "$MODDIR/queue-runner.sh" || _rc2=$?
    [ "$_rc2" -ne 0 ] && [ "$(ev_count -name 'resize.retry.*')" -eq 0 ] && [ "$(ev_count -name 'resize.failed.*')" -eq 1 ] || return 1

    # Further ticks do NOT loop on resize.failed.*
    : > "$d/cmds.log"
    export PFCTX_NOW_EPOCH=2000
    PATH="$BIN:$PATH" sh "$MODDIR/queue-runner.sh" || return 1
    assert_all_lines_unified "$LOG" && [ ! -s "$d/cmds.log" ]
}

# ---------------------------------------------------------------- 19
# devd multi-driver regex contract, symlink rejection, and non-resizable root (tmpfs/cd9660)
t19() {
    # (a) devd/context.conf matches vtbd0, da0, ada0, nda0, nvd0, xbd0; rejects vtbd0p4
    _rx=$(sed -n 's/.*match "cdev"[[:space:]]*"\([^"]*\)".*/\1/p' "$DEVD_CONF" | grep -v 'iso9660' | head -n 1)
    [ -n "$_rx" ] || return 1
    for _ok in vtbd0 da0 ada1 nda0 nvd0 xbd0; do
        printf '%s\n' "$_ok" | grep -Eq "^${_rx}\$" || return 1
    done
    ! printf 'vtbd0p4\n' | grep -Eq "^${_rx}\$" || return 1
    grep -q 'PFCTX_GEOM_CDEV=\$cdev' "$DEVD_CONF" || return 1

    # (b) Symlink rejection on PFCTX_EVENT_DIR and PFCTX_RESIZE_LOCK
    setup_sandbox t19b
    ln -s "$d/evil_ev" "$d/sym_ev"
    _rc_ev=0; PFCTX_EVENT_DIR="$d/sym_ev" PATH="$BIN:$PATH" sh "$MODDIR/ResizeZfs" || _rc_ev=$?
    [ "$_rc_ev" -eq 1 ] && [ ! -e "$d/evil_ev" ] || return 1

    ln -s "$d/evil_lock" "$d/sym_lock"
    _rc_lk=0; PFCTX_RESIZE_LOCK="$d/sym_lock" PATH="$BIN:$PATH" sh "$MODDIR/ResizeZfs" || _rc_lk=$?
    [ "$_rc_lk" -eq 1 ] && [ ! -e "$d/evil_lock" ] || return 1

    # (c) Non-resizable root (tmpfs / cd9660) -> SKIPPED, rc=0, 0 mutating calls
    setup_sandbox t19c
    printf 'tmpfs / tmpfs rw 0 0\n' > "$d/mount.lines"
    PATH="$BIN:$PATH" sh "$MODDIR/ResizeZfs" || return 1
    assert_all_lines_unified "$LOG" \
        && [ "$(mutating_calls_count)" -eq 0 ] \
        && grep -q '\[ResizeZfs\] \[RES:SKIPPED\] \[RC:0\]' "$LOG"
}

# ---------------------------------------------------------------- 20
# queue-runner.sh SIGTERM/SIGINT under PFCTX_RESIZE_LOCK + ContextOnly control-var protection
t20() {
    setup_sandbox t20
    printf 'state=PENDING\ntype=devd_geom\npid=1\nreason=sig\ncreated_at=1000\nattempts=0\nnext_retry_at=0\n' > "$PFCTX_EVENT_DIR/resize.ev.1"
    cat > "$d/rz_stub" <<EOF
#!/bin/sh
echo "SHOULD_NOT_RUN" > "$d/rz_stub.ran"
exit 0
EOF
    chmod +x "$d/rz_stub"

    # Hold PFCTX_RESIZE_LOCK briefly? Actually hook queue-runner under fd 6 via PATH flock wrapper
    mv "$BIN/$T_LOCK_TOOL" "$BIN/$T_LOCK_TOOL.real"
    cat > "$BIN/$T_LOCK_TOOL" <<EOF
#!/bin/sh
# The lock target is a path argument or, in fd form, an inherited descriptor (compared with the resize
# lock by dev:inode through php://fd: FreeBSD has no /proc).
_hit=0
for _fa in "\$@"; do
    case "\$_fa" in
        *pfcontext.resize.lock*) _hit=1 ;;
        ''|*[!0-9]*) ;;
        *) "$PHP_REAL" -r '\$a = @fstat(@fopen("php://fd/" . \$argv[1], "r")); \$b = @stat(\$argv[2]);
               exit(\$a && \$b && \$a["dev"] === \$b["dev"] && \$a["ino"] === \$b["ino"] ? 0 : 1);' \
               "\$_fa" "$PFCTX_RESIZE_LOCK" 2>/dev/null && _hit=1 ;;
    esac
done
if [ "\$_hit" -eq 1 ]; then
    if mkdir "$d/qr_rz_once" 2>/dev/null; then
        "$BIN/$T_LOCK_TOOL.real" "\$@" &
        _fp=\$!
        : > "$d/qr_rz.ready"
        while [ ! -e "$d/qr_rz.go" ]; do sleep 0.05; done
        wait "\$_fp"
        exit \$?
    fi
fi
exec "$BIN/$T_LOCK_TOOL.real" "\$@"
EOF
    chmod +x "$BIN/$T_LOCK_TOOL"

    t_php_has_pcntl "$PHP_REAL" || { skip_case "php has no pcntl: cannot reset SIGTERM for the background run"; return; }
    ( PFCTX_RESIZE_BIN="$d/rz_stub"; export PFCTX_RESIZE_BIN; t_exec_dfl "$PHP_REAL" TERM "$MODDIR/queue-runner.sh" ) &
    _qp=$!
    wait_for_file "$d/qr_rz.ready" || { : > "$d/qr_rz.go"; kill "$_qp" 2>/dev/null; return 1; }
    kill -TERM "$_qp"
    : > "$d/qr_rz.go"
    _qrc=0; wait "$_qp" 2>/dev/null || _qrc=$?
    mv -f "$BIN/$T_LOCK_TOOL.real" "$BIN/$T_LOCK_TOOL"

    [ "$_qrc" -eq 143 ] \
        && [ ! -e "$d/rz_stub.ran" ] \
        && resize_lock_free \
        && grep -q 'Interrupted by signal TERM' "$LOG" || return 1

    # ContextOnly protects PFCTX_RESIZE_LOCK and PFCTX_EVENT_DIR from malicious context.sh override
    cat > "$CTX" <<EOF
PFCTX_RESIZE_LOCK="$d/evil_rz.lock"
PFCTX_EVENT_DIR="$d/evil_ev_dir"
SET_HOSTNAME="safe-vars-72"
EOF
    PATH="$BIN:$PATH" sh "$d/ContextOnly" || return 1
    assert_all_lines_unified "$LOG" \
        && [ ! -e "$d/evil_rz.lock" ] && [ ! -e "$d/evil_ev_dir" ] && [ "$(cat "$d/hostname")" = "safe-vars-72" ]
}

# ---------------------------------------------------------------- 21
# D-02 RED/GREEN: SIGKILL of ResizeZfs parent while gpart resize is still running MUST keep
# PFCTX_RESIZE_LOCK held until the mutator child exits, preventing concurrent disk mutations.
t21() {
    setup_sandbox t21
    init_zfs_single vtbd0 pfSense 4 20971520 0 20000000000 30000000000

    mv "$BIN/gpart" "$BIN/gpart.real"
    cat > "$BIN/gpart" <<EOF
#!/bin/sh
if [ "\${1:-}" = "resize" ] && mkdir "$d/mutator_once" 2>/dev/null; then
    echo "\$\$" > "$d/mutator.pid"
    : > "$d/mutator.running"
    while [ ! -e "$d/mutator.go" ]; do sleep 0.05; done
fi
exec "$BIN/gpart.real" "\$@"
EOF
    chmod +x "$BIN/gpart"

    PATH="$BIN:$PATH" sh "$MODDIR/ResizeZfs" &
    _p1=$!
    wait_for_file "$d/mutator.running" || { : > "$d/mutator.go"; kill -9 "$_p1" 2>/dev/null; return 1; }

    # Kill parent ResizeZfs with SIGKILL while gpart resize mutator is STILL alive
    kill -9 "$_p1" 2>/dev/null || true
    wait "$_p1" 2>/dev/null || true
    sleep 0.15

    # Lock MUST still be held by the surviving mutator; a 2nd ResizeZfs MUST defer (rc=75)
    _lock_still_held=0
    resize_lock_free || _lock_still_held=1
    _rc2=0
    PATH="$BIN:$PATH" PFCTX_EVENT_TYPE="devd_geom" sh "$MODDIR/ResizeZfs" || _rc2=$?

    # Now let the surviving mutator finish and exit
    _mpid=$(cat "$d/mutator.pid" 2>/dev/null || echo "")
    : > "$d/mutator.go"
    wait_for_pid_exit "$_mpid" || true
    sleep 0.2
    mv -f "$BIN/gpart.real" "$BIN/gpart"

    _lock_released=0
    resize_lock_free && _lock_released=1

    # queue-runner.sh must now recover cleanly and finish ZFS expansion
    PATH="$BIN:$PATH" sh "$MODDIR/queue-runner.sh" || return 1

    [ "$_lock_still_held" -eq 1 ] \
        && [ "$_rc2" -eq 75 ] \
        && [ "$_lock_released" -eq 1 ] \
        && [ "$(state_get POOL_pfSense_SIZE)" = "30000000000" ]
}

# ---------------------------------------------------------------- 22
# D-15 RED/GREEN: >2 TiB GPT geometry (no 32-bit awk overflow), 4Kn sector size
# (diskinfo -> 4096B -> 256-sector alignment), and bounded GEOM retaste lag retry.
t22() {
    # (a) >2 TiB disk (4 TiB+ total sectors > 2^32) expands cleanly without awk %d overflow
    setup_sandbox t22a
    init_zfs_single vtbd0 pfSense 4 2147483648 0 2199023255552 3298534883328
    state_set PART_vtbd0_4_SIZE 4294967296
    state_set DISK_vtbd0_TOTAL 6444033064
    state_set DISK_vtbd0_VISIBLE_END 6444033104
    PATH="$BIN:$PATH" sh "$MODDIR/ResizeZfs" || return 1
    assert_all_lines_unified "$LOG" \
        && grep -q '^gpart resize -i 4 vtbd0$' "$d/cmds.log" \
        && grep -q '\[ResizeZfs\] \[RES:CHANGED\] \[RC:0\]' "$LOG" \
        && [ "$(state_get POOL_pfSense_SIZE)" = "3298534883328" ] || return 1

    # (b) 4Kn disk (diskinfo sectorsize=4096 -> min_align=256 sectors):
    # 512-sector growth is 2 MiB (>= 256), so growfs "not larger than" MUST fail closed,
    # whereas normal growfs succeeds.
    setup_sandbox t22b
    init_ufs_single nda0 2 512 0 10000000 10002048 "/dev/nda0p2"
    cat > "$BIN/diskinfo" <<'EOF'
#!/bin/sh
printf '%s\t4096\t40960000000\t10000000\t0\t0\n' "${1:-nda0}"
exit 0
EOF
    chmod +x "$BIN/diskinfo"
    export MOCK_GROWFS_NOT_LARGER=1
    _rc4k=0; PATH="$BIN:$PATH" sh "$MODDIR/ResizeZfs" || _rc4k=$?
    unset MOCK_GROWFS_NOT_LARGER
    [ "$_rc4k" -eq 1 ] && grep -q '\[RES:ERROR\] \[RC:1\]' "$LOG" || return 1

    setup_sandbox t22b2
    init_ufs_single nda0 2 512 0 10000000 10002048 "/dev/nda0p2"
    cat > "$BIN/diskinfo" <<'EOF'
#!/bin/sh
printf '%s\t4096\t40960000000\t10000000\t0\t0\n' "${1:-nda0}"
exit 0
EOF
    chmod +x "$BIN/diskinfo"
    PATH="$BIN:$PATH" sh "$MODDIR/ResizeZfs" || return 1
    assert_all_lines_unified "$LOG" \
        && grep -q '\[ResizeZfs\] \[RES:CHANGED\] \[RC:0\]' "$LOG" \
        && [ "$(state_get UFS_BLOCKS)" = "10002048" ] || return 1

    # (c) GEOM retaste lag: first zpool online -e has no effect, bounded retry succeeds
    setup_sandbox t22c
    init_zfs_single vtbd0 pfSense 4 20971520 0 20000000000 30000000000
    mv "$BIN/zpool" "$BIN/zpool.real"
    cat > "$BIN/zpool" <<EOF
#!/bin/sh
if [ "\${1:-}" = "online" ] && mkdir "$d/geom_lag_once" 2>/dev/null; then
    echo "zpool \$*" >> "$d/cmds.log"
    exit 0
fi
exec "$BIN/zpool.real" "\$@"
EOF
    chmod +x "$BIN/zpool"
    PATH="$BIN:$PATH" sh "$MODDIR/ResizeZfs" || return 1
    _onl_cnt=$(grep -c '^zpool online -e pfSense /dev/vtbd0p4$' "$d/cmds.log" || true)
    assert_all_lines_unified "$LOG" \
        && [ "$_onl_cnt" -eq 2 ] \
        && grep -q '\[ResizeZfs\] \[RES:CHANGED\] \[RC:0\]' "$LOG" \
        && [ "$(state_get POOL_pfSense_SIZE)" = "30000000000" ]
}

# ---------------------------------------------------------------- 23
# D-15 & D-18 RED/GREEN: Partial ZFS crash recovery with autoexpand=off and stale
# expandsize=0 probes via zpool online -e; RES:RECOVERED is logged ONLY after
# measured postcondition growth (never prematurely before _rz_run_pass).
t23() {
    # (a) Multi-file orphaned inflight (.0=gpart_resize, .1=claimed) + FREE=0 + expandsize=0 -> probes & RECOVERED
    setup_sandbox t23a
    init_zfs_single vtbd0 pfSense 4 0 0 20000000000 30000000000
    state_set POOL_pfSense_EXPAND 0
    printf 'state=INFLIGHT\ntype=devd_geom\npid=99999\nphase=gpart_resize\ncreated_at=900\nattempts=0\n' \
        > "$PFCTX_EVENT_DIR/resize.inflight.900.99999.0"
    printf 'state=INFLIGHT\ntype=devd_geom\npid=99999\nphase=claimed\ncreated_at=900\nattempts=0\n' \
        > "$PFCTX_EVENT_DIR/resize.inflight.900.99999.1"
    PATH="$BIN:$PATH" sh "$MODDIR/ResizeZfs" || return 1
    _rec_cnt=$(grep -c '\[RES:RECOVERED\]' "$LOG" || true)
    assert_all_lines_unified "$LOG" \
        && [ "$_rec_cnt" -eq 1 ] \
        && grep -q '^zpool online -e pfSense /dev/vtbd0p4$' "$d/cmds.log" \
        && grep -q '\[ResizeZfs\] \[RES:RECOVERED\] \[RC:0\]' "$LOG" \
        && [ "$(state_get POOL_pfSense_SIZE)" = "30000000000" ] || return 1

    # (b) Orphaned inflight when recovery FAILS must NOT emit any RES:RECOVERED line
    setup_sandbox t23b
    init_zfs_single vtbd0 pfSense 4 0 0 20000000000 30000000000
    state_set POOL_pfSense_EXPAND 0
    printf 'state=INFLIGHT\ntype=devd_geom\npid=99998\nphase=gpart_resize\ncreated_at=900\nattempts=0\n' \
        > "$PFCTX_EVENT_DIR/resize.inflight.900.99998.0"
    export MOCK_ZPOOL_FAIL=1
    _rc_f=0; PATH="$BIN:$PATH" sh "$MODDIR/ResizeZfs" || _rc_f=$?
    unset MOCK_ZPOOL_FAIL
    [ "$_rc_f" -eq 1 ] \
        && assert_all_lines_unified "$LOG" \
        && grep -q '\[RES:ERROR\] \[RC:1\]' "$LOG" \
        && ! grep -q '\[RES:RECOVERED\]' "$LOG"
}

# ---------------------------------------------------------------- 24
# D-16 & D-17 RED/GREEN: refusal to commit a [MODIFIED] GPT, fail-closed handling of marker write errors,
# gpart resize "unchanged" readback with remaining free space, and growfs -N rc=3 handling.
t24() {
    # (a) Ambiguous [MODIFIED] state must be left untouched for an operator.
    setup_sandbox t24a
    init_zfs_single vtbd0 pfSense 4 20971520 0 20000000000 30000000000
    mv "$BIN/gpart" "$BIN/gpart.real"
    : > "$d/disk.modified"
    cat > "$BIN/gpart" <<EOF
#!/bin/sh
if [ "\${1:-}" = "commit" ]; then
    echo "gpart \$*" >> "$d/cmds.log"
    rm -f "$d/disk.modified"
    echo "\${2:-} committed"
    exit 0
fi
if [ "\${1:-}" = "show" ] && [ -f "$d/disk.modified" ]; then
    "$BIN/gpart.real" "\$@" | sed '1s/\$/  [MODIFIED]/'
    exit 0
fi
exec "$BIN/gpart.real" "\$@"
EOF
    chmod +x "$BIN/gpart"
    _rc_modified=0; PATH="$BIN:$PATH" sh "$MODDIR/ResizeZfs" || _rc_modified=$?
    assert_all_lines_unified "$LOG" \
        && [ "$_rc_modified" -ne 0 ] && [ -f "$d/disk.modified" ] \
        && ! grep -q '^gpart commit vtbd0$' "$d/cmds.log" \
        && [ "$(state_get POOL_pfSense_SIZE)" = "20000000000" ] || return 1

    # (b) The unfinished marker cannot be written: fail closed BEFORE any disk mutation
    setup_sandbox t24b
    init_zfs_single vtbd0 pfSense 4 20971520 0 20000000000 30000000000
    printf 'state=PENDING\ntype=devd_geom\nattempts=0\n' > "$PFCTX_EVENT_DIR/resize.ev.keep"
    cat > "$BIN/mv" <<EOF
#!/bin/sh
case "\$*" in *resize.inflight.*) exit 1 ;; esac
exec "$(command -v mv)" "\$@"
EOF
    chmod +x "$BIN/mv"
    _rc_p=0; PATH="$BIN:$PATH" sh "$MODDIR/ResizeZfs" || _rc_p=$?
    rm -f "$BIN/mv"
    [ "$_rc_p" -eq 1 ] \
        && [ "$(mutating_calls_count)" -eq 0 ] \
        && [ -f "$PFCTX_EVENT_DIR/resize.ev.keep" ] \
        && grep -q 'unfinished-resize marker' "$LOG" \
        && grep -q '\[RES:ERROR\] \[RC:1\]' "$LOG" || return 1

    # (c) gpart resize rc=0 "unchanged" while >= 2048 free sectors remain -> ERROR (no false UNCHANGED)
    setup_sandbox t24c
    init_zfs_single vtbd0 pfSense 4 20971520 0 20000000000 30000000000
    mv "$BIN/gpart" "$BIN/gpart.real"
    cat > "$BIN/gpart" <<EOF
#!/bin/sh
if [ "\${1:-}" = "resize" ]; then
    echo "gpart \$*" >> "$d/cmds.log"
    echo "vtbd0p4 unchanged"
    exit 0
fi
exec "$BIN/gpart.real" "\$@"
EOF
    chmod +x "$BIN/gpart"
    _rc_u=0; PATH="$BIN:$PATH" sh "$MODDIR/ResizeZfs" || _rc_u=$?
    [ "$_rc_u" -eq 1 ] \
        && assert_all_lines_unified "$LOG" \
        && grep -q 'gpart_resize_size_unchanged' "$LOG" \
        && ! grep -q '\[RES:UNCHANGED\]' "$LOG" || return 1

    # (d) growfs -N / rc=3 with unrecognized error -> ERROR; rc=3 with "not larger than" -> UNCHANGED
    setup_sandbox t24d1
    init_ufs_single nda0 2 0 0 10000000 10000000 "/dev/nda0p2"
    mv "$BIN/growfs" "$BIN/growfs.real"
    cat > "$BIN/growfs" <<EOF
#!/bin/sh
echo "growfs \$*" >> "$d/cmds.log"
echo "growfs: unexpected ioctl failure" >&2
exit 3
EOF
    chmod +x "$BIN/growfs"
    _rc_g1=0; PATH="$BIN:$PATH" sh "$MODDIR/ResizeZfs" || _rc_g1=$?
    [ "$_rc_g1" -eq 1 ] && grep -q '\[RES:ERROR\] \[RC:1\]' "$LOG" || return 1

    setup_sandbox t24d2
    init_ufs_single nda0 2 0 0 10000000 10000000 "/dev/nda0p2"
    mv "$BIN/growfs" "$BIN/growfs.real"
    cat > "$BIN/growfs" <<EOF
#!/bin/sh
echo "growfs \$*" >> "$d/cmds.log"
echo "growfs: requested size 20GB is not larger than the current size 20GB" >&2
exit 3
EOF
    chmod +x "$BIN/growfs"
    PATH="$BIN:$PATH" sh "$MODDIR/ResizeZfs" || return 1
    assert_all_lines_unified "$LOG" \
        && [ "$(mutating_calls_count)" -eq 0 ] \
        && grep -q '\[ResizeZfs\] \[RES:UNCHANGED\] \[RC:0\]' "$LOG" || return 1

    # (d3) growfs -N / rc=1 with FreeBSD "not larger than" -> UNCHANGED, rc=0
    setup_sandbox t24d3
    init_ufs_single nda0 2 0 0 10000000 10000000 "/dev/nda0p2"
    mv "$BIN/growfs" "$BIN/growfs.real"
    cat > "$BIN/growfs" <<EOF
#!/bin/sh
echo "growfs \$*" >> "$d/cmds.log"
echo "growfs: requested size 20GB is not larger than the current filesystem size 20GB" >&2
exit 1
EOF
    chmod +x "$BIN/growfs"
    PATH="$BIN:$PATH" sh "$MODDIR/ResizeZfs" || return 1
    assert_all_lines_unified "$LOG" \
        && [ "$(mutating_calls_count)" -eq 0 ] \
        && grep -q '\[ResizeZfs\] \[RES:UNCHANGED\] \[RC:0\]' "$LOG"
}

# ---------------------------------------------------------------- 25
# D-19 RED/GREEN: pfctx_flock_acquire unexpected holder death (rc=3), bounded
# pfctx_flock_release on stuck holder, and pfctx_pkg_is_busy boot_id PID-reuse rejection.
t25() {
    setup_sandbox t25
    # shellcheck disable=SC1091
    . "$MODDIR/lock.sh"

    # (a) Unexpected holder death before ready/fail returns rc=3 promptly (not timeout rc=2)
    mv "$BIN/$T_LOCK_TOOL" "$BIN/$T_LOCK_TOOL.real"
    cat > "$BIN/$T_LOCK_TOOL" <<'EOF'
#!/bin/sh
kill -9 "$PPID" 2>/dev/null || true
exit 1
EOF
    chmod +x "$BIN/$T_LOCK_TOOL"
    _t0=$(date +%s)
    _arc=0
    PATH="$BIN:$PATH" pfctx_flock_acquire "$d/var/run/test_dead.lock" 10 9 _t25a || _arc=$?
    _t1=$(date +%s)
    mv -f "$BIN/$T_LOCK_TOOL.real" "$BIN/$T_LOCK_TOOL"
    [ "$_arc" -eq 3 ] && [ $((_t1 - _t0)) -le 4 ] || return 1

    # (b) pfctx_flock_release does not hang on a stuck holder (bounded wait + termination)
    _stuck_dir="$d/var/run/stuck_holder.dir"
    mkdir -p "$_stuck_dir"
    mkfifo "$_stuck_dir/fifo"
    echo L > "$_stuck_dir/ready"
    exec 9<>"$_stuck_dir/fifo"
    sleep 60 &
    _stuck_pid=$!
    _t25b_dir="$_stuck_dir"
    _t25b_pid="$_stuck_pid"
    _rt0=$(date +%s)
    pfctx_flock_release 9 _t25b
    _rt1=$(date +%s)
    ! kill -0 "$_stuck_pid" 2>/dev/null \
        && [ ! -d "$_stuck_dir" ] \
        && [ $((_rt1 - _rt0)) -le 5 ] || return 1

    # (c) pfctx_pkg_is_busy rejects stale marker from previous boot even when pkg_pid is live
    printf 'pkg_pid=%s\nphase=upgrade\ncreated_at=1000\nboot_id=prev-boot-id\n' "$$" > "$PFCTX_PKG_BUSY_FILE"
    if pfctx_pkg_is_busy; then
        return 1
    fi

    # Same boot_id + actual live pkg identity MUST still be treated as busy.
    cp "$(command -v sleep)" "$BIN/pkg"
    "$BIN/pkg" 15 &
    _t25_pkg=$!
    wait_for_process_comm "$_t25_pkg" pkg || { kill "$_t25_pkg" 2>/dev/null; wait "$_t25_pkg" 2>/dev/null; return 1; }
    printf 'pkg_pid=%s\nphase=upgrade\ncreated_at=1000\nboot_id=%s\n' "$_t25_pkg" "$PFCTX_BOOT_ID" > "$PFCTX_PKG_BUSY_FILE"
    _t25_busy=0; pfctx_pkg_is_busy && _t25_busy=1
    kill "$_t25_pkg" 2>/dev/null || true; wait "$_t25_pkg" 2>/dev/null || true
    [ "$_t25_busy" -eq 1 ] || return 1
    rm -f "$PFCTX_PKG_BUSY_FILE"

    # (d) Real pkg/pkg-pre-install hook writes boot_id= into pfcontext.pkg.busy
    mkdir -p "$d/pkgroot/var/run"
    PKG_ROOTDIR="$d/pkgroot" PFCTX_BOOT_ID="boot-72" PATH="$BIN:$PATH" sh "$SRC_DIR/pkg/pkg-pre-install" pfcontext PRE-INSTALL || return 1
    grep -q '^boot_id=boot-72$' "$d/pkgroot/var/run/pfcontext.pkg.busy" || return 1
    rm -f "$d/pkgroot/var/run/pfcontext.pkg.busy"
    return 0
}

# ---------------------------------------------------------------- 26
# D-16 & D-19 extra RED/GREEN: foreign GPT [MODIFIED] refusal (free_after=0 or auto_resize=0),
# diskinfo failure/invalid sector size fail-closed, and pfctx_flock_release keep_if_held with live mutator.
t26() {
    # (a1) Foreign GPT [MODIFIED] with free_after=0 MUST fail closed without gpart commit
    setup_sandbox t26a1
    init_zfs_single vtbd0 pfSense 4 0 0 20000000000 20000000000
    mv "$BIN/gpart" "$BIN/gpart.real"
    cat > "$BIN/gpart" <<EOF
#!/bin/sh
if [ "\${1:-}" = "show" ]; then
    "$BIN/gpart.real" "\$@" | sed '1s/\$/  [MODIFIED]/'
    exit 0
fi
exec "$BIN/gpart.real" "\$@"
EOF
    chmod +x "$BIN/gpart"
    _rc_fm1=0; PATH="$BIN:$PATH" sh "$MODDIR/ResizeZfs" || _rc_fm1=$?
    [ "$_rc_fm1" -eq 1 ] \
        && [ "$(mutating_calls_count)" -eq 0 ] \
        && ! grep -q '^gpart commit' "$d/cmds.log" \
        && grep -q 'uncommitted \[MODIFIED\] state not owned by ResizeZfs' "$LOG" || return 1

    # (a2) Foreign GPT [MODIFIED] with free_after>0 and kern.geom.part.auto_resize=0 MUST fail closed
    setup_sandbox t26a2
    init_zfs_single vtbd0 pfSense 4 20971520 0 20000000000 30000000000
    mv "$BIN/gpart" "$BIN/gpart.real"
    cat > "$BIN/gpart" <<EOF
#!/bin/sh
if [ "\${1:-}" = "show" ]; then
    "$BIN/gpart.real" "\$@" | sed '1s/\$/  [MODIFIED]/'
    exit 0
fi
exec "$BIN/gpart.real" "\$@"
EOF
    cat > "$BIN/sysctl" <<'EOF'
#!/bin/sh
if [ "${2:-}" = "kern.geom.part.auto_resize" ]; then
    echo "0"
    exit 0
fi
exit 1
EOF
    chmod +x "$BIN/gpart" "$BIN/sysctl"
    _rc_fm2=0; PATH="$BIN:$PATH" sh "$MODDIR/ResizeZfs" || _rc_fm2=$?
    [ "$_rc_fm2" -eq 1 ] \
        && [ "$(mutating_calls_count)" -eq 0 ] \
        && ! grep -q '^gpart commit' "$d/cmds.log" \
        && grep -q 'uncommitted \[MODIFIED\] state not owned by ResizeZfs' "$LOG" || return 1

    # (b) diskinfo present + error/invalid sector size MUST fail closed (no silent 512 fallback)
    setup_sandbox t26b1
    init_ufs_single nda0 2 512 0 10000000 10002048 "/dev/nda0p2"
    cat > "$BIN/diskinfo" <<'EOF'
#!/bin/sh
echo "diskinfo: /dev/nda0: Input/output error" >&2
exit 1
EOF
    chmod +x "$BIN/diskinfo"
    _rc_di1=0; PATH="$BIN:$PATH" sh "$MODDIR/ResizeZfs" || _rc_di1=$?
    [ "$_rc_di1" -eq 1 ] && [ "$(mutating_calls_count)" -eq 0 ] && grep -q 'diskinfo /dev/nda0 failed' "$LOG" || return 1

    setup_sandbox t26b2
    init_ufs_single nda0 2 512 0 10000000 10002048 "/dev/nda0p2"
    cat > "$BIN/diskinfo" <<'EOF'
#!/bin/sh
printf '/dev/nda0\t0\t40960000000\n'
exit 0
EOF
    chmod +x "$BIN/diskinfo"
    _rc_di2=0; PATH="$BIN:$PATH" sh "$MODDIR/ResizeZfs" || _rc_di2=$?
    [ "$_rc_di2" -eq 1 ] && [ "$(mutating_calls_count)" -eq 0 ] && grep -q "invalid sector size '0'" "$LOG" || return 1

    # (c) pfctx_flock_release keep_if_held preserves lock while a live mutator holds fd 6
    setup_sandbox t26c
    # shellcheck disable=SC1091
    . "$MODDIR/lock.sh"
    _t26c_dir=""
    _t26c_pid=""
    PATH="$BIN:$PATH" pfctx_flock_acquire "$PFCTX_RESIZE_LOCK" 0 6 _t26c 0644 || return 1
    _hdir="$_t26c_dir"
    _hpid="$_t26c_pid"
    sh -c 'while [ ! -e "$1" ]; do sleep 0.05; done' sh "$d/mut_done" 6<&6 </dev/null >/dev/null 2>&1 &
    _mpid=$!
    # Release parent's fd 6 with keep_if_held: holder MUST survive and lock MUST stay held
    pfctx_flock_release 6 _t26c keep_if_held
    _held=0
    resize_lock_free || _held=1
    _holder_alive=0
    kill -0 "$_hpid" 2>/dev/null && _holder_alive=1
    # Finish mutator -> lock and handshake dir must now release automatically
    : > "$d/mut_done"
    wait "$_mpid" 2>/dev/null || true
    wait_for_pid_exit "$_hpid" || true
    sleep 0.15
    _freed=0
    resize_lock_free && _freed=1
    [ "$_held" -eq 1 ] && [ "$_holder_alive" -eq 1 ] && [ "$_freed" -eq 1 ] && [ ! -d "$_hdir" ]
}

# A failed pool expansion after GPT growth is retried from the queue and completes on the repeat;
# a retry record from an older version (with phase/target) is absorbed by the current root.
t27() {
    setup_sandbox t27a
    init_zfs_single vtbd0 pfSense 4 20971520 0 20000000000 30000000000
    export MOCK_ZPOOL_FAIL=1 PFCTX_RETRY_BASE_DELAY=0
    rc=0; PATH="$BIN:$PATH" sh "$MODDIR/ResizeZfs" || rc=$?
    unset MOCK_ZPOOL_FAIL
    retry=$(find "$PFCTX_EVENT_DIR" -name 'resize.retry.*' -type f | head -n 1)
    [ "$rc" -eq 1 ] && [ -n "$retry" ] && grep -q '^attempts=1$' "$retry" || return 1
    # The GPT is already grown and expandsize reads 0: the repeat still expands the pool.
    state_set POOL_pfSense_EXPAND 0
    PATH="$BIN:$PATH" sh "$MODDIR/ResizeZfs" || return 1
    [ "$(state_get POOL_pfSense_SIZE)" = 30000000000 ] && [ "$(ev_count -name 'resize.*')" -eq 0 ] || return 1

    # A record with phase/target left by an older version is absorbed by the current root.
    setup_sandbox t27b
    init_zfs_single vtbd0 pfSense 4 0 0 20000000000 30000000000
    printf 'state=RETRY_PENDING\ntype=devd_geom\nphase=fs_expand\ntarget=other0p4\nattempts=1\nnext_retry_at=0\n' > "$PFCTX_EVENT_DIR/resize.retry.other"
    PATH="$BIN:$PATH" sh "$MODDIR/ResizeZfs" || return 1
    [ "$(state_get POOL_pfSense_SIZE)" = 30000000000 ] && [ "$(ev_count -name 'resize.*')" -eq 0 ]
}

# A reused PID belonging to sleep is not pkg; a genuine live pkg remains busy
# past TTL, but a different process start time proves that the PID was reused.
t28() {
    setup_sandbox t28
    . "$MODDIR/lock.sh"
    sleep 30 &
    other=$!
    printf 'pkg_pid=%s\ncreated_at=1\nboot_id=%s\n' "$other" "$PFCTX_BOOT_ID" > "$PFCTX_PKG_BUSY_FILE"
    false_busy=0; pfctx_pkg_is_busy && false_busy=1
    kill "$other" 2>/dev/null || true; wait "$other" 2>/dev/null || true
    [ "$false_busy" -eq 0 ] || return 1
    cp "$(command -v sleep)" "$BIN/pkg"
    "$BIN/pkg" 30 &
    pkg_proc=$!
    wait_for_process_comm "$pkg_proc" pkg || { kill "$pkg_proc" 2>/dev/null; wait "$pkg_proc" 2>/dev/null; return 1; }
    printf 'pkg_pid=%s\ncreated_at=1\nboot_id=%s\n' "$pkg_proc" "$PFCTX_BOOT_ID" > "$PFCTX_PKG_BUSY_FILE"
    export PFCTX_PKG_BUSY_TTL=1
    live_busy=0; pfctx_pkg_is_busy && live_busy=1
    start_utc=$(TZ=UTC LC_ALL=C ps -o lstart= -p "$pkg_proc" | awk '{$1=$1; print}')
    printf 'pkg_pid=%s\ncreated_at=1\nboot_id=%s\npkg_start=%s\n' "$pkg_proc" "$PFCTX_BOOT_ID" "$start_utc" > "$PFCTX_PKG_BUSY_FILE"
    tz_busy=0; TZ=Asia/Almaty pfctx_pkg_is_busy && tz_busy=1
    printf 'pkg_pid=%s\ncreated_at=1\nboot_id=%s\npkg_start=wrong-start\n' "$pkg_proc" "$PFCTX_BOOT_ID" > "$PFCTX_PKG_BUSY_FILE"
    reused_busy=0; pfctx_pkg_is_busy && reused_busy=1
    kill "$pkg_proc" 2>/dev/null || true; wait "$pkg_proc" 2>/dev/null || true
    [ "$live_busy" -eq 1 ] && [ "$tz_busy" -eq 1 ] && [ "$reused_busy" -eq 0 ]
}

# Terminate between claiming two records: the marker already carries the highest
# attempt count of the records being replaced.
t29() {
    setup_sandbox t29
    init_zfs_single vtbd0 pfSense 4 0 0 20000000000 30000000000
    state_set POOL_pfSense_EXPAND 0
    printf 'state=RETRY_PENDING\ntype=devd_geom\nattempts=1\nnext_retry_at=0\n' > "$PFCTX_EVENT_DIR/resize.retry.1"
    printf 'state=RETRY_PENDING\ntype=devd_geom\nattempts=3\nnext_retry_at=0\n' > "$PFCTX_EVENT_DIR/resize.retry.2"
    real_rm=$(resolve_system_rm)
    cat > "$BIN/rm" <<EOF
#!/bin/sh
"$real_rm" "\$@" || exit \$?
case "\$*" in
    *resize.retry.1*) : > "$d/claim.ready"; while [ ! -e "$d/claim.go" ]; do sleep 0.05; done ;;
esac
EOF
    chmod +x "$BIN/rm"
    t_php_has_pcntl "$PHP_REAL" || { skip_case "php has no pcntl: cannot reset SIGTERM for the background run"; return; }
    t_exec_dfl "$PHP_REAL" TERM "$MODDIR/ResizeZfs" &
    child=$!
    wait_for_file "$d/claim.ready" || { : > "$d/claim.go"; kill "$child" 2>/dev/null || true; wait "$child" 2>/dev/null || true; return 1; }
    kill -TERM "$child"; : > "$d/claim.go"
    wait "$child" 2>/dev/null || true
    "$real_rm" -f "$BIN/rm"
    # The marker already carries the highest attempt count of the records being replaced.
    grep -q '^attempts=3$' "$PFCTX_EVENT_DIR"/resize.inflight.* || return 1
    PATH="$BIN:$PATH" sh "$MODDIR/ResizeZfs" || return 1
    [ "$(state_get POOL_pfSense_SIZE)" = 30000000000 ] && [ "$(ev_count -name 'resize.*')" -eq 0 ]
}

# A successful zpool command with no observed growth can still be GEOM lag.
# The recovery record must remain actionable instead of reporting UNCHANGED.
t30() {
    setup_sandbox t30
    init_zfs_single vtbd0 pfSense 4 0 0 20000000000 30000000000
    state_set POOL_pfSense_EXPAND 10000000000
    export MOCK_ZPOOL_NO_EFFECT=1 PFCTX_RETRY_BASE_DELAY=0
    rc=0; PATH="$BIN:$PATH" sh "$MODDIR/ResizeZfs" || rc=$?
    unset MOCK_ZPOOL_NO_EFFECT
    [ "$rc" -ne 0 ] && ! grep -q '\[RES:UNCHANGED\]' "$LOG" \
        && grep -q 'zpool_size_not_increased' "$LOG" \
        && [ "$(ev_count -name 'resize.retry.*')" -eq 1 ] || return 1
    PATH="$BIN:$PATH" sh "$MODDIR/ResizeZfs" || return 1
    [ "$(state_get POOL_pfSense_SIZE)" = 30000000000 ]
}

# A new event claims a retry still waiting for backoff too: one pass completes both.
t31() {
    setup_sandbox t31
    init_zfs_single vtbd0 pfSense 4 0 0 20000000000 30000000000
    state_set POOL_pfSense_EXPAND 0
    printf 'state=RETRY_PENDING\ntype=devd_geom\nattempts=1\nnext_retry_at=2000\nupdated_at=900\n' > "$PFCTX_EVENT_DIR/resize.retry.future"
    printf 'state=PENDING\ntype=devd_geom\nattempts=0\n' > "$PFCTX_EVENT_DIR/resize.ev.new"
    PATH="$BIN:$PATH" sh "$MODDIR/ResizeZfs" || return 1
    [ "$(state_get POOL_pfSense_SIZE)" = 30000000000 ] && [ "$(ev_count -name 'resize.*')" -eq 0 ]
}

# auto_resize=1 and free space do not prove that a pending GPT transaction
# contains only automatic changes; even an old phase marker cannot prove it.
t32() {
    setup_sandbox t32
    init_zfs_single vtbd0 pfSense 4 20971520 0 20000000000 30000000000
    printf 'state=INFLIGHT\ntype=devd_geom\nphase=gpart_commit\ntarget=vtbd0p4\nattempts=0\n' > "$PFCTX_EVENT_DIR/resize.inflight.old"
    mv "$BIN/gpart" "$BIN/gpart.real"
    cat > "$BIN/gpart" <<EOF
#!/bin/sh
if [ "\${1:-}" = show ]; then
    "$BIN/gpart.real" "\$@" | sed '1s/\$/ [MODIFIED]/'
    exit 0
fi
echo "gpart \$*" >> "$d/cmds.log"
exec "$BIN/gpart.real" "\$@"
EOF
    cat > "$BIN/sysctl" <<'EOF'
#!/bin/sh
echo 1
EOF
    chmod +x "$BIN/gpart" "$BIN/sysctl"
    rc=0; PATH="$BIN:$PATH" sh "$MODDIR/ResizeZfs" || rc=$?
    [ "$rc" -ne 0 ] && ! grep -Eq '^gpart commit|^gpart resize|^gpart recover' "$d/cmds.log"
}

# A resize under backoff must not block unrelated ContextOnly recovery.
t33() {
    setup_sandbox t33
    init_zfs_single vtbd0 pfSense 4 0 0 20000000000 30000000000
    printf 'state=RETRY_PENDING\nphase=fs_expand\ntarget=vtbd0p4\nnext_retry_at=2000\nattempts=1\n' > "$PFCTX_EVENT_DIR/resize.retry.future"
    printf 'state=PENDING\ntype=devd_geom\nattempts=0\n' > "$PFCTX_EVENT_DIR/resize.ev.new"
    printf 'state=PENDING\ntype=manual\nattempts=0\n' > "$PFCTX_EVENT_DIR/ev.network"
    cat > "$d/ctx_wrap" <<EOF
#!/bin/sh
: > "$d/context.ran"
EOF
    chmod +x "$d/ctx_wrap"
    PFCTX_CONTEXT_BIN="$d/ctx_wrap" PFCTX_RESIZE_BIN="$MODDIR/ResizeZfs" PATH="$BIN:$PATH" sh "$MODDIR/queue-runner.sh" || return 1
    [ -f "$d/context.ran" ] && [ "$(ev_count -name 'resize.*')" -eq 0 ] \
        && grep -q '\[ResizeZfs\] \[RES:' "$LOG"
}

# A new MODIFIED state after GPT recovery must stop the next disk mutation.
t34() {
    setup_sandbox t34
    init_zfs_single vtbd0 pfSense 4 20971520 1 20000000000 30000000000
    mv "$BIN/gpart" "$BIN/gpart.real"
    cat > "$BIN/gpart" <<EOF
#!/bin/sh
if [ "\${1:-}" = show ] && grep -q '^DISK_vtbd0_CORRUPT=0$' "$d/storage.state"; then
    "$BIN/gpart.real" "\$@" | sed '1s/\$/ [MODIFIED]/'
    exit 0
fi
exec "$BIN/gpart.real" "\$@"
EOF
    chmod +x "$BIN/gpart"
    rc=0; PATH="$BIN:$PATH" sh "$MODDIR/ResizeZfs" || rc=$?
    [ "$rc" -ne 0 ] && grep -q '^gpart recover vtbd0$' "$d/cmds.log" \
        && ! grep -Eq '^gpart resize|^gpart commit|^zpool online' "$d/cmds.log"
}

# A later GEOM event neither hides nor removes an earlier permanent failure record.
t35() {
    setup_sandbox t35
    init_zfs_single vtbd0 pfSense 4 0 0 20000000000 30000000000
    state_set POOL_pfSense_EXPAND 0
    printf 'state=PERMANENT_FAILED\nattempts=3\n' > "$PFCTX_EVENT_DIR/resize.failed.old"
    printf 'state=PENDING\ntype=devd_geom\nattempts=0\n' > "$PFCTX_EVENT_DIR/resize.ev.new"
    PATH="$BIN:$PATH" sh "$MODDIR/ResizeZfs" || return 1
    [ "$(state_get POOL_pfSense_SIZE)" = 30000000000 ] && [ -f "$PFCTX_EVENT_DIR/resize.failed.old" ] \
        && [ "$(ev_count -name 'resize.ev.*')" -eq 0 ]
}

# Failure to acknowledge an owned inflight marker is not a clean completion.
t36() {
    setup_sandbox t36
    init_zfs_single vtbd0 pfSense 4 20971520 0 20000000000 30000000000
    real_rm=$(resolve_system_rm)
    cat > "$BIN/rm" <<EOF
#!/bin/sh
case "\$*" in *resize.inflight.*) exit 1 ;; esac
exec "$real_rm" "\$@"
EOF
    chmod +x "$BIN/rm"
    rc=0; PATH="$BIN:$PATH" sh "$MODDIR/ResizeZfs" || rc=$?
    [ "$rc" -ne 0 ] && [ "$(state_get POOL_pfSense_SIZE)" = 30000000000 ] \
        && grep -q '\[RES:CHANGED\]' "$LOG" && [ "$(ev_count -name 'resize.inflight.*')" -ge 1 ]
}

# A signal before anything is claimed queues the work as a deferred event; queue-runner completes it.
t37() {
    setup_sandbox t37
    init_zfs_single vtbd0 pfSense 4 20971520 0 20000000000 30000000000
    sed "s|^if _rz_claim_work; then|: > '$d/claim.ready'; while [ ! -e '$d/claim.go' ]; do sleep 0.05; done\nif _rz_claim_work; then|" "$MODDIR/ResizeZfs" > "$MODDIR/ResizeZfs.signal"
    t_php_has_pcntl "$PHP_REAL" || { skip_case "php has no pcntl: cannot reset SIGTERM for the background run"; return; }
    t_exec_dfl "$PHP_REAL" TERM "$MODDIR/ResizeZfs.signal" & child=$!
    wait_for_file "$d/claim.ready" || { : > "$d/claim.go"; kill "$child" 2>/dev/null || true; wait "$child" 2>/dev/null || true; return 1; }
    kill -TERM "$child"; : > "$d/claim.go"; wait "$child" 2>/dev/null || true
    # Nothing was claimed or changed yet: the work is queued as a deferred event.
    [ "$(mutating_calls_count)" -eq 0 ] && grep -q '^reason=signal_TERM$' "$PFCTX_EVENT_DIR"/resize.ev.* || return 1
    PATH="$BIN:$PATH" sh "$MODDIR/queue-runner.sh" || return 1
    [ "$(state_get POOL_pfSense_SIZE)" = 30000000000 ]
}

# A rescue/NFS root is skipped without disk commands and clears the queued resize records.
t38() {
    setup_sandbox t38
    printf 'server:/root / nfs rw 0 0\n' > "$d/mount.lines"
    printf 'state=INFLIGHT\ntype=devd_geom\nattempts=0\n' > "$PFCTX_EVENT_DIR/resize.inflight.old"
    PATH="$BIN:$PATH" sh "$MODDIR/ResizeZfs" || return 1
    [ "$(mutating_calls_count)" -eq 0 ] && grep -q '\[RES:SKIPPED\]' "$LOG" \
        && [ "$(ev_count -name 'resize.*')" -eq 0 ]
}

# A resumed run whose partition is already grown but whose pool still lags is retried
# from the queue, on every attempt; a resumed run on a pool that is simply full (trailing
# its partition by less than a metaslab) ends UNCHANGED.
t39() {
    setup_sandbox t39a
    init_zfs_single vtbd0 pfSense 4 0 0 18000000000 30000000000
    state_set POOL_pfSense_EXPAND 0
    printf 'state=INFLIGHT\ntype=devd_geom\npid=99999\nattempts=0\n' > "$PFCTX_EVENT_DIR/resize.inflight.old"
    export MOCK_ZPOOL_NO_EFFECT=1 PFCTX_RETRY_BASE_DELAY=0
    rc=0; PATH="$BIN:$PATH" sh "$MODDIR/ResizeZfs" || rc=$?
    [ "$rc" -ne 0 ] && ! grep -q '\[RES:UNCHANGED\]' "$LOG" \
        && [ "$(ev_count -name 'resize.retry.*')" -eq 1 ] \
        && [ "$(ev_count -name 'resize.inflight.*')" -eq 0 ] \
        && grep -q '^attempts=1$' "$PFCTX_EVENT_DIR"/resize.retry.* || return 1
    # The lag persists: the retried run is also a resumed one and fails again.
    rc=0; PATH="$BIN:$PATH" sh "$MODDIR/ResizeZfs" || rc=$?
    unset MOCK_ZPOOL_NO_EFFECT
    [ "$rc" -ne 0 ] && ! grep -q '\[RES:UNCHANGED\]' "$LOG" \
        && [ "$(ev_count -name 'resize.retry.*')" -eq 1 ] \
        && grep -q '^attempts=2$' "$PFCTX_EVENT_DIR"/resize.retry.* || return 1
    PATH="$BIN:$PATH" sh "$MODDIR/queue-runner.sh" || return 1
    [ "$(state_get POOL_pfSense_SIZE)" = 30000000000 ] && [ "$(ev_count -name 'resize.*')" -eq 0 ] || return 1

    setup_sandbox t39b
    init_zfs_single vtbd0 pfSense 4 0 0 20000000000 20000000000
    printf 'state=INFLIGHT\ntype=devd_geom\npid=99999\nattempts=0\n' > "$PFCTX_EVENT_DIR/resize.inflight.old"
    PATH="$BIN:$PATH" sh "$MODDIR/ResizeZfs" || return 1
    grep -q '\[ResizeZfs\] \[RES:UNCHANGED\] \[RC:0\]' "$LOG" && [ "$(ev_count -name 'resize.*')" -eq 0 ]
}

# ---------------------------------------------------------------- 40
# Overwrite $BIN/growfs with a mock that gives fixed replies and logs each call to cmds.log.
# Args: $1/$2 - exit code and stderr of growfs -N, $3/$4 - of growfs -y (empty text prints
# nothing). Returns: the status of chmod.
growfs_reply() {
    cat > "$BIN/growfs" <<EOF
#!/bin/sh
echo "growfs \$*" >> "$d/cmds.log"
case " \$* " in
    *" -N "*) [ -z "$2" ] || printf '%s\n' "$2" >&2; exit $1 ;;
esac
[ -z "$4" ] || printf '%s\n' "$4" >&2
exit $3
EOF
    chmod +x "$BIN/growfs"
}

# growfs replies as the FreeBSD base of CE 2.9.2 prints them (sbin/growfs/growfs.c at
# 4bdcff554368): "not enough new space" exits 3, "is equal to the current" exits 0.
t40() {
    _t40_nes='growfs: no room to allocate last cylinder group; leaving 1.0MB unused
growfs: not enough new space'
    _t40_eq='growfs: requested size 9.5GB is equal to the current filesystem size 9.5GB'

    # (a) GPT unchanged, growfs -N / rc=3 "not enough new space" -> UNCHANGED, no mutating calls
    setup_sandbox t40a
    init_ufs_single nda0 2 0 0 10000000 10000000 "/dev/nda0p2"
    growfs_reply 3 "$_t40_nes" 0 ""
    PATH="$BIN:$PATH" sh "$MODDIR/ResizeZfs" || return 1
    assert_all_lines_unified "$LOG" \
        && [ "$(mutating_calls_count)" -eq 0 ] \
        && grep -q '^growfs -N /$' "$d/cmds.log" \
        && grep -q '\[ResizeZfs\] \[RES:UNCHANGED\] \[RC:0\]' "$LOG" || return 1

    # (b) small GPT growth (512 sectors < 1 MiB), growfs -y / rc=3 "not enough new space"
    # -> UNCHANGED after one growfs -y, without the probe
    setup_sandbox t40b
    init_ufs_single nda0 2 512 0 10000000 10000000 "/dev/nda0p2"
    growfs_reply 0 "" 3 "$_t40_nes"
    PATH="$BIN:$PATH" sh "$MODDIR/ResizeZfs" || return 1
    assert_all_lines_unified "$LOG" \
        && grep -q '^gpart resize -i 2 nda0$' "$d/cmds.log" \
        && ! grep -q '^growfs -N' "$d/cmds.log" \
        && [ "$(grep -c '^growfs -y /$' "$d/cmds.log")" -eq 1 ] \
        && grep -q '\[ResizeZfs\] \[RES:UNCHANGED\] \[RC:0\]' "$LOG" \
        && ! grep -q '\[ERROR\]' "$LOG" || return 1

    # (c) like t22b: 4096-sector (2 MiB) GPT growth, growfs -y / rc=3 "not enough new space"
    # twice -> exactly two growfs -y calls, a growfs_failed error (rc=1) and one transient
    # resize.retry.* record, no resize.failed.*
    setup_sandbox t40c
    init_ufs_single nda0 2 4096 0 10000000 10000000 "/dev/nda0p2"
    growfs_reply 0 "" 3 "$_t40_nes"
    _rc40=0; PATH="$BIN:$PATH" sh "$MODDIR/ResizeZfs" || _rc40=$?
    [ "$_rc40" -eq 1 ] && assert_all_lines_unified "$LOG" \
        && grep -q '^gpart resize -i 2 nda0$' "$d/cmds.log" \
        && [ "$(grep -c '^growfs -y /$' "$d/cmds.log")" -eq 2 ] \
        && grep -q '\[ERROR\].*\[ResizeZfs\] \[RES:ERROR\] \[RC:3\].*growfs -y /' "$LOG" \
        && grep -q '(growfs_failed)' "$LOG" \
        && ! grep -q '\[RES:UNCHANGED\]' "$LOG" \
        && [ "$(ev_count -name 'resize.retry.*')" -eq 1 ] \
        && [ "$(ev_count -name 'resize.failed.*')" -eq 0 ] \
        && grep -q '^last_error_reason=growfs_failed$' "$PFCTX_EVENT_DIR"/resize.retry.* || return 1

    # (d) GPT unchanged, the probe sees room, growfs -y / rc=0 "is equal to the current"
    # and df -k / unchanged -> UNCHANGED after one growfs -y; df -k / is read again after it
    setup_sandbox t40d
    init_ufs_single nda0 2 0 0 10000000 10000000 "/dev/nda0p2"
    growfs_reply 0 "" 0 "$_t40_eq"
    PATH="$BIN:$PATH" sh "$MODDIR/ResizeZfs" || return 1
    assert_all_lines_unified "$LOG" \
        && [ "$(grep -c '^growfs -N /$' "$d/cmds.log")" -eq 1 ] \
        && [ "$(grep -c '^growfs -y /$' "$d/cmds.log")" -eq 1 ] \
        && [ "$(grep -c '^df -k /$' "$d/cmds.log")" -eq 2 ] \
        && sed -n '/^growfs -y \/$/,$p' "$d/cmds.log" | grep -q '^df -k /$' \
        && ! grep -qE '^gpart (recover|resize)' "$d/cmds.log" \
        && grep -q '\[ResizeZfs\] \[RES:UNCHANGED\] \[RC:0\]' "$LOG" \
        && ! grep -q '\[ERROR\]' "$LOG"
}

# ---------------------------------------------------------------- 41
# Field geometry (512B sectors): free_after=8152 (~4 MiB), pool trails partition by ~248 MiB,
# zpool online -e has no effect, expandsize=0 -> rc=0, UNCHANGED (sub-metaslab), no ERROR/retry.
t41() {
    setup_sandbox t41
    init_zfs_single vtbd0 pfSense 4 8152 0 4831838208 4831838208
    state_set PART_vtbd0_4_SIZE 9936896
    state_set DISK_vtbd0_TOTAL 11527128
    state_set DISK_vtbd0_VISIBLE_END 11527168
    export MOCK_ZPOOL_NO_EFFECT=1
    _rc41=0; PATH="$BIN:$PATH" sh "$MODDIR/ResizeZfs" || _rc41=$?
    unset MOCK_ZPOOL_NO_EFFECT
    [ "$_rc41" -eq 0 ] \
        && assert_all_lines_unified "$LOG" \
        && grep -q '^gpart resize -i 4 vtbd0$' "$d/cmds.log" \
        && [ "$(grep -c '^zpool online -e pfSense /dev/vtbd0p4$' "$d/cmds.log")" -eq 2 ] \
        && grep -q '\[ResizeZfs\] \[RES:UNCHANGED\] \[RC:0\].*sub-metaslab.*(8152 sectors)' "$LOG" \
        && ! grep -q '\[ERROR\]' "$LOG" \
        && [ "$(ev_count -name 'resize.*')" -eq 0 ] \
        && [ "$(state_get PART_vtbd0_4_SIZE)" = "9945048" ]
}

# ---------------------------------------------------------------- 42
# 4Kn sectors (sectorsize=4096, min_align=256): delta of ~4 MiB (1024 sectors), pool trails
# partition by ~248 MiB, zpool online -e has no effect, expandsize=0 -> rc=0, UNCHANGED.
t42() {
    setup_sandbox t42
    init_zfs_single nda0 pfSense 4 1024 0 4831838208 4831838208
    state_set PART_nda0_4_SIZE 1242112
    state_set DISK_nda0_TOTAL 2825216
    state_set DISK_nda0_VISIBLE_END 2825256
    cat > "$BIN/diskinfo" <<'EOF'
#!/bin/sh
printf '%s\t4096\t11572248576\t2825256\t0\t0\n' "${1:-/dev/nda0}"
exit 0
EOF
    chmod +x "$BIN/diskinfo"
    export MOCK_ZPOOL_NO_EFFECT=1
    _rc42=0; PATH="$BIN:$PATH" sh "$MODDIR/ResizeZfs" || _rc42=$?
    unset MOCK_ZPOOL_NO_EFFECT
    [ "$_rc42" -eq 0 ] \
        && assert_all_lines_unified "$LOG" \
        && grep -q 'sectorsize=4096' "$LOG" \
        && grep -q '^gpart resize -i 4 nda0$' "$d/cmds.log" \
        && [ "$(grep -c '^zpool online -e pfSense /dev/nda0p4$' "$d/cmds.log")" -eq 2 ] \
        && grep -q '\[ResizeZfs\] \[RES:UNCHANGED\] \[RC:0\].*sub-metaslab.*(1024 sectors)' "$LOG" \
        && ! grep -q '\[ERROR\]' "$LOG" \
        && [ "$(ev_count -name 'resize.*')" -eq 0 ] \
        && [ "$(state_get PART_nda0_4_SIZE)" = "1243136" ]
}

# ---------------------------------------------------------------- 43
# Guard: partition grows by 2 GiB, no pool growth, expandsize=0 -> TRANSIENT error
# (zpool_size_not_increased) and one resize.retry.* record, never UNCHANGED.
t43() {
    setup_sandbox t43
    init_zfs_single vtbd0 pfSense 4 4194304 0 4831838208 4831838208
    state_set PART_vtbd0_4_SIZE 9936896
    state_set DISK_vtbd0_TOTAL 15713280
    state_set DISK_vtbd0_VISIBLE_END 15713320
    export MOCK_ZPOOL_NO_EFFECT=1
    _rc43=0; PATH="$BIN:$PATH" sh "$MODDIR/ResizeZfs" || _rc43=$?
    unset MOCK_ZPOOL_NO_EFFECT
    [ "$_rc43" -ne 0 ] \
        && assert_all_lines_unified "$LOG" \
        && grep -q '^gpart resize -i 4 vtbd0$' "$d/cmds.log" \
        && [ "$(grep -c '^zpool online -e pfSense /dev/vtbd0p4$' "$d/cmds.log")" -eq 2 ] \
        && grep -q 'zpool_size_not_increased' "$LOG" \
        && ! grep -q '\[RES:UNCHANGED\]' "$LOG" \
        && [ "$(ev_count -name 'resize.retry.*')" -eq 1 ] \
        && [ "$(ev_count -name 'resize.failed.*')" -eq 0 ] \
        && grep -q '^last_error_reason=zpool_size_not_increased$' "$PFCTX_EVENT_DIR"/resize.retry.*
}

run_case 1  "Многодисковый ZFS: расширение только корневого диска vtbd1p4 и пула pfSense" t01
run_case 2  "Многодисковый UFS с GEOM-метками (/dev/gpt, /dev/ufsid, /dev/diskid)" t02
run_case 3  "Отказ при неоднозначности и неподдерживаемых топологиях (mirror/stripe/DEGRADED/GELI/glabel/MBR)" t03
run_case 4  "Защита блокирующего раздела после корневого (swap после root, без удаления/перемещения)" t04
run_case 5  "Неизменный ZFS: только повторяемая zpool online -e, без gpart и записей в очереди" t05
run_case 6  "Строгая идемпотентность UFS: growfs -N без вызова growfs -y и gpart" t06
run_case 7  "RED/GREEN проверка фактического размера до/после: отказ при нулевом росте zpool/growfs/recover" t07
run_case 8  "OpenZFS autoexpand=on: подтверждение роста размера пула до/после gpart resize" t08
run_case 9  "Восстановление после частичного расширения ZFS (GPT уже расширен, expandsize > 0 -> RECOVERED)" t09
run_case 10 "Восстановление после частичного расширения UFS (GPT уже расширен, growfs -N -> RECOVERED)" t10
run_case 11 "Восстановление после частичного расширения (GPT уже recovered, остаётся resize + FS)" t11
run_case 12 "Восстановление после SIGKILL внутри ResizeZfs без нового внешнего события (inflight -> queue-runner)" t12
run_case 13 "SIGTERM под PFCTX_RESIZE_LOCK сохраняет отметку незавершённой работы и автодовыполнение" t13
run_case 14 "Конкурентное событие GEOM SIZECHANGE: rc=75 + resize.ev.*, доработка через queue-runner" t14
run_case 15 "Один проход за запуск: событие во время прохода остаётся для queue-runner" t15
run_case 16 "Отложенное выполнение при pkg.busy (DEFERRED/rc=75) и автоповтор без нового внешнего события" t16
run_case 17 "Порядок ResizeZfs -> ContextOnly при загрузке и отложенном восстановлении queue-runner" t17
run_case 18 "Экспоненциальный backoff (resize.retry.* -> resize.failed.*) и отсутствие зацикливания" t18
run_case 19 "Контракт devd (мультидрайверный regex), защита от симлинков и пропуск tmpfs/cd9660" t19
run_case 20 "Сигналы SIGTERM в queue-runner под PFCTX_RESIZE_LOCK и защита переменных в ContextOnly" t20
run_case 21 "D-02: удержание PFCTX_RESIZE_LOCK живым мутатором gpart после SIGKILL родителя ResizeZfs" t21
run_case 22 "D-15: геометрия GPT >2 TiB, сектора 4Kn (diskinfo) и повтор при задержке ретейста GEOM" t22
run_case 23 "D-15/D-18: восстановление ZFS при autoexpand=off/expandsize=0 и отсутствие преждевременного RECOVERED" t23
run_case 24 "D-16/D-17: отказ на [MODIFIED], fail-closed без отметки, readback gpart unchanged и growfs rc=3" t24
run_case 25 "D-19: ранний rc=3 при гибели держателя lock, ограниченный pfctx_flock_release и boot_id в pkg.busy" t25
run_case 26 "D-16/D-19: отказ на чужом GPT [MODIFIED], fail-closed diskinfo и сохранение lock при живом мутаторе" t26
run_case 27 "Повтор после сбоя доводит пул до размера; запись старого формата поглощается" t27
run_case 28 "D-19: идентичность процесса и живой pkg старше TTL" t28
run_case 29 "SIGTERM во время захвата очереди: отметка и число попыток сохранены" t29
run_case 30 "Заявленный пулом, но не полученный рост: ошибка и повтор, не UNCHANGED" t30
run_case 31 "Новое событие выполняется сразу и закрывает отложенный повтор" t31
run_case 32 "D-16: неизвестный [MODIFIED] при auto_resize=1 не коммитится" t32
run_case 33 "queue-runner выполняет resize по новому событию и не блокирует восстановление сети" t33
run_case 34 "D-16: MODIFIED после recover блокирует resize" t34
run_case 35 "Прежняя запись resize.failed сохраняется и не мешает новому проходу по факту диска" t35
run_case 36 "D-15: ошибка ACK inflight не выдаётся за успех" t36
run_case 37 "SIGTERM до записи отметки ставит работу в очередь без команд над диском" t37
run_case 38 "Нерасширяемый корень: SKIPPED без команд, прежняя отметка закрывается" t38
run_case 39 "Возобновлённый прогон: отставание пула -> повтор из очереди, полный пул -> UNCHANGED" t39
run_case 40 "Ответы growfs базы CE 2.9.2: not enough new space (rc=3) в пробе и после -y, is equal (rc=0) только на -y" t40
run_case 41 "ZFS субметаслабный рост раздела (полевая геометрия 512B, 8152 сектора): UNCHANGED без ERROR и повтора" t41
run_case 42 "ZFS субметаслабный рост раздела на 4Kn (4096B, 1024 сектора ~4 MiB): UNCHANGED без ERROR и повтора" t42
run_case 43 "Охранный тест ZFS: рост раздела на 2 GiB без роста пула при expandsize=0 -> TRANSIENT и resize.retry" t43

run_cases_wait

host_guard_fp "$TMPDIR_ROOT/host.guard.start" > "$TMPDIR_ROOT/host.guard.after"
if ! cmp -s "$TMPDIR_ROOT/host.guard.before" "$TMPDIR_ROOT/host.guard.after"; then
    _hg_chg=$(diff "$TMPDIR_ROOT/host.guard.before" "$TMPDIR_ROOT/host.guard.after" | sed -n 's/^[<>] //p' | tr '\n' ' ')
    report_case "0" "HOST GUARD: pfSense paths of the host changed" "FAIL" "$_hg_chg"
fi

echo "SUMMARY: PASS=$PASS_COUNT FAIL=$FAIL_COUNT SKIP=$SKIP_COUNT"
[ "$FAIL_COUNT" -eq 0 ]
