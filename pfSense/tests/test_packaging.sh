#!/bin/sh
# Stage 6.1.1 (0.4.16): FreeBSD pkg(8) packaging (`build-package.sh`), dual
# target builds (pfSense CE 2.8.x FreeBSD:15:amd64 & CE 2.9.x FreeBSD:16:amd64),
# devd/cron restart & health verification (never SIGHUP devd), pkg vs runtime
# race protection, lock/config/log/backup preservation, safe PFCTL=NO removal,
# and AGENTS.md compliance (20 cases).
set -u

SCRIPT_DIR=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
# shellcheck source=tests/lib_common.sh
. "$SCRIPT_DIR/lib_common.sh"
REPO_DIR=$(CDPATH='' cd -- "$SCRIPT_DIR/.." && pwd)
SRC_DIR="${PFCTX_SRC_DIR:-$REPO_DIR}"

BUILD_SCRIPT="$SRC_DIR/build-package.sh"
INSTALL_DOC="$SRC_DIR/INSTALL.md"
OPS_DOC="$SRC_DIR/OPERATIONS.md"
AGENTS_DOC="$SRC_DIR/AGENTS.md"
FIXTURE_XML="$SCRIPT_DIR/fixtures/config.xml"

PASS_COUNT=0
FAIL_COUNT=0
SKIP_COUNT=0

# Locate the first executable binary from candidate paths or PATH command names.
# Args: $@ - candidate names/paths. Output: resolved path on stdout. Returns: 0/1.
first_executable() { first_executable_strict "$@"; }

PKG_REAL=$(first_executable "${PFCTX_PKG_BIN:-}" pkg-static pkg /opt/pf/pkg-tools/sbin/pkg /opt/pf/pkg-tools/bin/pkg || true)
BSDTAR_BIN=$(first_executable bsdtar || true)
SHA256_BIN=$(first_executable sha256sum sha256 || true)
REAL_FLOCK=$(first_executable flock || true)

if [ -z "$PKG_REAL" ] || ! "$PKG_REAL" help create >/dev/null 2>&1 || ! "$PKG_REAL" help repo >/dev/null 2>&1; then
    report_case "0" "Проверка зависимостей (compatible FreeBSD pkg)" "SKIP" "pkg_missing"
    echo "SUMMARY: PASS=$PASS_COUNT FAIL=$FAIL_COUNT SKIP=$SKIP_COUNT"
    exit 0
fi

if [ -z "$BSDTAR_BIN" ] || [ -z "$SHA256_BIN" ] || [ -z "$REAL_FLOCK" ]; then
    report_case "0" "Проверка зависимостей (bsdtar, sha256sum/sha256, flock)" "SKIP" "tool_missing"
    echo "SUMMARY: PASS=$PASS_COUNT FAIL=$FAIL_COUNT SKIP=$SKIP_COUNT"
    exit 0
fi

for req in "$BUILD_SCRIPT" "$INSTALL_DOC" "$OPS_DOC" "$AGENTS_DOC" "$FIXTURE_XML" \
    "$SRC_DIR/pkg/pkg-pre-install" "$SRC_DIR/pkg/pkg-post-install" \
    "$SRC_DIR/pkg/pkg-pre-deinstall" "$SRC_DIR/pkg/pkg-post-deinstall"; do
    if [ ! -f "$req" ]; then
        report_case "0" "Проверка файлов упаковки ($req)" "FAIL" "missing_required_file"
        echo "SUMMARY: PASS=$PASS_COUNT FAIL=$FAIL_COUNT SKIP=$SKIP_COUNT"
        exit 1
    fi
done

TMPDIR_ROOT=$(umask 077 && mktemp -d "${TMPDIR:-/tmp}/pfctx_pkgtest.XXXXXX")
trap 'rm -rf "$TMPDIR_ROOT"' EXIT

PKG_ABI="FreeBSD:15:amd64"
PKG_OSVERSION="1500029"
PKG_ABI_29="FreeBSD:16:amd64"
PKG_OSVERSION_29="1600031"

# Compute SHA256 hex digest portably using sha256sum or FreeBSD sha256.
# Args: $1 - file path. Output: 64-char hex digest on stdout. Returns: 0/1.
sha256_file() {
    [ -r "$1" ] || return 1
    if [ "$(basename "$SHA256_BIN")" = "sha256" ]; then
        "$SHA256_BIN" -q "$1"
    else
        "$SHA256_BIN" "$1" | awk '{print $1}'
    fi
}

# Verify a .sha256 checksum file against its target file(s) in directory $1.
# Args: $1 - directory, $2 - checksum filename. Returns: 0 on match, 1 otherwise.
sha256_check_file() {
    _scf_dir="$1"
    _scf_chk="$2"
    [ -r "${_scf_dir}/${_scf_chk}" ] || return 1
    if [ "$(basename "$SHA256_BIN")" = "sha256" ]; then
        while IFS=' ' read -r _scf_want _scf_file; do
            [ -n "$_scf_want" ] && [ -n "$_scf_file" ] || continue
            _scf_got=$(cd "$_scf_dir" && "$SHA256_BIN" -q "$_scf_file" 2>/dev/null || true)
            [ "$_scf_got" = "$_scf_want" ] || return 1
        done < "${_scf_dir}/${_scf_chk}"
        return 0
    else
        ( cd "$_scf_dir" && "$SHA256_BIN" -c "$_scf_chk" >/dev/null 2>&1 )
    fi
}

# Read file inode portably across GNU stat -c and FreeBSD stat -f.
# Args: $1 - file path. Output: inode number on stdout. Returns: 0/1.
file_inode() {
    stat -c '%i' "$1" 2>/dev/null || stat -f '%i' "$1" 2>/dev/null
}

# Clone runtime source tree into $1 so negative/versioned builds never mutate $SRC_DIR.
# Args: $1 - destination dir. Returns: 0.
clone_src() {
    _dst="$1"
    mkdir -p "$_dst"
    cp -R "$SRC_DIR/etc" "$SRC_DIR/usr" "$SRC_DIR/pkg" "$_dst/"
    cp "$BUILD_SCRIPT" "$_dst/build-package.sh"
    chmod +x "$_dst/build-package.sh" "$_dst"/pkg/*
}

# Build a versioned pfcontext .pkg in $1/$3 from a cloned source tree with VERSION=$2.
# Args: $1 - sandbox dir, $2 - version string, $3 - out subdir, $@ - extra build flags. Returns: 0/1.
build_versioned_pkg() {
    _bvp_d="$1"
    _bvp_ver="$2"
    _bvp_out="$3"
    shift 3
    _bvp_src="${_bvp_d}/src_${_bvp_ver}_$$"
    rm -rf "$_bvp_src"
    clone_src "$_bvp_src"
    printf '%s\n' "$_bvp_ver" > "$_bvp_src/etc/context.d/VERSION"
    PFCTX_PKG_BIN="$PKG_REAL" sh "$_bvp_src/build-package.sh" --out-dir "${_bvp_d}/${_bvp_out}" "$@" >/dev/null 2>&1
}

# Build a real stub xmlstarlet .pkg inside test repo $1 with version $2 and optional ABI $3 / OSV $4.
# Args: $1 - repo dir, $2 - version (default 1.6.1), $3 - ABI (default FreeBSD:15:amd64), $4 - OSVERSION.
build_stub_xmlstarlet_pkg() {
    _repo="$1"
    _xver="${2:-1.6.1}"
    _xabi="${3:-$PKG_ABI}"
    _xosv="${4:-$PKG_OSVERSION}"
    _w="$TMPDIR_ROOT/xmlstarlet_stub_build"
    rm -rf "$_w"
    mkdir -p "$_w/root/usr/local/bin" "$_w/meta" "$_w/out"
    printf '#!/bin/sh\nexit 0\n' > "$_w/root/usr/local/bin/xml"
    chmod 0755 "$_w/root/usr/local/bin/xml"
    cat > "$_w/meta/+MANIFEST" <<EOF
{
  "name": "xmlstarlet",
  "version": "${_xver}",
  "origin": "textproc/xmlstarlet",
  "comment": "stub xmlstarlet for isolated pkg test",
  "desc": "stub xmlstarlet",
  "maintainer": "test@local",
  "www": "https://example.invalid",
  "prefix": "/usr/local",
  "abi": "${_xabi}",
  "licenselogic": "single",
  "categories": ["textproc"]
}
EOF
    printf '@(root,wheel,0755) /usr/local/bin/xml\n' > "$_w/plist"
    "$PKG_REAL" -o "ABI=${_xabi}" -o "OSVERSION=${_xosv}" \
        create -m "$_w/meta" -p "$_w/plist" -r "$_w/root" -o "$_w/out" >/dev/null
    cp "$_w/out/"xmlstarlet-*.pkg "$_repo/"
    "$PKG_REAL" -o "ABI=${_xabi}" -o "OSVERSION=${_xosv}" repo "$_repo" >/dev/null
    rm -rf "$_w"
}

# Initialize an isolated pfSense target root directory and local pkg repo config.
# Args: $1 - target root dir, $2 - local repo dir, $3 - repos config dir. Returns: 0.
init_target_root() {
    _root="$1"
    _repo="$2"
    _repos_dir="$3"
    mkdir -p "$_root/var/db/pkg" "$_root/var/cache/pkg" "$_root/cf/conf/backup" \
        "$_root/etc/context.d" "$_root/usr/local/etc/rc.d" "$_root/usr/local/etc/newsyslog.conf.d" \
        "$_root/var/etc/newsyslog.conf.d" \
        "$_root/etc/cron.d" "$_root/etc/devd" \
        "$_root/etc/phpshellsessions" "$_root/root/.ssh" "$_root/var/run" "$_root/var/log" "$_repos_dir"
    cp "$FIXTURE_XML" "$_root/cf/conf/config.xml"
    printf 'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAITestKey admin@test\n' > "$_root/root/.ssh/authorized_keys"
    printf '#!/bin/sh\necho "stock pfSense rc.initial"\n' > "$_root/etc/rc.initial"
    printf '#!/bin/sh\nexit 0\n' > "$_root/usr/local/etc/rc.d/system_base_keep"
    printf '# stock newsyslog rule\n' > "$_root/usr/local/etc/newsyslog.conf.d/system_base_keep.conf"
    printf '# pfSense generated newsyslog rule\n' > "$_root/var/etc/newsyslog.conf.d/pfSense.conf"
    chmod 0755 "$_root/etc/rc.initial" "$_root/usr/local/etc/rc.d/system_base_keep"
    chmod 0644 "$_root/usr/local/etc/newsyslog.conf.d/system_base_keep.conf" "$_root/var/etc/newsyslog.conf.d/pfSense.conf"
    cat > "$_repos_dir/pfcontext-local.conf" <<EOF
pfcontext-local: {
  url: "file://${_repo}",
  enabled: yes,
  mirror_type: "none"
}
EOF
}

# Execute real `pkg -r <root>` isolated against test dbdir, cachedir, and repos_dir.
# Args: $1 - target root, $2 - repos dir, $@ - pkg subcommand/args. Returns: pkg exit code.
pkg_r() {
    _root="$1"
    _repos_dir="$2"
    shift 2
    PFCTX_PKG_NO_SERVICE_RELOAD="${PFCTX_PKG_NO_SERVICE_RELOAD:-1}" "$PKG_REAL" -r "$_root" \
        -o "ABI=${TEST_PKG_ABI:-$PKG_ABI}" \
        -o "OSVERSION=${TEST_PKG_OSV:-$PKG_OSVERSION}" \
        -o "PKG_DBDIR=${_root}/var/db/pkg" \
        -o "PKG_CACHEDIR=${_root}/var/cache/pkg" \
        -o "REPOS_DIR=${_repos_dir}" \
        -o "INSTALL_AS_USER=yes" \
        -o "RUN_SCRIPTS=yes" \
        "$@"
}

# Read octal file mode portably across Linux stat -c and FreeBSD stat -f.
# Args: $1 - file path. Output: octal mode string. Returns: 0/1.
file_mode() {
    stat -c '%a' "$1" 2>/dev/null || stat -f '%Lp' "$1" 2>/dev/null
}

# Wait briefly for a file to appear (up to 5s).
# Args: $1 - path. Returns: 0 if exists, 1 on timeout.
wait_for_file() { _wait_for_file_n "$1" 100; }

# Pre-build both CE 2.8 and CE 2.9 targets once in a shared sandbox for tests 4-15, 18-19.
SHARED_DIST="$TMPDIR_ROOT/shared_dist"
PFCTX_PKG_BIN="$PKG_REAL" sh "$BUILD_SCRIPT" --src-dir "$SRC_DIR" --out-dir "$SHARED_DIST" > "$TMPDIR_ROOT/shared_build.log" 2>&1 || true
CUR_VER=$(tr -d '[:space:]' < "$SRC_DIR/etc/context.d/VERSION")
SHARED_PKG="$SHARED_DIST/pfsense-2.8-freebsd15/pfcontext-${CUR_VER}.pkg"
SHARED_PKG_29="$SHARED_DIST/pfsense-2.9-freebsd16/pfcontext-${CUR_VER}.pkg"

# ---------------------------------------------------------------- 1
# Structural contract: build-package.sh, pkg/* scripts, no rc.initial, complete INSTALL
t01() {
    [ -x "$BUILD_SCRIPT" ] && [ ! -e "$SRC_DIR/etc/rc.initial" ] || return 1
    for h in pkg-pre-install pkg-post-install pkg-pre-deinstall pkg-post-deinstall; do
        [ -f "$SRC_DIR/pkg/$h" ] && sh -n "$SRC_DIR/pkg/$h" || return 1
    done
    sh -n "$BUILD_SCRIPT" || return 1
    grep -q 'build-package.sh' "$OPS_DOC" \
        && grep -q 'pfsense-2.8-freebsd15' "$OPS_DOC" \
        && grep -q 'pfsense-2.9-freebsd16' "$OPS_DOC" \
        && grep -q 'pkg install' "$INSTALL_DOC" \
        && grep -q 'pkg upgrade' "$INSTALL_DOC" \
        && grep -q 'pkg delete' "$INSTALL_DOC" \
        && grep -q 'pkg add -f' "$INSTALL_DOC" \
        && grep -q 'pkg update -f -r pfcontext-local' "$INSTALL_DOC" \
        && grep -q 'pkg which -q /etc/rc.initial' "$INSTALL_DOC" \
        && grep -q 'PFCTL=NO' "$INSTALL_DOC" \
        && grep -q 'pfcontext-local.conf' "$INSTALL_DOC"
}

# ---------------------------------------------------------------- 2
# Fail-closed when compatible pkg binary is missing (no imitation)
t02() {
    _d="$TMPDIR_ROOT/t02"
    mkdir -p "$_d/empty_bin" "$_d/out"
    printf '#!/bin/sh\necho "fake pkg"\nexit 0\n' > "$_d/empty_bin/pkg"
    chmod 0755 "$_d/empty_bin/pkg"

    _rc1=0
    PATH="$_d/empty_bin:/bin:/usr/bin" PFCTX_PKG_BIN="$_d/empty_bin/pkg" \
        sh "$BUILD_SCRIPT" --src-dir "$SRC_DIR" --out-dir "$_d/out" > "$_d/out1.log" 2>&1 || _rc1=$?
    [ "$_rc1" -ne 0 ] && [ ! -e "$_d/out/pfsense-2.8-freebsd15/pfcontext-${CUR_VER}.pkg" ] || return 1

    _rc2=0
    PFCTX_PKG_BIN="/nonexistent/pkg" \
        sh "$BUILD_SCRIPT" --src-dir "$SRC_DIR" --out-dir "$_d/out" > "$_d/out2.log" 2>&1 || _rc2=$?
    [ "$_rc2" -ne 0 ] && [ ! -e "$_d/out/pfsense-2.8-freebsd15/pfcontext-${CUR_VER}.pkg" ] \
        && grep -qi 'refusing to imitate' "$_d/out2.log"
}

# ---------------------------------------------------------------- 3
# Fail-closed on invalid VERSION, stray etc/rc.initial, and invalid PFCTX_PKG_ABI
t03() {
    _d="$TMPDIR_ROOT/t03"
    clone_src "$_d/src_bad_ver"
    printf '0.4-broken\n' > "$_d/src_bad_ver/etc/context.d/VERSION"
    _rc1=0
    PFCTX_PKG_BIN="$PKG_REAL" sh "$_d/src_bad_ver/build-package.sh" --out-dir "$_d/out1" > "$_d/v.log" 2>&1 || _rc1=$?
    [ "$_rc1" -ne 0 ] && [ ! -d "$_d/out1/pfsense-2.8-freebsd15/repo" ] || return 1

    clone_src "$_d/src_rcinit"
    printf '#!/bin/sh\n' > "$_d/src_rcinit/etc/rc.initial"
    _rc2=0
    PFCTX_PKG_BIN="$PKG_REAL" sh "$_d/src_rcinit/build-package.sh" --out-dir "$_d/out2" > "$_d/r.log" 2>&1 || _rc2=$?
    [ "$_rc2" -ne 0 ] && [ ! -e "$_d/out2/pfsense-2.8-freebsd15/pfcontext-${CUR_VER}.pkg" ] \
        && grep -q 'rc.initial' "$_d/r.log" || return 1

    _rc3=0
    PFCTX_PKG_BIN="$PKG_REAL" PFCTX_PKG_ABI='FreeBSD:15:amd64","evil":1' \
        sh "$BUILD_SCRIPT" --src-dir "$SRC_DIR" --out-dir "$_d/out3" > "$_d/abi.log" 2>&1 || _rc3=$?
    [ "$_rc3" -ne 0 ] && [ ! -e "$_d/out3/pfcontext-${CUR_VER}.pkg" ]
}

# ---------------------------------------------------------------- 4
# Real pkg create output + --no-repo option: manifest, ABI, xmlstarlet, 22 files, valid SHA256SUMS
t04() {
    [ -s "$SHARED_PKG" ] && [ -s "${SHARED_PKG}.sha256" ] \
        && [ -s "$SHARED_PKG_29" ] && [ -s "${SHARED_PKG_29}.sha256" ] \
        && [ -s "$SHARED_DIST/SHA256SUMS" ] || return 1
    sha256_check_file "$SHARED_DIST" "SHA256SUMS" || return 1
    sha256_check_file "$SHARED_DIST/pfsense-2.8-freebsd15" "pfcontext-${CUR_VER}.pkg.sha256" || return 1
    sha256_check_file "$SHARED_DIST/pfsense-2.9-freebsd16" "pfcontext-${CUR_VER}.pkg.sha256" || return 1

    _info=$("$PKG_REAL" info -F "$SHARED_PKG") || return 1
    printf '%s\n' "$_info" | grep -qE '^Name[[:space:]]*:[[:space:]]*pfcontext$' || return 1
    printf '%s\n' "$_info" | grep -qE "^Version[[:space:]]*:[[:space:]]*${CUR_VER}$" || return 1
    printf '%s\n' "$_info" | grep -qE '^Origin[[:space:]]*:[[:space:]]*sysutils/pfcontext$' || return 1
    printf '%s\n' "$_info" | grep -qE "^Architecture[[:space:]]*:[[:space:]]*${PKG_ABI}$" || return 1
    "$PKG_REAL" info -d -F "$SHARED_PKG" | grep -q 'xmlstarlet' || return 1
    _cnt=$("$PKG_REAL" info -l -F "$SHARED_PKG" | grep -cE '^[[:space:]]*/' || true)
    [ "$_cnt" -eq 22 ] || return 1

    # Also verify --target custom --no-repo builds flat .pkg + .sha256 without creating repo/
    _nr="$TMPDIR_ROOT/t04_norepo"
    PFCTX_PKG_BIN="$PKG_REAL" sh "$BUILD_SCRIPT" --src-dir "$SRC_DIR" --out-dir "$_nr" --target custom --no-repo >/dev/null 2>&1 || return 1
    [ -s "$_nr/pfcontext-${CUR_VER}.pkg" ] && [ -s "$_nr/pfcontext-${CUR_VER}.pkg.sha256" ] && [ ! -e "$_nr/repo" ]
}

# ---------------------------------------------------------------- 5
# Archive & manifest inspection: root:wheel ownership, all 22 file modes, only 2 owned dirs
t05() {
    [ -s "$SHARED_PKG" ] || return 1
    _tv=$("$BSDTAR_BIN" -tvf "$SHARED_PKG") || return 1
    for _f755 in \
        /usr/local/etc/rc\.d/pfcontext\.sh \
        /etc/context\.d/ContextOnly \
        /etc/context\.d/modules/ResizeZfs \
        /etc/context\.d/modules/iface-remap\.sh \
        /etc/context\.d/modules/pfctl_off \
        /etc/context\.d/modules/queue-runner\.sh \
        /etc/phpshellsessions/ChangePassTool \
        /etc/phpshellsessions/pfctxDhcpCleanup \
        /etc/phpshellsessions/pfctxGuiCert \
        /etc/phpshellsessions/pfctxSshd \
        /usr/local/sbin/pfcontext-golden-image; do
        printf '%s\n' "$_tv" | grep -qE "^-rwxr-xr-x .* root[[:space:]]+wheel .*${_f755}\$" || return 1
    done
    for _f644 in \
        /etc/context\.d/VERSION \
        /etc/context\.d/modules/addsshkey\.sh \
        /etc/context\.d/modules/lock\.sh \
        /etc/context\.d/modules/net-state\.sh \
        /etc/context\.d/modules/pfctl\.sh \
        /etc/context\.d/modules/reload-iface\.sh \
        /etc/context\.d/modules/sshd\.sh \
        /etc/context\.d/modules/sync-conf\.sh \
        /etc/cron\.d/context \
        /etc/devd/context\.conf \
        /usr/local/etc/newsyslog\.conf\.d/pfcontext\.conf; do
        printf '%s\n' "$_tv" | grep -qE "^-rw-r--r-- .* root[[:space:]]+wheel .*${_f644}\$" || return 1
    done
    ! printf '%s\n' "$_tv" | grep -qE 'etc/rc\.initial$' || return 1
    ! printf '%s\n' "$_tv" | grep -qE '^d.* /(etc|etc/cron\.d|etc/devd|etc/phpshellsessions|usr|usr/local|usr/local/sbin|usr/local/etc|usr/local/etc/rc\.d|usr/local/etc/newsyslog\.conf\.d)/?$' || return 1

    _raw_man=$("$PKG_REAL" info -R -F "$SHARED_PKG") || return 1
    printf '%s\n' "$_raw_man" | grep -q '/etc/context.d:' \
        && printf '%s\n' "$_raw_man" | grep -q '/etc/context.d/modules:' \
        && ! printf '%s\n' "$_raw_man" | grep -q '/etc/cron.d:' \
        && ! printf '%s\n' "$_raw_man" | grep -q '/etc/devd:' \
        && ! printf '%s\n' "$_raw_man" | grep -q '/etc/phpshellsessions:' \
        && ! printf '%s\n' "$_raw_man" | grep -q '/usr/local/etc/rc.d:' \
        && ! printf '%s\n' "$_raw_man" | grep -q '/usr/local/etc/newsyslog.conf.d:'
}

# ---------------------------------------------------------------- 6
# Real pkg repo catalogue for both CE 2.8 and CE 2.9: meta.conf, data.pkg, packagesite.pkg
t06() {
    for _rsub in pfsense-2.8-freebsd15 pfsense-2.9-freebsd16; do
        _repo="${SHARED_DIST}/${_rsub}/repo"
        [ -s "$_repo/meta.conf" ] \
            && [ -s "$_repo/data.pkg" ] \
            && [ -s "$_repo/packagesite.pkg" ] \
            && [ -s "$_repo/pfcontext-${CUR_VER}.pkg" ] \
            && [ -s "$_repo/pfcontext-local.conf" ] || return 1
        "$BSDTAR_BIN" -xOf "$_repo/packagesite.pkg" packagesite.yaml | grep -q '"name":"pfcontext"' \
            && "$BSDTAR_BIN" -xOf "$_repo/packagesite.pkg" packagesite.yaml | grep -q '"xmlstarlet"' || return 1
    done
}

# ---------------------------------------------------------------- 7
# RED dependency test: pkg install pfcontext fails cleanly if xmlstarlet is absent from repos
t07() {
    _d="$TMPDIR_ROOT/t07"
    mkdir -p "$_d/repo"
    cp "$SHARED_PKG" "$_d/repo/"
    "$PKG_REAL" -o "ABI=${PKG_ABI}" -o "OSVERSION=${PKG_OSVERSION}" repo "$_d/repo" >/dev/null
    init_target_root "$_d/root" "$_d/repo" "$_d/repos"
    pkg_r "$_d/root" "$_d/repos" update -f >/dev/null 2>&1 || return 1
    _rc=0
    pkg_r "$_d/root" "$_d/repos" install -y pfcontext > "$_d/inst.log" 2>&1 || _rc=$?
    [ "$_rc" -ne 0 ] && [ ! -e "$_d/root/etc/context.d/ContextOnly" ]
}

# ---------------------------------------------------------------- 8
# GREEN install from local pkg repo (with xmlstarlet 1.6.1_1): all 22 files installed, config/SSH/rc.initial untouched
t08() {
    _d="$TMPDIR_ROOT/t08"
    mkdir -p "$_d/repo"
    cp "$SHARED_PKG" "$_d/repo/"
    build_stub_xmlstarlet_pkg "$_d/repo" "1.6.1_1"
    init_target_root "$_d/root" "$_d/repo" "$_d/repos"
    _cfg_before=$(sha256_file "$_d/root/cf/conf/config.xml")
    _ssh_before=$(sha256_file "$_d/root/root/.ssh/authorized_keys")
    _rci_before=$(sha256_file "$_d/root/etc/rc.initial")

    pkg_r "$_d/root" "$_d/repos" update -f >/dev/null 2>&1 || return 1
    pkg_r "$_d/root" "$_d/repos" install -y pfcontext > "$_d/inst.log" 2>&1 || return 1

    [ "$(file_mode "$_d/root/usr/local/etc/rc.d/pfcontext.sh")" = "755" ] \
        && [ "$(file_mode "$_d/root/etc/context.d/ContextOnly")" = "755" ] \
        && [ "$(file_mode "$_d/root/etc/context.d/modules/ResizeZfs")" = "755" ] \
        && [ "$(file_mode "$_d/root/etc/context.d/modules/iface-remap.sh")" = "755" ] \
        && [ "$(file_mode "$_d/root/etc/context.d/modules/pfctl_off")" = "755" ] \
        && [ "$(file_mode "$_d/root/etc/context.d/modules/queue-runner.sh")" = "755" ] \
        && [ "$(file_mode "$_d/root/etc/phpshellsessions/ChangePassTool")" = "755" ] \
        && [ "$(file_mode "$_d/root/usr/local/sbin/pfcontext-golden-image")" = "755" ] \
        && [ "$(file_mode "$_d/root/etc/cron.d/context")" = "644" ] \
        && [ "$(file_mode "$_d/root/etc/devd/context.conf")" = "644" ] \
        && [ "$(file_mode "$_d/root/usr/local/etc/newsyslog.conf.d/pfcontext.conf")" = "644" ] \
        && [ "$(file_mode "$_d/root/var/etc/newsyslog.conf.d/pfcontext.conf")" = "644" ] \
        && grep -q 'JBCN' "$_d/root/var/etc/newsyslog.conf.d/pfcontext.conf" \
        && [ "$(tr -d '[:space:]' < "$_d/root/etc/context.d/VERSION")" = "$CUR_VER" ] || return 1

    [ -n "$_cfg_before" ] && [ -n "$_ssh_before" ] && [ -n "$_rci_before" ] \
        && [ "$(sha256_file "$_d/root/cf/conf/config.xml")" = "$_cfg_before" ] \
        && [ "$(sha256_file "$_d/root/root/.ssh/authorized_keys")" = "$_ssh_before" ] \
        && [ "$(sha256_file "$_d/root/etc/rc.initial")" = "$_rci_before" ] \
        && [ ! -e "$_d/root/etc/context.d/firstboot" ]
}

# ---------------------------------------------------------------- 9
# Legacy migration install: warns on legacy rc.initial without modifying it, cleans stale marker
t09() {
    _d="$TMPDIR_ROOT/t09"
    mkdir -p "$_d/repo"
    cp "$SHARED_PKG" "$_d/repo/"
    build_stub_xmlstarlet_pkg "$_d/repo"
    init_target_root "$_d/root" "$_d/repo" "$_d/repos"
    cat > "$_d/root/etc/rc.initial" <<'EOF'
#!/bin/sh
STATE_FILE="/var/run/contextallrun_started"
/etc/context.d/ResizeZfs onestart
/etc/context.d/ContextOnly onestart
EOF
    chmod 0755 "$_d/root/etc/rc.initial"
    _rci_before=$(sha256_file "$_d/root/etc/rc.initial")
    printf '12\n' > "$_d/root/var/run/contextallrun_started"
    printf 'legacy\n' > "$_d/root/etc/context.d/ContextOnly"

    pkg_r "$_d/root" "$_d/repos" update -f >/dev/null 2>&1 || return 1
    pkg_r "$_d/root" "$_d/repos" install -y pfcontext > "$_d/mig.log" 2>&1 || return 1

    grep -q 'legacy pfcontext hooks detected' "$_d/mig.log" \
        && grep -q 'existing manual pfcontext files detected without /etc/context.d/firstboot' "$_d/mig.log" \
        && [ -n "$_rci_before" ] && [ "$(sha256_file "$_d/root/etc/rc.initial")" = "$_rci_before" ] \
        && [ ! -e "$_d/root/var/run/contextallrun_started" ] \
        && [ -x "$_d/root/usr/local/etc/rc.d/pfcontext.sh" ]
}

# ---------------------------------------------------------------- 10
# Reinstall (`pkg install -f pfcontext`): idempotent, preserves config.xml, firstboot, SSH keys
t10() {
    _d="$TMPDIR_ROOT/t10"
    mkdir -p "$_d/repo"
    cp "$SHARED_PKG" "$_d/repo/"
    build_stub_xmlstarlet_pkg "$_d/repo"
    init_target_root "$_d/root" "$_d/repo" "$_d/repos"
    printf 'state=INITIALIZED\n' > "$_d/root/etc/context.d/firstboot"

    pkg_r "$_d/root" "$_d/repos" update -f >/dev/null 2>&1 || return 1
    pkg_r "$_d/root" "$_d/repos" install -y pfcontext >/dev/null 2>&1 || return 1
    _cfg_before=$(sha256_file "$_d/root/cf/conf/config.xml")
    _fb_before=$(sha256_file "$_d/root/etc/context.d/firstboot")

    pkg_r "$_d/root" "$_d/repos" install -f -y pfcontext >/dev/null 2>&1 || return 1
    [ -n "$_cfg_before" ] && [ -n "$_fb_before" ] \
        && [ "$(sha256_file "$_d/root/cf/conf/config.xml")" = "$_cfg_before" ] \
        && [ "$(sha256_file "$_d/root/etc/context.d/firstboot")" = "$_fb_before" ] \
        && [ -x "$_d/root/etc/context.d/ContextOnly" ]
}

# ---------------------------------------------------------------- 11
# Upgrade (0.4.15 -> 0.4.16): updates VERSION cleanly and preserves config.xml, firstboot, SSH
t11() {
    _d="$TMPDIR_ROOT/t11"
    build_versioned_pkg "$_d" "0.4.15" "dist_old" --target ce28 || return 1
    build_versioned_pkg "$_d" "0.4.16" "dist_new" --target ce28 || return 1

    mkdir -p "$_d/repo"
    cp "$_d/dist_old/pfsense-2.8-freebsd15/pfcontext-0.4.15.pkg" "$_d/repo/"
    build_stub_xmlstarlet_pkg "$_d/repo"
    init_target_root "$_d/root" "$_d/repo" "$_d/repos"
    printf 'state=INITIALIZED\n' > "$_d/root/etc/context.d/firstboot"

    pkg_r "$_d/root" "$_d/repos" update -f >/dev/null 2>&1 || return 1
    pkg_r "$_d/root" "$_d/repos" install -y pfcontext >/dev/null 2>&1 || return 1
    [ "$(tr -d '[:space:]' < "$_d/root/etc/context.d/VERSION")" = "0.4.15" ] || return 1

    _cfg_before=$(sha256_file "$_d/root/cf/conf/config.xml")
    _ssh_before=$(sha256_file "$_d/root/root/.ssh/authorized_keys")
    _fb_before=$(sha256_file "$_d/root/etc/context.d/firstboot")

    cp "$_d/dist_new/pfsense-2.8-freebsd15/pfcontext-0.4.16.pkg" "$_d/repo/"
    "$PKG_REAL" -o "ABI=${PKG_ABI}" -o "OSVERSION=${PKG_OSVERSION}" repo "$_d/repo" >/dev/null
    pkg_r "$_d/root" "$_d/repos" update -f >/dev/null 2>&1 || return 1
    pkg_r "$_d/root" "$_d/repos" upgrade -y pfcontext > "$_d/upg.log" 2>&1 || return 1

    [ "$(tr -d '[:space:]' < "$_d/root/etc/context.d/VERSION")" = "0.4.16" ] \
        && pkg_r "$_d/root" "$_d/repos" info pfcontext | grep -qE '^Version[[:space:]]*:[[:space:]]*0\.4\.16$' \
        && [ -n "$_cfg_before" ] && [ -n "$_ssh_before" ] && [ -n "$_fb_before" ] \
        && [ "$(sha256_file "$_d/root/cf/conf/config.xml")" = "$_cfg_before" ] \
        && [ "$(sha256_file "$_d/root/root/.ssh/authorized_keys")" = "$_ssh_before" ] \
        && [ "$(sha256_file "$_d/root/etc/context.d/firstboot")" = "$_fb_before" ]
}

# ---------------------------------------------------------------- 12
# Rollback (0.4.16 -> 0.4.15 via `pkg add -f` AND via `PFCTX_REPO_KEEP_OLD=1` repo)
t12() {
    _d="$TMPDIR_ROOT/t12"
    build_versioned_pkg "$_d" "0.4.15" "dist_old" --target ce28 || return 1
    build_versioned_pkg "$_d" "0.4.16" "dist_new" --target ce28 || return 1

    mkdir -p "$_d/repo"
    cp "$_d/dist_new/pfsense-2.8-freebsd15/pfcontext-0.4.16.pkg" "$_d/repo/"
    build_stub_xmlstarlet_pkg "$_d/repo"
    init_target_root "$_d/root" "$_d/repo" "$_d/repos"
    printf 'state=INITIALIZED\n' > "$_d/root/etc/context.d/firstboot"

    pkg_r "$_d/root" "$_d/repos" update -f >/dev/null 2>&1 || return 1
    pkg_r "$_d/root" "$_d/repos" install -y pfcontext >/dev/null 2>&1 || return 1
    [ "$(tr -d '[:space:]' < "$_d/root/etc/context.d/VERSION")" = "0.4.16" ] || return 1

    _cfg_before=$(sha256_file "$_d/root/cf/conf/config.xml")
    _fb_before=$(sha256_file "$_d/root/etc/context.d/firstboot")

    pkg_r "$_d/root" "$_d/repos" add -f "$_d/dist_old/pfsense-2.8-freebsd15/pfcontext-0.4.15.pkg" >/dev/null 2>&1 || return 1
    [ "$(tr -d '[:space:]' < "$_d/root/etc/context.d/VERSION")" = "0.4.15" ] \
        && pkg_r "$_d/root" "$_d/repos" info pfcontext | grep -qE '^Version[[:space:]]*:[[:space:]]*0\.4\.15$' || return 1

    pkg_r "$_d/root" "$_d/repos" upgrade -y pfcontext >/dev/null 2>&1 || return 1
    [ "$(tr -d '[:space:]' < "$_d/root/etc/context.d/VERSION")" = "0.4.16" ] || return 1

    mkdir -p "$_d/multi_out/pfsense-2.8-freebsd15/repo"
    cp "$_d/dist_old/pfsense-2.8-freebsd15/pfcontext-0.4.15.pkg" "$_d/multi_out/pfsense-2.8-freebsd15/repo/"
    PFCTX_PKG_BIN="$PKG_REAL" PFCTX_REPO_KEEP_OLD=1 sh "$BUILD_SCRIPT" --src-dir "$SRC_DIR" --out-dir "$_d/multi_out" --target ce28 >/dev/null 2>&1 || return 1
    [ -f "$_d/multi_out/pfsense-2.8-freebsd15/repo/pfcontext-0.4.15.pkg" ] \
        && [ -f "$_d/multi_out/pfsense-2.8-freebsd15/repo/pfcontext-${CUR_VER}.pkg" ] || return 1

    mkdir -p "$_d/rb_repo"
    cp "$_d/dist_old/pfsense-2.8-freebsd15/pfcontext-0.4.15.pkg" "$_d/rb_repo/"
    "$PKG_REAL" -o "ABI=${PKG_ABI}" -o "OSVERSION=${PKG_OSVERSION}" repo "$_d/rb_repo" >/dev/null
    cat > "$_d/repos/pfcontext-rollback.conf" <<EOF
pfcontext-rollback: {
  url: "file://${_d}/rb_repo",
  enabled: yes,
  mirror_type: "none"
}
EOF
    pkg_r "$_d/root" "$_d/repos" update -f -r pfcontext-rollback >/dev/null 2>&1 || return 1
    pkg_r "$_d/root" "$_d/repos" install -f -y -r pfcontext-rollback pfcontext-0.4.15 >/dev/null 2>&1 || return 1
    [ "$(tr -d '[:space:]' < "$_d/root/etc/context.d/VERSION")" = "0.4.15" ] \
        && [ -n "$_cfg_before" ] && [ -n "$_fb_before" ] \
        && [ "$(sha256_file "$_d/root/cf/conf/config.xml")" = "$_cfg_before" ] \
        && [ "$(sha256_file "$_d/root/etc/context.d/firstboot")" = "$_fb_before" ]
}

# ---------------------------------------------------------------- 13
# Removal (`pkg delete pfcontext`): removes packaged files + boot state, keeps config/firstboot/SSH/locks
t13() {
    _d="$TMPDIR_ROOT/t13"
    mkdir -p "$_d/repo"
    cp "$SHARED_PKG" "$_d/repo/"
    build_stub_xmlstarlet_pkg "$_d/repo"
    init_target_root "$_d/root" "$_d/repo" "$_d/repos"
    printf 'state=INITIALIZED\n' > "$_d/root/etc/context.d/firstboot"
    printf 'state=COMPLETED\n' > "$_d/root/var/run/pfcontext.boot.state"

    pkg_r "$_d/root" "$_d/repos" update -f >/dev/null 2>&1 || return 1
    pkg_r "$_d/root" "$_d/repos" install -y pfcontext >/dev/null 2>&1 || return 1
    _cfg_before=$(sha256_file "$_d/root/cf/conf/config.xml")
    _ssh_before=$(sha256_file "$_d/root/root/.ssh/authorized_keys")
    _rci_before=$(sha256_file "$_d/root/etc/rc.initial")
    _fb_before=$(sha256_file "$_d/root/etc/context.d/firstboot")

    pkg_r "$_d/root" "$_d/repos" delete -y pfcontext > "$_d/del.log" 2>&1 || return 1

    [ ! -e "$_d/root/usr/local/etc/rc.d/pfcontext.sh" ] \
        && [ ! -e "$_d/root/usr/local/etc/newsyslog.conf.d/pfcontext.conf" ] \
        && [ ! -e "$_d/root/var/etc/newsyslog.conf.d/pfcontext.conf" ] \
        && [ -f "$_d/root/var/etc/newsyslog.conf.d/pfSense.conf" ] \
        && [ ! -e "$_d/root/etc/context.d/ContextOnly" ] \
        && [ ! -e "$_d/root/etc/cron.d/context" ] \
        && [ ! -e "$_d/root/etc/devd/context.conf" ] \
        && [ ! -e "$_d/root/var/run/pfcontext.boot.state" ] || return 1

    [ -n "$_cfg_before" ] && [ -n "$_ssh_before" ] && [ -n "$_rci_before" ] && [ -n "$_fb_before" ] \
        && [ "$(sha256_file "$_d/root/cf/conf/config.xml")" = "$_cfg_before" ] \
        && [ "$(sha256_file "$_d/root/root/.ssh/authorized_keys")" = "$_ssh_before" ] \
        && [ "$(sha256_file "$_d/root/etc/rc.initial")" = "$_rci_before" ] \
        && [ "$(sha256_file "$_d/root/etc/context.d/firstboot")" = "$_fb_before" ] \
        && [ -x "$_d/root/usr/local/etc/rc.d/system_base_keep" ] \
        && [ -f "$_d/root/usr/local/etc/newsyslog.conf.d/system_base_keep.conf" ] \
        && [ -d "$_d/root/etc/cron.d" ] && [ -d "$_d/root/etc/devd" ] \
        && [ -d "$_d/root/usr/local/etc/rc.d" ] && [ -d "$_d/root/usr/local/etc/newsyslog.conf.d" ]
}

# ---------------------------------------------------------------- 14
# Symlink safety in lifecycle hooks: pre-install / pre-deinstall / post-* never unlink symlink targets
t14() {
    _d="$TMPDIR_ROOT/t14"
    mkdir -p "$_d/root/var/run" "$_d/root/etc" "$_d/root/usr/local/etc/newsyslog.conf.d" "$_d/root/var/etc/newsyslog.conf.d"
    printf 'KEEP_ME\n' > "$_d/victim"
    printf '/var/log/context.log root:wheel 640 7 1024 * JBCN\n' > "$_d/root/usr/local/etc/newsyslog.conf.d/pfcontext.conf"
    ln -s "$_d/victim" "$_d/root/var/run/contextallrun_started"
    ln -s "$_d/victim" "$_d/root/var/run/pfcontext.boot.state"
    ln -s "$_d/victim" "$_d/root/var/run/pfcontext.boot.lock"
    ln -s "$_d/victim" "$_d/root/var/run/pfctlcontext.pid"
    ln -s "$_d/victim" "$_d/root/var/run/pfcontext.pkg.busy"
    ln -s "$_d/victim" "$_d/root/var/etc/newsyslog.conf.d/pfcontext.conf"

    _rc_pre=0
    PKG_ROOTDIR="$_d/root" PKG_UPGRADE="" sh "$SRC_DIR/pkg/pkg-pre-install" >/dev/null 2>&1 || _rc_pre=$?
    _rc_dep=0
    PKG_ROOTDIR="$_d/root" PKG_UPGRADE="" sh "$SRC_DIR/pkg/pkg-pre-deinstall" >/dev/null 2>&1 || _rc_dep=$?
    _rc_post_i=0
    PKG_ROOTDIR="$_d/root" PKG_UPGRADE="" PFCTX_PKG_NO_SERVICE_RELOAD=1 sh "$SRC_DIR/pkg/pkg-post-install" >/dev/null 2>&1 || _rc_post_i=$?
    _rc_post_d=0
    PKG_ROOTDIR="$_d/root" PKG_UPGRADE="" PFCTX_PKG_NO_SERVICE_RELOAD=1 sh "$SRC_DIR/pkg/pkg-post-deinstall" >/dev/null 2>&1 || _rc_post_d=$?

    _busy_rc=0
    (
        # shellcheck source=/dev/null
        . "$SRC_DIR/etc/context.d/modules/lock.sh"
        pfctx_pkg_is_busy "$_d/root/var/run/pfcontext.pkg.busy"
    ) || _busy_rc=$?

    [ "$_rc_pre" -ne 0 ] && [ "$_rc_dep" -ne 0 ] && [ "$_rc_post_i" -ne 0 ] && [ "$_rc_post_d" -ne 0 ] && [ "$_busy_rc" -ne 0 ] \
        && [ -L "$_d/root/var/run/contextallrun_started" ] \
        && [ -L "$_d/root/var/run/pfcontext.boot.state" ] \
        && [ -L "$_d/root/var/run/pfcontext.boot.lock" ] \
        && [ -L "$_d/root/var/run/pfctlcontext.pid" ] \
        && [ -L "$_d/root/var/run/pfcontext.pkg.busy" ] \
        && [ -L "$_d/root/var/etc/newsyslog.conf.d/pfcontext.conf" ] \
        && [ "$(cat "$_d/victim")" = "KEEP_ME" ]
}

# ---------------------------------------------------------------- 15
# Multi-ABI build & isolation: FreeBSD:15:amd64 (CE 2.8) vs FreeBSD:16:amd64 (CE 2.9)
t15() {
    _d="$TMPDIR_ROOT/t15"
    _i15=$("$PKG_REAL" info -F "$SHARED_PKG") || return 1
    _i16=$("$PKG_REAL" info -F "$SHARED_PKG_29") || return 1
    printf '%s\n' "$_i15" | grep -qE '^Architecture[[:space:]]*:[[:space:]]*FreeBSD:15:amd64$' || return 1
    printf '%s\n' "$_i16" | grep -qE '^Architecture[[:space:]]*:[[:space:]]*FreeBSD:16:amd64$' || return 1

    # CE 2.9 (FreeBSD:16:amd64) installs cleanly on FreeBSD 16 root, fails on FreeBSD 15 root
    mkdir -p "$_d/repo16" "$_d/repo15"
    cp "$SHARED_PKG_29" "$_d/repo16/"
    build_stub_xmlstarlet_pkg "$_d/repo16" "1.6.1" "$PKG_ABI_29" "$PKG_OSVERSION_29"
    init_target_root "$_d/root16" "$_d/repo16" "$_d/repos16"

    TEST_PKG_ABI="$PKG_ABI_29" TEST_PKG_OSV="$PKG_OSVERSION_29" pkg_r "$_d/root16" "$_d/repos16" update -f >/dev/null 2>&1 || return 1
    TEST_PKG_ABI="$PKG_ABI_29" TEST_PKG_OSV="$PKG_OSVERSION_29" pkg_r "$_d/root16" "$_d/repos16" install -y pfcontext >/dev/null 2>&1 || return 1
    [ -x "$_d/root16/usr/local/etc/rc.d/pfcontext.sh" ] \
        && [ "$(file_mode "$_d/root16/var/etc/newsyslog.conf.d/pfcontext.conf")" = "644" ] \
        && grep -q 'JBCN' "$_d/root16/var/etc/newsyslog.conf.d/pfcontext.conf" || return 1

    # Cross-ABI rejection: FreeBSD 15 target rejects FreeBSD 16 package, and vice versa
    init_target_root "$_d/root_mismatch15" "$_d/repo16" "$_d/repos_m15"
    _rc_m15=0
    TEST_PKG_ABI="$PKG_ABI" TEST_PKG_OSV="$PKG_OSVERSION" pkg_r "$_d/root_mismatch15" "$_d/repos_m15" add "$SHARED_PKG_29" >/dev/null 2>&1 || _rc_m15=$?
    [ "$_rc_m15" -ne 0 ] && [ ! -e "$_d/root_mismatch15/etc/context.d/ContextOnly" ] || return 1

    init_target_root "$_d/root_mismatch16" "$_d/repo15" "$_d/repos_m16"
    _rc_m16=0
    TEST_PKG_ABI="$PKG_ABI_29" TEST_PKG_OSV="$PKG_OSVERSION_29" pkg_r "$_d/root_mismatch16" "$_d/repos_m16" add "$SHARED_PKG" >/dev/null 2>&1 || _rc_m16=$?
    [ "$_rc_m16" -ne 0 ] && [ ! -e "$_d/root_mismatch16/etc/context.d/ContextOnly" ]
}

# ---------------------------------------------------------------- 16
# devd & cron restart + health verification: SIGHUP kills FreeBSD devd; hooks use `-q -f` & verify alive
cleanup_t16_daemons() {
    for _pf in "$1/var/run/devd.pid" "$1/var/run/cron.pid"; do
        if [ -f "$_pf" ]; then
            _kp=$(tr -d '[:space:]' < "$_pf" 2>/dev/null || true)
            [ -n "$_kp" ] && kill -TERM "$_kp" 2>/dev/null || true
        fi
    done
}

t16() {
    _d="$TMPDIR_ROOT/t16"
    mkdir -p "$_d/var/run" "$_d/etc/cron.d" "$_d/bin"
    printf '# pfSense-devd.conf mock\n' > "$_d/etc/pfSense-devd.conf"
    printf 'pfSense-devd.conf\n' > "$_d/etc/devd.conf"

    trap 'cleanup_t16_daemons "$_d"' EXIT

    # Mock devd reproducing FreeBSD devd.cc: exits on SIGHUP (romeo_must_die=1), requires -q -f <pfSense-devd.conf>
    cat > "$_d/bin/devd" <<'EOF'
#!/bin/sh
_pidf="${PFCTX_DEVD_PID}"
_logf="${MOCK_DAEMON_LOG}"
echo "devd_start:$*" >> "$_logf"
if [ "${MOCK_DEVD_FAIL_START:-0}" = "1" ]; then
    exit 1
fi
[ "${1:-}" = "-q" ] && [ "${2:-}" = "-f" ] && [ -r "${3:-}" ] || exit 1
sh -c '
    _p="$1"; _l="$2"; _sp=""
    _cleanup() {
        [ -n "$_sp" ] && kill -TERM "$_sp" 2>/dev/null || true
        if [ -f "$_p" ] && [ "$(tr -d "[:space:]" < "$_p" 2>/dev/null || true)" = "$$" ]; then
            rm -f "$_p"
        fi
    }
    trap "echo devd_killed_by_hup >> \"\$_l\"; _cleanup; exit 0" HUP
    trap "echo devd_stopped_by_term >> \"\$_l\"; _cleanup; exit 0" TERM
    printf "%s\n" "$$" > "${_p}.tmp.$$" && mv -f "${_p}.tmp.$$" "$_p"
    while :; do
        sleep 10 &
        _sp=$!
        wait "$_sp" 2>/dev/null || true
    done
' mock_devd "$_pidf" "$_logf" </dev/null >/dev/null 2>&1 &
_dp=$!
_wi=0
while [ "$_wi" -lt 100 ]; do
    if [ -f "$_pidf" ] && [ "$(tr -d '[:space:]' < "$_pidf" 2>/dev/null || true)" = "$_dp" ]; then
        exit 0
    fi
    kill -0 "$_dp" 2>/dev/null || exit 1
    sleep 0.05
    _wi=$((_wi + 1))
done
exit 1
EOF

    cat > "$_d/bin/cron" <<'EOF'
#!/bin/sh
_pidf="${PFCTX_CRON_PID}"
_logf="${MOCK_DAEMON_LOG}"
echo "cron_start:$*" >> "$_logf"
if [ "${MOCK_CRON_FAIL_START:-0}" = "1" ]; then
    exit 1
fi
sh -c '
    _p="$1"; _l="$2"; _sp=""
    _cleanup() {
        [ -n "$_sp" ] && kill -TERM "$_sp" 2>/dev/null || true
        if [ -f "$_p" ] && [ "$(tr -d "[:space:]" < "$_p" 2>/dev/null || true)" = "$$" ]; then
            rm -f "$_p"
        fi
    }
    trap "echo cron_sighup_reloaded >> \"\$_l\"" HUP
    trap "_cleanup; exit 0" TERM
    printf "%s\n" "$$" > "${_p}.tmp.$$" && mv -f "${_p}.tmp.$$" "$_p"
    while :; do
        sleep 10 &
        _sp=$!
        wait "$_sp" 2>/dev/null || true
    done
' mock_cron "$_pidf" "$_logf" </dev/null >/dev/null 2>&1 &
_cp=$!
_wi=0
while [ "$_wi" -lt 100 ]; do
    if [ -f "$_pidf" ] && [ "$(tr -d '[:space:]' < "$_pidf" 2>/dev/null || true)" = "$_cp" ]; then
        exit 0
    fi
    kill -0 "$_cp" 2>/dev/null || exit 1
    sleep 0.05
    _wi=$((_wi + 1))
done
exit 1
EOF
    chmod 0755 "$_d/bin/devd" "$_d/bin/cron"

    export PFCTX_DEVD_BIN="$_d/bin/devd"
    export PFCTX_DEVD_CONF="$_d/etc/pfSense-devd.conf"
    export PFCTX_DEVD_PID="$_d/var/run/devd.pid"
    export PFCTX_CRON_BIN="$_d/bin/cron"
    export PFCTX_CRON_PID="$_d/var/run/cron.pid"
    export PFCTX_CRON_DIR="$_d/etc/cron.d"
    export MOCK_DAEMON_LOG="$_d/daemons.log"
    : > "$MOCK_DAEMON_LOG"

    # Start initial mock devd and cron
    "$PFCTX_DEVD_BIN" -q -f "$PFCTX_DEVD_CONF" || return 1
    "$PFCTX_CRON_BIN" -s || return 1
    wait_for_file "$PFCTX_DEVD_PID" && wait_for_file "$PFCTX_CRON_PID" || return 1
    _old_dpid=$(tr -d '[:space:]' < "$PFCTX_DEVD_PID")
    _cpid=$(tr -d '[:space:]' < "$PFCTX_CRON_PID")

    # GREEN: pkg-post-install restarts devd via `-q -f` (never SIGHUP), reloads cron, both alive
    PKG_ROOTDIR="$_d" PKG_UPGRADE="" PFCTX_PKG_TEST_DAEMONS=1 PFCTX_PKG_NO_SERVICE_RELOAD=0 \
        sh "$SRC_DIR/pkg/pkg-post-install" > "$_d/post_ok.log" 2>&1 || return 1
    _new_dpid=$(tr -d '[:space:]' < "$PFCTX_DEVD_PID")
    [ -n "$_new_dpid" ] && [ "$_new_dpid" != "$_old_dpid" ] \
        && kill -0 "$_new_dpid" 2>/dev/null \
        && kill -0 "$_cpid" 2>/dev/null \
        && ! grep -q 'devd_killed_by_hup' "$MOCK_DAEMON_LOG" \
        && grep -q 'devd_stopped_by_term' "$MOCK_DAEMON_LOG" \
        && grep -q "devd_start:-q -f $_d/etc/pfSense-devd.conf" "$MOCK_DAEMON_LOG" \
        && grep -q 'cron_sighup_reloaded' "$MOCK_DAEMON_LOG" || return 1

    # GREEN: pkg-post-deinstall with PKG_UPGRADE=true leaves pfcontext.pkg.busy and does NOT touch daemons
    : > "$_d/var/run/pfcontext.pkg.busy"
    _log_before_upg=$(wc -l < "$MOCK_DAEMON_LOG" | awk '{print $1}')
    PKG_ROOTDIR="$_d" PKG_UPGRADE="true" PFCTX_PKG_TEST_DAEMONS=1 PFCTX_PKG_NO_SERVICE_RELOAD=0 \
        sh "$SRC_DIR/pkg/pkg-post-deinstall" >/dev/null 2>&1 || return 1
    [ -f "$_d/var/run/pfcontext.pkg.busy" ] \
        && [ "$(wc -l < "$MOCK_DAEMON_LOG" | awk '{print $1}')" -eq "$_log_before_upg" ] || return 1
    rm -f "$_d/var/run/pfcontext.pkg.busy"

    # GREEN: pkg-post-deinstall also restarts devd safely and keeps both alive
    _mid_dpid="$_new_dpid"
    PKG_ROOTDIR="$_d" PKG_UPGRADE="" PFCTX_PKG_TEST_DAEMONS=1 PFCTX_PKG_NO_SERVICE_RELOAD=0 \
        sh "$SRC_DIR/pkg/pkg-post-deinstall" > "$_d/deinst_ok.log" 2>&1 || return 1
    _end_dpid=$(tr -d '[:space:]' < "$PFCTX_DEVD_PID")
    [ -n "$_end_dpid" ] && [ "$_end_dpid" != "$_mid_dpid" ] && kill -0 "$_end_dpid" 2>/dev/null || return 1

    # GREEN: when devd & cron are initially stopped (no pidfiles), pkg-post-install starts both cleanly
    kill -TERM "$_end_dpid" 2>/dev/null || true
    kill -TERM "$_cpid" 2>/dev/null || true
    wait_for_pid_exit "$_end_dpid" || return 1
    wait_for_pid_exit "$_cpid" || return 1
    rm -f "$PFCTX_DEVD_PID" "$PFCTX_CRON_PID"
    PKG_ROOTDIR="$_d" PKG_UPGRADE="" PFCTX_PKG_TEST_DAEMONS=1 PFCTX_PKG_NO_SERVICE_RELOAD=0 \
        sh "$SRC_DIR/pkg/pkg-post-install" > "$_d/post_cold.log" 2>&1 || return 1
    _cold_dpid=$(tr -d '[:space:]' < "$PFCTX_DEVD_PID")
    _cold_cpid=$(tr -d '[:space:]' < "$PFCTX_CRON_PID")
    [ -n "$_cold_dpid" ] && [ -n "$_cold_cpid" ] \
        && kill -0 "$_cold_dpid" 2>/dev/null && kill -0 "$_cold_cpid" 2>/dev/null || return 1

    # RED: if devd fails to come back up, pkg-post-install and pkg-post-deinstall MUST fail loudly (rc != 0)
    _fail_rc=0
    MOCK_DEVD_FAIL_START=1 PKG_ROOTDIR="$_d" PKG_UPGRADE="" PFCTX_PKG_TEST_DAEMONS=1 PFCTX_PKG_NO_SERVICE_RELOAD=0 \
        sh "$SRC_DIR/pkg/pkg-post-install" > "$_d/post_fail.log" 2>&1 || _fail_rc=$?
    _dfail_rc=0
    MOCK_DEVD_FAIL_START=1 PKG_ROOTDIR="$_d" PKG_UPGRADE="" PFCTX_PKG_TEST_DAEMONS=1 PFCTX_PKG_NO_SERVICE_RELOAD=0 \
        sh "$SRC_DIR/pkg/pkg-post-deinstall" > "$_d/deinst_fail.log" 2>&1 || _dfail_rc=$?

    # RED: if cron stops and cannot restart, pkg-post-install MUST fail loudly (rc != 0)
    kill -TERM "$_cold_cpid" 2>/dev/null || true
    wait_for_pid_exit "$_cold_cpid" || return 1
    rm -f "$PFCTX_CRON_PID"
    _cfail_rc=0
    MOCK_CRON_FAIL_START=1 PKG_ROOTDIR="$_d" PKG_UPGRADE="" PFCTX_PKG_TEST_DAEMONS=1 PFCTX_PKG_NO_SERVICE_RELOAD=0 \
        sh "$SRC_DIR/pkg/pkg-post-install" > "$_d/cron_fail.log" 2>&1 || _cfail_rc=$?
    _final_dpid=$(tr -d '[:space:]' < "$PFCTX_DEVD_PID" 2>/dev/null || true)
    if [ -n "$_final_dpid" ]; then
        kill -TERM "$_final_dpid" 2>/dev/null || true
        wait_for_pid_exit "$_final_dpid" || true
    fi
    [ "$_fail_rc" -ne 0 ] && grep -q 'ERROR: devd failed health verification' "$_d/post_fail.log" \
        && [ "$_dfail_rc" -ne 0 ] && grep -q 'ERROR: devd failed health verification' "$_d/deinst_fail.log" \
        && [ "$_cfail_rc" -ne 0 ] && grep -q 'ERROR: cron failed health verification' "$_d/cron_fail.log"
}

# ---------------------------------------------------------------- 17
# Race protection: active runtime locks block pkg-pre-install/deinstall; pkg.busy defers runtime tools
t17() {
    _d="$TMPDIR_ROOT/t17"
    mkdir -p "$_d/root/var/run/pfcontext.events" "$_d/root/etc/context.d/modules" "$_d/root/cf/conf" "$_d/root/mnt" "$_d/bin"
    cp "$FIXTURE_XML" "$_d/root/cf/conf/config.xml"
    cp "$SRC_DIR/etc/context.d/modules/"*.sh "$_d/root/etc/context.d/modules/"
    cp "$SRC_DIR/etc/context.d/VERSION" "$_d/root/etc/context.d/VERSION"
    sed -e "s|/etc/context.d/modules/|$_d/root/etc/context.d/modules/|g" \
        -e "s|/var/log/context.log|$_d/ctx.log|g" \
        -e "s|^PATH=.*|PATH=$_d/rzbin:/sbin:/bin:/usr/sbin:/usr/bin|" \
        "$SRC_DIR/etc/context.d/modules/ResizeZfs" > "$_d/root/etc/context.d/modules/ResizeZfs"
    sed -e "s|/etc/context.d/modules/ResizeZfs|$_d/ResizeZfs.stub|g" \
        -e "s|/etc/context.d/modules/|$_d/root/etc/context.d/modules/|g" \
        -e "s|/etc/context.d/ContextOnly|$_d/ContextOnly.stub|g" \
        -e "s|/var/run/pfcontext.lock|$_d/root/var/run/pfcontext.lock|g" \
        -e "s|/var/run/pfcontext.resize.lock|$_d/root/var/run/pfcontext.resize.lock|g" \
        -e "s|/var/run/pfcontext.events|$_d/root/var/run/pfcontext.events|g" \
        -e "s|/var/log/context.log|$_d/ctx.log|g" \
        "$SRC_DIR/etc/context.d/modules/queue-runner.sh" > "$_d/root/etc/context.d/modules/queue-runner.sh"
    sed -e "s|/etc/context.d/modules/|$_d/root/etc/context.d/modules/|g" \
        -e "s|/var/run/pfcontext.lock|$_d/root/var/run/pfcontext.lock|g" \
        -e "s|/var/run/pfctlcontext.pid|$_d/root/var/run/pfctlcontext.pid|g" \
        -e "s|/var/log/context.log|$_d/ctx.log|g" \
        "$SRC_DIR/etc/context.d/modules/pfctl_off" > "$_d/root/etc/context.d/modules/pfctl_off"
    chmod 0755 "$_d/root/etc/context.d/modules/ResizeZfs" \
        "$_d/root/etc/context.d/modules/queue-runner.sh" \
        "$_d/root/etc/context.d/modules/pfctl_off"
    printf '#!/bin/sh\necho 1 >> "%s/stub_ran"\nexit 0\n' "$_d" > "$_d/ContextOnly.stub"
    printf '#!/bin/sh\necho 1 >> "%s/rz_stub_ran"\nexit 0\n' "$_d" > "$_d/ResizeZfs.stub"
    chmod 0755 "$_d/ContextOnly.stub" "$_d/ResizeZfs.stub"

    : > "$_d/root/var/run/pfcontext.lock"
    : > "$_d/root/var/run/pfcontext.resize.lock"
    : > "$_d/root/var/run/pfcontext.boot.lock"

    # (a) RED: held pfcontext.lock causes pkg-pre-install to abort cleanly without deleting lock
    sh -c 'exec 9>"$1"; "$3" -x 9; touch "$2"; while :; do sleep 0.1; done' sh \
        "$_d/root/var/run/pfcontext.lock" "$_d/lock1.held" "$REAL_FLOCK" &
    _lp1=$!
    wait_for_file "$_d/lock1.held" || { kill "$_lp1" 2>/dev/null; return 1; }
    _pre_rc=0
    PKG_ROOTDIR="$_d/root" PFCTX_PKG_WAIT_TIMEOUT=1 sh "$SRC_DIR/pkg/pkg-pre-install" > "$_d/pre1.log" 2>&1 || _pre_rc=$?
    kill "$_lp1" 2>/dev/null || true
    wait "$_lp1" 2>/dev/null || true
    [ "$_pre_rc" -ne 0 ] && [ -f "$_d/root/var/run/pfcontext.lock" ] && [ ! -e "$_d/root/var/run/pfcontext.pkg.busy" ] || return 1

    # (b) RED: held pfcontext.resize.lock or pfcontext.boot.lock causes pkg-pre-deinstall/install to abort cleanly
    sh -c 'exec 9>"$1"; "$3" -x 9; touch "$2"; while :; do sleep 0.1; done' sh \
        "$_d/root/var/run/pfcontext.resize.lock" "$_d/lock2.held" "$REAL_FLOCK" &
    _lp2=$!
    wait_for_file "$_d/lock2.held" || { kill "$_lp2" 2>/dev/null; return 1; }
    _dep_rc=0
    PKG_ROOTDIR="$_d/root" PFCTX_PKG_WAIT_TIMEOUT=1 sh "$SRC_DIR/pkg/pkg-pre-deinstall" > "$_d/pre2.log" 2>&1 || _dep_rc=$?
    kill "$_lp2" 2>/dev/null || true
    wait "$_lp2" 2>/dev/null || true
    [ "$_dep_rc" -ne 0 ] && [ -f "$_d/root/var/run/pfcontext.resize.lock" ] && [ ! -e "$_d/root/var/run/pfcontext.pkg.busy" ] || return 1

    sh -c 'exec 9>"$1"; "$3" -x 9; touch "$2"; while :; do sleep 0.1; done' sh \
        "$_d/root/var/run/pfcontext.boot.lock" "$_d/lock3.held" "$REAL_FLOCK" &
    _lp3=$!
    wait_for_file "$_d/lock3.held" || { kill "$_lp3" 2>/dev/null; return 1; }
    _boot_rc=0
    PKG_ROOTDIR="$_d/root" PFCTX_PKG_WAIT_TIMEOUT=1 sh "$SRC_DIR/pkg/pkg-pre-install" > "$_d/pre3.log" 2>&1 || _boot_rc=$?
    kill "$_lp3" 2>/dev/null || true
    wait "$_lp3" 2>/dev/null || true
    [ "$_boot_rc" -ne 0 ] && [ -f "$_d/root/var/run/pfcontext.boot.lock" ] && [ ! -e "$_d/root/var/run/pfcontext.pkg.busy" ] || return 1

    # (b2) Real ResizeZfs serializes via fd 6 on pfcontext.resize.lock (concurrent ResizeZfs exits 75)
    mkdir -p "$_d/rzbin"
    cat > "$_d/rzbin/mount" <<'EOF'
#!/bin/sh
[ "${1:-}" = "-p" ] && echo "zroot/ROOT/default / zfs rw,noatime 0 0"
exit 0
EOF
    cat > "$_d/rzbin/zpool" <<'EOF'
#!/bin/sh
if [ "${1:-}" = "list" ]; then
    printf 'zroot\tONLINE\t20000000000\t-\n'
    exit 0
fi
if [ "${1:-}" = "status" ]; then
    printf '  pool: zroot\n state: ONLINE\nconfig:\n\tNAME\tSTATE\n\tzroot\tONLINE\n\t  /dev/vtbd0p4\tONLINE\nerrors: No known data errors\n'
    exit 0
fi
exit 0
EOF
    cat > "$_d/rzbin/gpart" <<EOF
#!/bin/sh
if [ "\${1:-}" = "show" ] && [ "\${2:-}" = "vtbd0" ]; then
    touch "$_d/rz.running"
    while [ ! -e "$_d/rz.go" ]; do sleep 0.05; done
    echo "=>      40  41943040  vtbd0  GPT  (20G)"
    echo "     411240  41531840     4  freebsd-zfs  (20G)"
fi
exit 0
EOF
    chmod 0755 "$_d/rzbin/mount" "$_d/rzbin/zpool" "$_d/rzbin/gpart"
    PATH="$_d/rzbin:$PATH" PFCTX_PKG_BUSY_FILE="$_d/root/var/run/pfcontext.pkg.busy" \
        PFCTX_RESIZE_LOCK="$_d/root/var/run/pfcontext.resize.lock" \
        PFCTX_EVENT_DIR="$_d/root/var/run/pfcontext.events" \
        PFCTX_MODULES_DIR="$_d/root/etc/context.d/modules" \
        PFCTX_LOG="$_d/ctx.log" \
        sh "$_d/root/etc/context.d/modules/ResizeZfs" &
    _rz_bg=$!
    wait_for_file "$_d/rz.running" || { : > "$_d/rz.go"; kill "$_rz_bg" 2>/dev/null; return 1; }
    _rz_conc=0
    PFCTX_PKG_BUSY_FILE="$_d/root/var/run/pfcontext.pkg.busy" \
        PFCTX_RESIZE_LOCK="$_d/root/var/run/pfcontext.resize.lock" \
        PFCTX_EVENT_DIR="$_d/root/var/run/pfcontext.events" \
        PFCTX_MODULES_DIR="$_d/root/etc/context.d/modules" \
        PFCTX_LOG="$_d/ctx.log" \
        sh "$_d/root/etc/context.d/modules/ResizeZfs" || _rz_conc=$?
    : > "$_d/rz.go"
    wait "$_rz_bg" || true
    [ "$_rz_conc" -eq 75 ] || return 1

    # (c) GREEN: active pfcontext.pkg.busy defers ContextOnly (75, queued), ResizeZfs (75, queued), queue-runner (0), pfctl_off (0)
    rm -f "$_d/root/var/run/pfcontext.events"/resize.*
    cp "$(command -v sleep)" "$_d/pkg"
    "$_d/pkg" 10 &
    _alive_pkg=$!
    printf 'pkg_pid=%s\nphase=install\ncreated_at=%s\n' "$_alive_pkg" "$(date +%s)" > "$_d/root/var/run/pfcontext.pkg.busy"
    printf 'state=PENDING\ntype=cdrom\npid=1\ncreated_at=1\nattempts=0\nnext_retry_at=0\n' > "$_d/root/var/run/pfcontext.events/ev.pre"
    : > "$_d/root/var/run/pfctlcontext.pid"

    _ctx_rc=0
    PFCTX_PKG_BUSY_FILE="$_d/root/var/run/pfcontext.pkg.busy" \
        PFCTX_RUN_LOCK="$_d/root/var/run/pfcontext.lock" \
        PFCTX_EVENT_DIR="$_d/root/var/run/pfcontext.events" \
        PFCTX_MODULES_DIR="$_d/root/etc/context.d/modules" \
        PFCTX_LOG="$_d/ctx.log" \
        PFCTX_EVENT_TYPE="cdrom" \
        sh "$SRC_DIR/etc/context.d/ContextOnly" >/dev/null 2>&1 || _ctx_rc=$?

    _rz_rc=0
    PFCTX_PKG_BUSY_FILE="$_d/root/var/run/pfcontext.pkg.busy" \
        PFCTX_RESIZE_LOCK="$_d/root/var/run/pfcontext.resize.lock" \
        PFCTX_EVENT_DIR="$_d/root/var/run/pfcontext.events" \
        PFCTX_MODULES_DIR="$_d/root/etc/context.d/modules" \
        PFCTX_LOG="$_d/ctx.log" \
        sh "$_d/root/etc/context.d/modules/ResizeZfs" || _rz_rc=$?

    PFCTX_PKG_BUSY_FILE="$_d/root/var/run/pfcontext.pkg.busy" \
        PFCTX_RUN_LOCK="$_d/root/var/run/pfcontext.lock" \
        PFCTX_RESIZE_LOCK="$_d/root/var/run/pfcontext.resize.lock" \
        PFCTX_EVENT_DIR="$_d/root/var/run/pfcontext.events" \
        PFCTX_MODULES_DIR="$_d/root/etc/context.d/modules" \
        PFCTX_LOG="$_d/ctx.log" \
        sh "$_d/root/etc/context.d/modules/queue-runner.sh" || { kill "$_alive_pkg" 2>/dev/null; return 1; }
    PFCTX_PKG_BUSY_FILE="$_d/root/var/run/pfcontext.pkg.busy" \
        PFCTX_RUN_LOCK="$_d/root/var/run/pfcontext.lock" \
        PFCTX_PF_PID_FILE="$_d/root/var/run/pfctlcontext.pid" \
        PFCTX_MODULES_DIR="$_d/root/etc/context.d/modules" \
        PFCTX_LOG="$_d/ctx.log" \
        sh "$_d/root/etc/context.d/modules/pfctl_off" || { kill "$_alive_pkg" 2>/dev/null; return 1; }

    kill "$_alive_pkg" 2>/dev/null || true
    wait "$_alive_pkg" 2>/dev/null || true

    [ "$_ctx_rc" -eq 75 ] && [ "$_rz_rc" -eq 75 ] && [ ! -e "$_d/stub_ran" ] && [ ! -e "$_d/rz_stub_ran" ] \
        && [ "$(find "$_d/root/var/run/pfcontext.events" -maxdepth 1 -name 'ev.*' | wc -l | awk '{print $1}')" -ge 2 ] \
        && [ "$(find "$_d/root/var/run/pfcontext.events" -maxdepth 1 -name 'resize.ev.*' | wc -l | awk '{print $1}')" -ge 1 ] || return 1

    # (d) Stale busy marker (dead pkg_pid) does NOT deadlock queue-runner.sh
    printf 'pkg_pid=%s\nphase=install\ncreated_at=%s\n' "$_alive_pkg" "$(date +%s)" > "$_d/root/var/run/pfcontext.pkg.busy"
    PFCTX_PKG_BUSY_FILE="$_d/root/var/run/pfcontext.pkg.busy" \
        PFCTX_RUN_LOCK="$_d/root/var/run/pfcontext.lock" \
        PFCTX_RESIZE_LOCK="$_d/root/var/run/pfcontext.resize.lock" \
        PFCTX_EVENT_DIR="$_d/root/var/run/pfcontext.events" \
        PFCTX_MODULES_DIR="$_d/root/etc/context.d/modules" \
        PFCTX_LOG="$_d/ctx.log" \
        sh "$_d/root/etc/context.d/modules/queue-runner.sh" || return 1
    [ -s "$_d/stub_ran" ] && [ -s "$_d/rz_stub_ran" ] || return 1

    # (e) TTL fallback in pfctx_pkg_is_busy when pkg_pid is absent (unexpired=busy, expired/clock-skew=free)
    printf 'phase=install\ncreated_at=1000\n' > "$_d/root/var/run/pfcontext.pkg.busy"
    (
        # shellcheck source=/dev/null
        . "$_d/root/etc/context.d/modules/lock.sh"
        PFCTX_NOW_EPOCH=1100 PFCTX_PKG_BUSY_TTL=300 pfctx_pkg_is_busy "$_d/root/var/run/pfcontext.pkg.busy" || exit 1
        ! PFCTX_NOW_EPOCH=1400 PFCTX_PKG_BUSY_TTL=300 pfctx_pkg_is_busy "$_d/root/var/run/pfcontext.pkg.busy" || exit 1
        ! PFCTX_NOW_EPOCH=900  PFCTX_PKG_BUSY_TTL=300 pfctx_pkg_is_busy "$_d/root/var/run/pfcontext.pkg.busy" || exit 1
    )
}

# ---------------------------------------------------------------- 18
# Lock files, config.xml, logs, and backups are NEVER deleted during install/upgrade/delete
t18() {
    _d="$TMPDIR_ROOT/t18"
    build_versioned_pkg "$_d" "0.4.15" "dist_old" --target ce28 || return 1
    build_versioned_pkg "$_d" "0.4.16" "dist_new" --target ce28 || return 1

    mkdir -p "$_d/repo"
    cp "$_d/dist_old/pfsense-2.8-freebsd15/pfcontext-0.4.15.pkg" "$_d/repo/"
    build_stub_xmlstarlet_pkg "$_d/repo"
    init_target_root "$_d/root" "$_d/repo" "$_d/repos"

    printf 'lock\n' > "$_d/root/var/run/pfcontext.lock"
    printf 'bootlock\n' > "$_d/root/var/run/pfcontext.boot.lock"
    printf 'resizelock\n' > "$_d/root/var/run/pfcontext.resize.lock"
    printf '<pfsense><backup/></pfsense>\n' > "$_d/root/cf/conf/backup/config.xml.bak"
    printf 'context log line\n' > "$_d/root/var/log/context.log"
    printf 'state=INITIALIZED\n' > "$_d/root/etc/context.d/firstboot"

    _in_rl=$(file_inode "$_d/root/var/run/pfcontext.lock")
    _in_bl=$(file_inode "$_d/root/var/run/pfcontext.boot.lock")
    _in_rz=$(file_inode "$_d/root/var/run/pfcontext.resize.lock")
    _h_cfg=$(sha256_file "$_d/root/cf/conf/config.xml")
    _h_bak=$(sha256_file "$_d/root/cf/conf/backup/config.xml.bak")
    _h_log=$(sha256_file "$_d/root/var/log/context.log")
    _h_fb=$(sha256_file "$_d/root/etc/context.d/firstboot")

    pkg_r "$_d/root" "$_d/repos" update -f >/dev/null 2>&1 || return 1
    pkg_r "$_d/root" "$_d/repos" install -y pfcontext >/dev/null 2>&1 || return 1

    cp "$_d/dist_new/pfsense-2.8-freebsd15/pfcontext-0.4.16.pkg" "$_d/repo/"
    "$PKG_REAL" -o "ABI=${PKG_ABI}" -o "OSVERSION=${PKG_OSVERSION}" repo "$_d/repo" >/dev/null
    pkg_r "$_d/root" "$_d/repos" update -f >/dev/null 2>&1 || return 1
    pkg_r "$_d/root" "$_d/repos" upgrade -y pfcontext >/dev/null 2>&1 || return 1

    pkg_r "$_d/root" "$_d/repos" delete -y pfcontext >/dev/null 2>&1 || return 1

    [ "$(file_inode "$_d/root/var/run/pfcontext.lock")" = "$_in_rl" ] \
        && [ "$(file_inode "$_d/root/var/run/pfcontext.boot.lock")" = "$_in_bl" ] \
        && [ "$(file_inode "$_d/root/var/run/pfcontext.resize.lock")" = "$_in_rz" ] \
        && [ "$(sha256_file "$_d/root/cf/conf/config.xml")" = "$_h_cfg" ] \
        && [ "$(sha256_file "$_d/root/cf/conf/backup/config.xml.bak")" = "$_h_bak" ] \
        && [ "$(sha256_file "$_d/root/var/log/context.log")" = "$_h_log" ] \
        && [ "$(sha256_file "$_d/root/etc/context.d/firstboot")" = "$_h_fb" ] \
        && [ ! -e "$_d/root/var/run/pfcontext.pkg.busy" ]
}

# ---------------------------------------------------------------- 19
# Safe upgrade & removal with PFCTL=NO: never runs pfctl, warns loudly on delete, cleans regular pid
t19() {
    _d="$TMPDIR_ROOT/t19"
    build_versioned_pkg "$_d" "0.4.15" "dist_old" --target ce28 || return 1
    build_versioned_pkg "$_d" "0.4.16" "dist_new" --target ce28 || return 1

    mkdir -p "$_d/repo" "$_d/mockbin"
    cp "$_d/dist_old/pfsense-2.8-freebsd15/pfcontext-0.4.15.pkg" "$_d/repo/"
    build_stub_xmlstarlet_pkg "$_d/repo"
    init_target_root "$_d/root" "$_d/repo" "$_d/repos"

    cat > "$_d/mockbin/pfctl" <<EOF
#!/bin/sh
echo "\$*" >> "$_d/pfctl.calls"
exit 0
EOF
    chmod 0755 "$_d/mockbin/pfctl"
    : > "$_d/pfctl.calls"
    printf '999\n' > "$_d/root/var/run/pfctlcontext.pid"

    pkg_r "$_d/root" "$_d/repos" update -f >/dev/null 2>&1 || return 1
    pkg_r "$_d/root" "$_d/repos" install -y pfcontext >/dev/null 2>&1 || return 1
    [ -f "$_d/root/var/run/pfctlcontext.pid" ] || return 1

    # Upgrade must preserve pfctlcontext.pid and not touch pfctl
    cp "$_d/dist_new/pfsense-2.8-freebsd15/pfcontext-0.4.16.pkg" "$_d/repo/"
    "$PKG_REAL" -o "ABI=${PKG_ABI}" -o "OSVERSION=${PKG_OSVERSION}" repo "$_d/repo" >/dev/null
    PATH="$_d/mockbin:$PATH" pkg_r "$_d/root" "$_d/repos" update -f >/dev/null 2>&1 || return 1
    PATH="$_d/mockbin:$PATH" pkg_r "$_d/root" "$_d/repos" upgrade -y pfcontext >/dev/null 2>&1 || return 1
    [ -f "$_d/root/var/run/pfctlcontext.pid" ] && [ ! -s "$_d/pfctl.calls" ] || return 1

    # Delete must NOT run pfctl (preserves firewall state), warns loudly, removes regular pfctlcontext.pid
    PATH="$_d/mockbin:$PATH" pkg_r "$_d/root" "$_d/repos" delete -y pfcontext > "$_d/del_pf.log" 2>&1 || return 1
    [ ! -s "$_d/pfctl.calls" ] \
        && [ ! -e "$_d/root/var/run/pfctlcontext.pid" ] \
        && grep -q 'WARNING: PFCTL=NO marker' "$_d/del_pf.log"
}

# ---------------------------------------------------------------- 20
# AGENTS.md contract: requires MCP Context7 and package build after every version bump
t20() {
    grep -q 'Context7' "$AGENTS_DOC" \
        && grep -q 'build-package.sh' "$AGENTS_DOC" \
        && grep -q 'SHA256' "$AGENTS_DOC"
}

# ---------------------------------------------------------------- 21
# D-20 RED/GREEN: concurrent pkg.busy ownership protection, pfcontext.boot.lock.worker wait,
# and partial failure safety (aborted pre-deinstall preserves pfctlcontext.pid & boot.state).
t21() {
    _d="$TMPDIR_ROOT/t21"
    mkdir -p "$_d/root/var/run"

    # (a) Foreign live pkg transaction owns pfcontext.pkg.busy -> concurrent pre-install & pre-deinstall abort without deleting it
    cp "$(command -v sleep)" "$_d/pkg"
    "$_d/pkg" 30 &
    _other_pkg=$!
    printf 'pkg_pid=%s\nphase=upgrade\ncreated_at=%s\nboot_id=boot-t21\n' "$_other_pkg" "$(date +%s)" > "$_d/root/var/run/pfcontext.pkg.busy"

    _rc_pi=0
    PKG_ROOTDIR="$_d/root" PFCTX_BOOT_ID="boot-t21" sh "$SRC_DIR/pkg/pkg-pre-install" > "$_d/pi.log" 2>&1 || _rc_pi=$?
    _rc_pd=0
    PKG_ROOTDIR="$_d/root" PFCTX_BOOT_ID="boot-t21" sh "$SRC_DIR/pkg/pkg-pre-deinstall" > "$_d/pd.log" 2>&1 || _rc_pd=$?
    # Post hooks must also preserve foreign live pkg.busy
    PKG_ROOTDIR="$_d/root" PFCTX_BOOT_ID="boot-t21" PFCTX_PKG_NO_SERVICE_RELOAD=1 sh "$SRC_DIR/pkg/pkg-post-install" >/dev/null 2>&1 || true
    PKG_ROOTDIR="$_d/root" PFCTX_BOOT_ID="boot-t21" PFCTX_PKG_NO_SERVICE_RELOAD=1 sh "$SRC_DIR/pkg/pkg-post-deinstall" >/dev/null 2>&1 || true

    _kept_busy=0
    [ -f "$_d/root/var/run/pfcontext.pkg.busy" ] && grep -q "^pkg_pid=${_other_pkg}$" "$_d/root/var/run/pfcontext.pkg.busy" && _kept_busy=1
    kill "$_other_pkg" 2>/dev/null || true
    wait "$_other_pkg" 2>/dev/null || true
    rm -f "$_d/root/var/run/pfcontext.pkg.busy"
    [ "$_rc_pi" -ne 0 ] && [ "$_rc_pd" -ne 0 ] && [ "$_kept_busy" -eq 1 ] || return 1

    # (b) Held pfcontext.boot.lock.worker blocks pre-deinstall and preserves pfctlcontext.pid & boot.state
    : > "$_d/root/var/run/pfcontext.boot.lock.worker"
    printf '999\n' > "$_d/root/var/run/pfctlcontext.pid"
    printf 'state=RUNNING\n' > "$_d/root/var/run/pfcontext.boot.state"
    sh -c 'exec 9>"$1"; "$3" -x 9; touch "$2"; while :; do sleep 0.1; done' sh \
        "$_d/root/var/run/pfcontext.boot.lock.worker" "$_d/wlock.held" "$REAL_FLOCK" &
    _wlp=$!
    wait_for_file "$_d/wlock.held" || { kill "$_wlp" 2>/dev/null; return 1; }
    _rc_w=0
    PKG_ROOTDIR="$_d/root" PFCTX_PKG_WAIT_TIMEOUT=1 sh "$SRC_DIR/pkg/pkg-pre-deinstall" > "$_d/wl.log" 2>&1 || _rc_w=$?
    kill "$_wlp" 2>/dev/null || true
    wait "$_wlp" 2>/dev/null || true

    [ "$_rc_w" -ne 0 ] \
        && [ -f "$_d/root/var/run/pfcontext.boot.lock.worker" ] \
        && [ ! -e "$_d/root/var/run/pfcontext.pkg.busy" ] \
        && [ -f "$_d/root/var/run/pfctlcontext.pid" ] \
        && [ -f "$_d/root/var/run/pfcontext.boot.state" ]
}

# ---------------------------------------------------------------- 22
# D-21 RED/GREEN: PID-reuse guard never signals unrelated processes; reaper-safe devd reload
# schedules /var/run/pfcontext.devd.reload and queue-runner.sh completes the restart outside pkg.
t22() {
    _d="$TMPDIR_ROOT/t22"
    mkdir -p "$_d/var/run" "$_d/etc/cron.d" "$_d/bin" "$_d/mods"
    cp "$SRC_DIR/etc/context.d/modules/"*.sh "$_d/mods/"
    cp "$SRC_DIR/etc/context.d/VERSION" "$_d/VERSION"
    printf '# pfSense-devd.conf mock\n' > "$_d/etc/pfSense-devd.conf"

    # Mock devd & cron binaries
    cat > "$_d/bin/devd" <<'EOF'
#!/bin/sh
_pidf="${PFCTX_DEVD_PID}"
sh -c '
    _p="$1"; _sp=""
    trap "[ -n \"\$_sp\" ] && kill -TERM \"\$_sp\" 2>/dev/null || true; rm -f \"\$_p\"; exit 0" TERM
    printf "%s\n" "$$" > "${_p}.tmp.$$" && mv -f "${_p}.tmp.$$" "$_p"
    while :; do sleep 10 & _sp=$!; wait "$_sp" 2>/dev/null || true; done
' mock_devd "$_pidf" </dev/null >/dev/null 2>&1 &
_dp=$!
_wi=0
while [ "$_wi" -lt 100 ]; do
    [ -f "$_pidf" ] && [ "$(tr -d '[:space:]' < "$_pidf" 2>/dev/null || true)" = "$_dp" ] && exit 0
    sleep 0.05; _wi=$((_wi + 1))
done
exit 1
EOF
    cat > "$_d/bin/cron" <<'EOF'
#!/bin/sh
_pidf="${PFCTX_CRON_PID}"
sh -c '
    _p="$1"; _sp=""
    trap ":" HUP
    trap "[ -n \"\$_sp\" ] && kill -TERM \"\$_sp\" 2>/dev/null || true; rm -f \"\$_p\"; exit 0" TERM
    printf "%s\n" "$$" > "${_p}.tmp.$$" && mv -f "${_p}.tmp.$$" "$_p"
    while :; do sleep 10 & _sp=$!; wait "$_sp" 2>/dev/null || true; done
' mock_cron "$_pidf" </dev/null >/dev/null 2>&1 &
_cp=$!
_wi=0
while [ "$_wi" -lt 100 ]; do
    [ -f "$_pidf" ] && [ "$(tr -d '[:space:]' < "$_pidf" 2>/dev/null || true)" = "$_cp" ] && exit 0
    sleep 0.05; _wi=$((_wi + 1))
done
exit 1
EOF
    chmod 0755 "$_d/bin/devd" "$_d/bin/cron"

    export PFCTX_DEVD_BIN="$_d/bin/devd"
    export PFCTX_DEVD_CONF="$_d/etc/pfSense-devd.conf"
    export PFCTX_DEVD_PID="$_d/var/run/devd.pid"
    export PFCTX_CRON_BIN="$_d/bin/cron"
    export PFCTX_CRON_PID="$_d/var/run/cron.pid"
    export PFCTX_CRON_DIR="$_d/etc/cron.d"
    export PFCTX_DEVD_RELOAD_FILE="$_d/var/run/pfcontext.devd.reload"

    # (a) Unrelated process PID in devd.pid & cron.pid MUST NOT be killed or signaled
    sleep 30 &
    _bystander=$!
    printf '%s\n' "$_bystander" > "$PFCTX_DEVD_PID"
    printf '%s\n' "$_bystander" > "$PFCTX_CRON_PID"
    PKG_ROOTDIR="$_d" PKG_UPGRADE="" PFCTX_PKG_TEST_DAEMONS=1 PFCTX_PKG_NO_SERVICE_RELOAD=0 \
        sh "$SRC_DIR/pkg/pkg-post-install" > "$_d/reuse.log" 2>&1 || { kill "$_bystander" 2>/dev/null; return 1; }
    _bystander_alive=0
    kill -0 "$_bystander" 2>/dev/null && _bystander_alive=1
    kill -TERM "$_bystander" 2>/dev/null || true
    wait "$_bystander" 2>/dev/null || true
    _dp1=$(tr -d '[:space:]' < "$PFCTX_DEVD_PID" 2>/dev/null || true)
    _cp1=$(tr -d '[:space:]' < "$PFCTX_CRON_PID" 2>/dev/null || true)
    [ "$_bystander_alive" -eq 1 ] && grep -q 'unrelated process' "$_d/reuse.log" \
        && [ -n "$_dp1" ] && kill -0 "$_dp1" 2>/dev/null \
        && [ -n "$_cp1" ] && kill -0 "$_cp1" 2>/dev/null || {
            [ -n "$_dp1" ] && kill -TERM "$_dp1" 2>/dev/null || true
            [ -n "$_cp1" ] && kill -TERM "$_cp1" 2>/dev/null || true
            return 1
        }

    # (b) Reaper-safe pkg-post-install preserves running devd and schedules pfcontext.devd.reload;
    #     queue-runner.sh (under cron, outside pkg reaper) then restarts devd cleanly and clears marker.
    PKG_ROOTDIR="$_d" PKG_UPGRADE="" PFCTX_BOOT_ID="boot-t22" \
        PFCTX_PKG_TEST_DAEMONS=1 PFCTX_PKG_REAPER_SAFE=1 PFCTX_PKG_NO_SERVICE_RELOAD=0 \
        sh "$SRC_DIR/pkg/pkg-post-install" > "$_d/reaper_in.log" 2>&1 || {
            kill -TERM "$_dp1" "$_cp1" 2>/dev/null || true; return 1
        }
    _dp_after_hook=$(tr -d '[:space:]' < "$PFCTX_DEVD_PID" 2>/dev/null || true)
    [ "$_dp_after_hook" = "$_dp1" ] && kill -0 "$_dp1" 2>/dev/null \
        && [ -f "$PFCTX_DEVD_RELOAD_FILE" ] || {
            kill -TERM "$_dp1" "$_cp1" 2>/dev/null || true; return 1
        }

    PFCTX_BOOT_ID="boot-t22" PFCTX_MODULES_DIR="$_d/mods" PFCTX_LOG="$_d/qr.log" \
        PFCTX_EVENT_DIR="$_d/var/run/pfcontext.events" PFCTX_PKG_BUSY_FILE="$_d/var/run/pfcontext.pkg.busy" \
        sh "$_d/mods/queue-runner.sh" || {
            kill -TERM "$_dp1" "$_cp1" 2>/dev/null || true; return 1
        }
    _dp2=$(tr -d '[:space:]' < "$PFCTX_DEVD_PID" 2>/dev/null || true)
    [ -n "$_dp2" ] && [ "$_dp2" != "$_dp1" ] && kill -0 "$_dp2" 2>/dev/null \
        && [ ! -e "$PFCTX_DEVD_RELOAD_FILE" ] || {
            kill -TERM "$_dp1" "$_dp2" "$_cp1" 2>/dev/null || true; return 1
        }

    # (c) Broken pidfile with a live devd: discover only the verified daemon,
    # stop it and leave the unrelated PID from the pidfile untouched.
    sleep 30 &
    _bystander=$!
    printf '%s\n' "$_bystander" > "$PFCTX_DEVD_PID"
    printf '%s\n' "$_dp2" > "$_d/pgrep.pid"
    cat > "$_d/bin/pgrep" <<EOF
#!/bin/sh
cat "$_d/pgrep.pid"
EOF
    chmod +x "$_d/bin/pgrep"
    sed "s|^PATH=.*|PATH=$_d/bin:/usr/bin:/bin|" "$_d/mods/queue-runner.sh" > "$_d/queue-test.sh"
    printf 'boot_id=boot-t22\nattempts=0\n' > "$PFCTX_DEVD_RELOAD_FILE"
    PFCTX_BOOT_ID="boot-t22" PFCTX_MODULES_DIR="$_d/mods" PFCTX_LOG="$_d/qr.log" \
        PFCTX_EVENT_DIR="$_d/var/run/pfcontext.events" PFCTX_PKG_BUSY_FILE="$_d/var/run/pfcontext.pkg.busy" \
        sh "$_d/queue-test.sh" || { kill -TERM "$_dp2" "$_cp1" "$_bystander" 2>/dev/null || true; return 1; }
    _dp3=$(tr -d '[:space:]' < "$PFCTX_DEVD_PID" 2>/dev/null || true)
    _ok=0
    ! kill -0 "$_dp2" 2>/dev/null && kill -0 "$_bystander" 2>/dev/null \
        && [ -n "$_dp3" ] && kill -0 "$_dp3" 2>/dev/null && [ ! -e "$PFCTX_DEVD_RELOAD_FILE" ] && _ok=1
    kill "$_bystander" 2>/dev/null || true; wait "$_bystander" 2>/dev/null || true
    [ "$_ok" -eq 1 ] || { kill -TERM "$_dp2" "$_dp3" "$_cp1" 2>/dev/null || true; return 1; }
    rm -f "$PFCTX_DEVD_PID"
    printf '%s\n' "$_dp3" > "$_d/pgrep.pid"
    printf 'boot_id=boot-t22\nattempts=0\n' > "$PFCTX_DEVD_RELOAD_FILE"
    PFCTX_BOOT_ID="boot-t22" PFCTX_MODULES_DIR="$_d/mods" PFCTX_LOG="$_d/qr.log" \
        PFCTX_EVENT_DIR="$_d/var/run/pfcontext.events" PFCTX_PKG_BUSY_FILE="$_d/var/run/pfcontext.pkg.busy" \
        sh "$_d/queue-test.sh" || { kill -TERM "$_dp3" "$_cp1" 2>/dev/null || true; return 1; }
    _dp4=$(tr -d '[:space:]' < "$PFCTX_DEVD_PID" 2>/dev/null || true)
    if kill -0 "$_dp3" 2>/dev/null || [ -z "$_dp4" ] || ! kill -0 "$_dp4" 2>/dev/null; then
        kill -TERM "$_dp3" "$_dp4" "$_cp1" 2>/dev/null || true; return 1
    fi
    _dp2="$_dp4"

    # A discovered live PID with unavailable ps identity is ambiguous: do not
    # kill it or start another daemon, and retain the pending reload.
    rm -f "$PFCTX_DEVD_PID"
    printf '%s\n' "$_dp2" > "$_d/pgrep.pid"
    printf 'boot_id=boot-t22\nattempts=0\n' > "$PFCTX_DEVD_RELOAD_FILE"
    printf '#!/bin/sh\nexit 1\n' > "$_d/bin/ps"; chmod +x "$_d/bin/ps"
    _rc_ps=0
    PFCTX_BOOT_ID="boot-t22" PFCTX_MODULES_DIR="$_d/mods" PFCTX_LOG="$_d/qr.log" \
        PFCTX_EVENT_DIR="$_d/var/run/pfcontext.events" PFCTX_PKG_BUSY_FILE="$_d/var/run/pfcontext.pkg.busy" \
        sh "$_d/queue-test.sh" || _rc_ps=$?
    rm -f "$_d/bin/ps"
    [ "$_rc_ps" -ne 0 ] && kill -0 "$_dp2" 2>/dev/null \
        && [ ! -e "$PFCTX_DEVD_PID" ] && [ -f "$PFCTX_DEVD_RELOAD_FILE" ] || {
            kill -TERM "$_dp2" "$_cp1" 2>/dev/null || true; return 1
        }
    printf '%s\n' "$_dp2" > "$PFCTX_DEVD_PID"

    # (d) Reaper-safe pkg-post-deinstall does NOT kill running devd and prints operator instruction
    PKG_ROOTDIR="$_d" PKG_UPGRADE="" PFCTX_BOOT_ID="boot-t22" \
        PFCTX_PKG_TEST_DAEMONS=1 PFCTX_PKG_REAPER_SAFE=1 PFCTX_PKG_NO_SERVICE_RELOAD=0 \
        sh "$SRC_DIR/pkg/pkg-post-deinstall" > "$_d/reaper_de.log" 2>&1 || {
            kill -TERM "$_dp2" "$_cp1" 2>/dev/null || true; return 1
        }
    _dp_final=$(tr -d '[:space:]' < "$PFCTX_DEVD_PID" 2>/dev/null || true)
    _ok=0
    [ "$_dp_final" = "$_dp2" ] && kill -0 "$_dp2" 2>/dev/null \
        && grep -q 'devd was NOT killed inside pkg(8) post-deinstall' "$_d/reaper_de.log" && _ok=1
    kill -TERM "$_dp2" "$_cp1" 2>/dev/null || true
    wait_for_pid_exit "$_dp2" || true
    wait_for_pid_exit "$_cp1" || true
    [ "$_ok" -eq 1 ]
}

# ---------------------------------------------------------------- 23
# Legacy /etc/cron.d/context.pkgsave safe content-based migration:
# archives purely legacy pfcontext jobs outside cron.d, preserves user jobs and mixed files, refuses symlinks.
t23() {
    _d="$TMPDIR_ROOT/t23"

    # (a) Purely legacy context.pkgsave -> archived to /var/backups/pfcontext/ and removed from /etc/cron.d/
    mkdir -p "$_d/a/etc/cron.d" "$_d/a/var/run"
    cat > "$_d/a/etc/cron.d/context.pkgsave" <<'EOF'
SHELL=/bin/sh
PATH=/etc:/bin:/sbin:/usr/bin:/usr/sbin
* * * * * root /etc/context.d/modules/pfctl_off
@reboot root /bin/sleep 180 && /usr/bin/touch /etc/context.d/firstboot
EOF
    _orig_hash=$(sha256_file "$_d/a/etc/cron.d/context.pkgsave")
    PKG_ROOTDIR="$_d/a" PFCTX_PKG_NO_SERVICE_RELOAD=1 sh "$SRC_DIR/pkg/pkg-post-install" > "$_d/a.log" 2>&1 || return 1
    _arch_a=$(find "$_d/a/var/backups/pfcontext" -maxdepth 1 -name 'context.pkgsave.*' | head -n 1)
    [ ! -e "$_d/a/etc/cron.d/context.pkgsave" ] \
        && [ -n "$_arch_a" ] && [ -f "$_arch_a" ] \
        && [ "$(sha256_file "$_arch_a")" = "$_orig_hash" ] \
        && [ "$(file_mode "$_arch_a")" = "600" ] \
        && grep -q 'archived legacy' "$_d/a.log" || return 1

    # pkg-post-deinstall MUST NOT delete /var/backups/pfcontext archives
    PKG_ROOTDIR="$_d/a" PFCTX_PKG_NO_SERVICE_RELOAD=1 sh "$SRC_DIR/pkg/pkg-post-deinstall" >/dev/null 2>&1 || return 1
    [ -f "$_arch_a" ] && [ "$(sha256_file "$_arch_a")" = "$_orig_hash" ] || return 1

    # (b) Purely user-defined context.pkgsave -> preserved untouched in /etc/cron.d/
    mkdir -p "$_d/b/etc/cron.d" "$_d/b/var/run"
    cat > "$_d/b/etc/cron.d/context.pkgsave" <<'EOF'
# Custom admin backup
0 3 * * * root /usr/local/sbin/custom_backup.sh
EOF
    _user_hash=$(sha256_file "$_d/b/etc/cron.d/context.pkgsave")
    PKG_ROOTDIR="$_d/b" PFCTX_PKG_NO_SERVICE_RELOAD=1 sh "$SRC_DIR/pkg/pkg-post-install" > "$_d/b.log" 2>&1 || return 1
    [ -f "$_d/b/etc/cron.d/context.pkgsave" ] \
        && [ "$(sha256_file "$_d/b/etc/cron.d/context.pkgsave")" = "$_user_hash" ] \
        && [ ! -e "$_d/b/var/backups/pfcontext" ] || return 1

    # (c) Mixed file: only recognized legacy jobs are commented, user jobs and
    # commands merely mentioning context paths remain active, original archived.
    mkdir -p "$_d/c/etc/cron.d" "$_d/c/var/run"
    cat > "$_d/c/etc/cron.d/context.pkgsave" <<'EOF'
@reboot root /bin/sleep 180 && /usr/bin/touch /etc/context.d/firstboot
* * * * * root /etc/context.d/modules/pfctl_off
0 4 * * * root /usr/local/sbin/admin_report.sh
0 5 * * * root /usr/bin/echo /etc/context.d/ContextOnly
0 4 * * * root /etc/context.d/modules/ResizeZfs
0 5 * * * backup /etc/context.d/ContextOnly
EOF
    _mix_hash=$(sha256_file "$_d/c/etc/cron.d/context.pkgsave")
    PKG_ROOTDIR="$_d/c" PFCTX_PKG_NO_SERVICE_RELOAD=1 sh "$SRC_DIR/pkg/pkg-post-install" > "$_d/c.log" 2>&1 || return 1
    _arch_c=$(find "$_d/c/var/backups/pfcontext" -maxdepth 1 -name 'context.pkgsave.*' | head -n 1)
    [ -f "$_d/c/etc/cron.d/context.pkgsave" ] \
        && ! grep -qE '^(@reboot|\* \* \* \* \*) root .*context\.d' "$_d/c/etc/cron.d/context.pkgsave" \
        && grep -q '^#.*@reboot root /bin/sleep 180' "$_d/c/etc/cron.d/context.pkgsave" \
        && grep -q '^#.*\* \* \* \* \* root /etc/context.d/modules/pfctl_off' "$_d/c/etc/cron.d/context.pkgsave" \
        && grep -qx '0 4 \* \* \* root /usr/local/sbin/admin_report.sh' "$_d/c/etc/cron.d/context.pkgsave" \
        && grep -qx '0 5 \* \* \* root /usr/bin/echo /etc/context.d/ContextOnly' "$_d/c/etc/cron.d/context.pkgsave" \
        && grep -qx '0 4 \* \* \* root /etc/context.d/modules/ResizeZfs' "$_d/c/etc/cron.d/context.pkgsave" \
        && grep -qx '0 5 \* \* \* backup /etc/context.d/ContextOnly' "$_d/c/etc/cron.d/context.pkgsave" \
        && [ -n "$_arch_c" ] && [ "$(sha256_file "$_arch_c")" = "$_mix_hash" ] \
        && grep -q 'WARNING:.*both legacy pfcontext jobs' "$_d/c.log" || return 1

    # (d) Symlink context.pkgsave -> fail-closed without touching victim target
    mkdir -p "$_d/s/etc/cron.d" "$_d/s/var/run"
    printf 'DO_NOT_TOUCH\n' > "$_d/s/victim"
    ln -s "$_d/s/victim" "$_d/s/etc/cron.d/context.pkgsave"
    _rc_s=0
    PKG_ROOTDIR="$_d/s" PFCTX_PKG_NO_SERVICE_RELOAD=1 sh "$SRC_DIR/pkg/pkg-post-install" >/dev/null 2>&1 || _rc_s=$?
    [ "$_rc_s" -ne 0 ] && [ -L "$_d/s/etc/cron.d/context.pkgsave" ] && [ "$(cat "$_d/s/victim")" = "DO_NOT_TOUCH" ]
}

# ---------------------------------------------------------------- 24
# D-22 RED/GREEN: atomic staging preserves existing repo on build failure; CE 2.9 uses OSVERSION 1600018.
t24() {
    _d="$TMPDIR_ROOT/t24"
    mkdir -p "$_d/out/pfsense-2.8-freebsd15/repo"
    printf 'KEEP_EXISTING_REPO\n' > "$_d/out/pfsense-2.8-freebsd15/repo/sentinel.pkg"

    # Wrapper pkg that passes --version/help/create/info but fails on `repo`
    cat > "$_d/fake_pkg" <<EOF
#!/bin/sh
for _a in "\$@"; do
    if [ "\$_a" = "repo" ]; then
        echo "simulated repo failure" >&2
        exit 1
    fi
done
exec "$PKG_REAL" "\$@"
EOF
    chmod 0755 "$_d/fake_pkg"
    _rc_fail=0
    PFCTX_PKG_BIN="$_d/fake_pkg" sh "$BUILD_SCRIPT" --src-dir "$SRC_DIR" --out-dir "$_d/out" --target ce28 >/dev/null 2>&1 || _rc_fail=$?
    [ "$_rc_fail" -ne 0 ] \
        && [ -f "$_d/out/pfsense-2.8-freebsd15/repo/sentinel.pkg" ] \
        && [ "$(cat "$_d/out/pfsense-2.8-freebsd15/repo/sentinel.pkg")" = "KEEP_EXISTING_REPO" ] || return 1

    # Verify CE 2.9 default OSVERSION=1600018 in build-package.sh
    grep -q 'PFCTX_CE29_OSVERSION:-1600018' "$BUILD_SCRIPT"
}

# Run a single named test function inside a subshell and report its outcome.
# Args: $1 - case num, $2 - title, $3 - function name. Returns: 0.
# Busy ownership checks must reject a different live pkg but accept a reused
# non-pkg PID or a pkg PID whose start time no longer matches the marker.
t25() {
    _d="$TMPDIR_ROOT/t25"
    mkdir -p "$_d/root/var/run"
    _busy="$_d/root/var/run/pfcontext.pkg.busy"
    sleep 30 &
    _other=$!
    printf 'pkg_pid=%s\npkg_start=old\nboot_id=boot-t25\ncreated_at=1\n' "$_other" > "$_busy"
    _rc=0
    PKG_ROOTDIR="$_d/root" PFCTX_BOOT_ID=boot-t25 sh "$SRC_DIR/pkg/pkg-pre-install" > "$_d/reused.log" 2>&1 || _rc=$?
    kill "$_other" 2>/dev/null || true; wait "$_other" 2>/dev/null || true
    [ "$_rc" -eq 0 ] || return 1
    rm -f "$_busy"

    cp "$(command -v sleep)" "$_d/pkg"
    "$_d/pkg" 30 &
    _other=$!
    _start=$(TZ=UTC LC_ALL=C ps -o lstart= -p "$_other" | awk '{$1=$1; print}')
    printf 'pkg_pid=%s\npkg_start=%s\nboot_id=boot-t25\ncreated_at=1\n' "$_other" "$_start" > "$_busy"
    _rc=0
    PKG_ROOTDIR="$_d/root" PFCTX_BOOT_ID=boot-t25 sh "$SRC_DIR/pkg/pkg-pre-install" > "$_d/live.log" 2>&1 || _rc=$?
    [ "$_rc" -ne 0 ] && grep -q "^pkg_pid=${_other}$" "$_busy" || { kill "$_other" 2>/dev/null; wait "$_other" 2>/dev/null || true; return 1; }
    printf 'pkg_pid=%s\npkg_start=wrong-start\nboot_id=boot-t25\ncreated_at=1\n' "$_other" > "$_busy"
    _rc=0
    PKG_ROOTDIR="$_d/root" PFCTX_BOOT_ID=boot-t25 sh "$SRC_DIR/pkg/pkg-pre-install" > "$_d/start.log" 2>&1 || _rc=$?
    kill "$_other" 2>/dev/null || true; wait "$_other" 2>/dev/null || true
    [ "$_rc" -eq 0 ]
}

# ND-03: devd restarted by queue-runner.sh must not inherit its run identity,
# otherwise every later devd-launched ResizeZfs logs the same stale RUN id.
t26() {
    _d="$TMPDIR_ROOT/t26"
    mkdir -p "$_d/var/run" "$_d/etc" "$_d/bin" "$_d/mods"
    cp "$SRC_DIR/etc/context.d/modules/"*.sh "$_d/mods/"
    cp "$SRC_DIR/etc/context.d/VERSION" "$_d/VERSION"
    : > "$_d/etc/pfSense-devd.conf"
    cat > "$_d/bin/devd" <<EOF
#!/bin/sh
env | grep '^PFCTX_' > "$_d/devd.env"
sh -c 'trap "exit 0" TERM; printf "%s\\n" "\$\$" > "\$1"; while :; do sleep 1; done' mock_devd "$_d/var/run/devd.pid" </dev/null >/dev/null 2>&1 &
_n=0; while [ ! -s "$_d/var/run/devd.pid" ] && [ "\$_n" -lt 100 ]; do sleep 0.05; _n=\$((_n + 1)); done
EOF
    chmod 0755 "$_d/bin/devd"
    printf '#!/bin/sh\nexit 1\n' > "$_d/bin/pgrep"; chmod 0755 "$_d/bin/pgrep"
    sed "s|^PATH=.*|PATH=$_d/bin:/usr/bin:/bin|" "$_d/mods/queue-runner.sh" > "$_d/queue-test.sh"
    printf 'boot_id=boot-t26\nattempts=0\n' > "$_d/var/run/pfcontext.devd.reload"
    env -u PFCTX_RUN_ID -u PFCTX_VERSION -u PFCTX_EVENT_TYPE \
        PFCTX_DEVD_BIN="$_d/bin/devd" PFCTX_DEVD_CONF="$_d/etc/pfSense-devd.conf" PFCTX_DEVD_PID="$_d/var/run/devd.pid" \
        PFCTX_DEVD_RELOAD_FILE="$_d/var/run/pfcontext.devd.reload" PFCTX_BOOT_ID="boot-t26" PFCTX_MODULES_DIR="$_d/mods" \
        PFCTX_LOG="$_d/qr.log" PFCTX_EVENT_DIR="$_d/var/run/pfcontext.events" PFCTX_PKG_BUSY_FILE="$_d/var/run/pfcontext.pkg.busy" \
        PFCTX_RUN_LOCK="$_d/run.lock" PFCTX_RESIZE_LOCK="$_d/resize.lock" PFCTX_DNS_PENDING_FILE="$_d/var/run/dns.pending" \
        sh "$_d/queue-test.sh"
    _rc=$?
    _p=$(cat "$_d/var/run/devd.pid" 2>/dev/null)
    [ -n "$_p" ] && kill -TERM "$_p" 2>/dev/null
    [ "$_rc" -eq 0 ] && [ -s "$_d/devd.env" ] && [ ! -e "$_d/var/run/pfcontext.devd.reload" ] \
        && ! grep -Eq '^PFCTX_(RUN_ID|VERSION|EVENT_TYPE)=' "$_d/devd.env" \
        && grep -q 'Completed reaper-safe deferred devd reload' "$_d/qr.log"
}

run_case() {
    num="$1"; title="$2"; fn="$3"
    if ( "$fn" ) > "$TMPDIR_ROOT/case_$num.out" 2>&1; then
        report_case "$num" "$title" "PASS" "ok"
    else
        report_case "$num" "$title" "FAIL" "assertion_failed"
        [ -n "${PFCTX_DEBUG:-}" ] && sed 's/^/    | /' "$TMPDIR_ROOT/case_$num.out"
    fi
}

# ---------------------------------------------------------------- 27
# 1.6: the early boot hook is added to /etc/rc.custom_boot_early without touching user
# content and removed again on pkg delete (not on upgrade).
t27() {
    _d="$TMPDIR_ROOT/t27"
    _h="$_d/root/etc/rc.custom_boot_early"
    mkdir -p "$_d/root/etc" "$_d/root/var/run"
    _t27_post() { PKG_ROOTDIR="$_d/root" PKG_UPGRADE="$1" PFCTX_PKG_NO_SERVICE_RELOAD=1 sh "$SRC_DIR/pkg/pkg-post-install" >/dev/null 2>&1; }
    _t27_pre() { PKG_ROOTDIR="$_d/root" PKG_UPGRADE="$1" sh "$SRC_DIR/pkg/pkg-pre-deinstall" >/dev/null 2>&1; }
    # Absent file: created executable, once; kept on upgrade; removed on delete.
    _t27_post "" && [ "$(file_mode "$_h")" = "755" ] && head -n 1 "$_h" | grep -qx '#!/bin/sh' || return 1
    _t27_post true && [ "$(grep -c 'iface-remap' "$_h")" -eq 1 ] \
        && [ "$(grep -c 'pfcontext-early-context' "$_h")" -eq 1 ] \
        && sed -n 3p "$_h" | grep -q 'ContextOnly --early' && sh -n "$_h" || return 1
    # An upgrade from 0.5.01 (iface-remap line only) adds the early line once, right after it.
    printf '#!/bin/sh\nif [ -x /etc/context.d/modules/iface-remap.sh ]; then /etc/context.d/modules/iface-remap.sh; fi # pfcontext-iface-remap\n' > "$_h"
    _t27_post true && [ "$(grep -c 'pfcontext-early-context' "$_h")" -eq 1 ] \
        && sed -n 3p "$_h" | grep -q 'pfcontext-early-context' || return 1
    _t27_post true && [ "$(grep -c 'pfcontext-early-context' "$_h")" -eq 1 ] || return 1
    _t27_pre true && [ -f "$_h" ] || return 1
    _t27_pre "" && [ ! -e "$_h" ] || return 1
    # User script: our line goes right after the shebang so a trailing exit cannot skip it.
    printf '#!/bin/sh\necho user\nexit 0\n' > "$_h"; chmod 700 "$_h"; cp "$_h" "$_d/user"
    _t27_post "" && [ "$(file_mode "$_h")" = "700" ] \
        && sed -n 2p "$_h" | grep -q 'iface-remap' && sh -n "$_h" || return 1
    _t27_pre "" && cmp -s "$_d/user" "$_h" && [ "$(file_mode "$_h")" = "700" ] || return 1
    # Disabled, non-shell or symlinked hook files are left alone.
    chmod 600 "$_h"; _t27_post "" && cmp -s "$_d/user" "$_h" || return 1
    printf '#!/usr/local/bin/php\n<?php\n' > "$_h"; chmod 755 "$_h"; cp "$_h" "$_d/user"
    _t27_post "" && cmp -s "$_d/user" "$_h" || return 1
    rm -f "$_h"; ln -s "$_d/user" "$_h"
    _t27_post "" && [ -L "$_h" ] && _t27_pre "" && [ -L "$_h" ] && grep -q php "$_d/user" || return 1
    # A disabled file with our exact lines is not changed by an upgrade or by a deinstall.
    rm -f "$_h"; _t27_post "" && chmod 600 "$_h" && cp "$_h" "$_d/dis" || return 1
    _t27_post true && cmp -s "$_d/dis" "$_h" && _t27_pre "" && cmp -s "$_d/dis" "$_h" || return 1
    # A line with our marker but another body is user content: install leaves the file, deinstall keeps the line.
    printf '#!/bin/sh\nif [ -x /etc/context.d/ContextOnly ]; then /etc/context.d/ContextOnly --early; echo mine; fi # pfcontext-early-context\n' > "$_h"
    chmod 755 "$_h"; cp "$_h" "$_d/mine"
    _t27_post true && cmp -s "$_d/mine" "$_h" && _t27_pre "" && cmp -s "$_d/mine" "$_h"
}

# ---------------------------------------------------------------- 28
# The one-time DHCP cleanup is requested only by a fresh installation.
t28() {
    _d="$TMPDIR_ROOT/t28"
    mkdir -p "$_d/root/etc/context.d" "$_d/root/var/run"
    _t28_p="$_d/root/etc/context.d/dhcp.cleanup.pending"
    _t28_post() { PKG_ROOTDIR="$_d/root" PKG_UPGRADE="$1" PFCTX_PKG_NO_SERVICE_RELOAD=1 sh "$SRC_DIR/pkg/pkg-post-install" >/dev/null 2>&1; }
    _t28_post true && [ ! -e "$_t28_p" ] || return 1
    _t28_post "" && [ -f "$_t28_p" ] || return 1
    PKG_ROOTDIR="$_d/root" PKG_UPGRADE="" sh "$SRC_DIR/pkg/pkg-pre-deinstall" >/dev/null 2>&1 && [ ! -e "$_t28_p" ] || return 1
    : > "$_d/root/etc/context.d/dhcp.cleanup.done"
    _t28_post "" && [ ! -e "$_t28_p" ] && [ -f "$_d/root/etc/context.d/dhcp.cleanup.done" ]
}

# ---------------------------------------------------------------- 29
# A fresh installation remembers the web GUI certificate and holds it until the next boot.
t29() {
    command -v xml >/dev/null 2>&1 || command -v "${XMLSTARLET_BINARY:-xmlstarlet}" >/dev/null 2>&1 || return 1
    _d="$TMPDIR_ROOT/t29"
    mkdir -p "$_d/root/etc/context.d" "$_d/root/var/run" "$_d/root/cf/conf" "$_d/bin"
    ln -s "$(command -v xml || command -v "${XMLSTARLET_BINARY:-xmlstarlet}")" "$_d/bin/xml"
    printf '<pfsense><system><webgui><ssl-certref>abc</ssl-certref></webgui></system><cert><refid>abc</refid><crt>CRTDATA</crt></cert></pfsense>\n' > "$_d/root/cf/conf/config.xml"
    _t29_s="$_d/root/etc/context.d/webgui.cert.installed"
    _t29_h="$_d/root/var/run/pfcontext.cert.hold"
    _t29_post() { PATH="$_d/bin:$PATH" PKG_ROOTDIR="$_d/root" PKG_UPGRADE="$1" PFCTX_PKG_NO_SERVICE_RELOAD=1 sh "$SRC_DIR/pkg/pkg-post-install" >/dev/null 2>&1; }
    _t29_cfg=$(sha256_file "$_d/root/cf/conf/config.xml")
    _t29_post true && [ ! -e "$_t29_s" ] || return 1
    _t29_post "" && [ -f "$_t29_h" ] && [ "$(cat "$_t29_s")" = "$(printf 'CRTDATA' | sha256sum | awk '{print $1}')" ] \
        && [ "$(sha256_file "$_d/root/cf/conf/config.xml")" = "$_t29_cfg" ] || return 1
    PKG_ROOTDIR="$_d/root" PKG_UPGRADE="" sh "$SRC_DIR/pkg/pkg-pre-deinstall" >/dev/null 2>&1 && [ ! -e "$_t29_s" ]
}

# ---------------------------------------------------------------- 30
# A fresh installation remembers the SSH host keys, also when there are none yet.
t30() {
    _d="$TMPDIR_ROOT/t30"
    mkdir -p "$_d/root/etc/context.d" "$_d/root/etc/ssh" "$_d/root/var/run"
    _t30_s="$_d/root/etc/context.d/sshkeys.installed"
    _t30_h="$_d/root/var/run/pfcontext.cert.hold"
    _t30_post() { PKG_ROOTDIR="$_d/root" PKG_UPGRADE="$1" PFCTX_PKG_NO_SERVICE_RELOAD=1 sh "$SRC_DIR/pkg/pkg-post-install" >/dev/null 2>&1; }
    _t30_post true && [ ! -e "$_t30_s" ] || return 1
    _t30_post "" && [ -f "$_t30_s" ] && [ ! -s "$_t30_s" ] && [ -f "$_t30_h" ] || return 1
    printf 'PUBKEY\n' > "$_d/root/etc/ssh/ssh_host_ed25519_key.pub"
    _t30_post "" && [ "$(cat "$_t30_s")" = "ed25519 $(printf 'PUBKEY\n' | sha256sum | awk '{print $1}')" ] \
        && [ "$(cat "$_d/root/etc/ssh/ssh_host_ed25519_key.pub")" = PUBKEY ] || return 1
    PKG_ROOTDIR="$_d/root" PKG_UPGRADE="" sh "$SRC_DIR/pkg/pkg-pre-deinstall" >/dev/null 2>&1 && [ ! -e "$_t30_s" ]
}

# ---------------------------------------------------------------- 31
# The golden image manifest survives an upgrade and is removed together with the package.
t31() {
    _d="$TMPDIR_ROOT/t31"
    mkdir -p "$_d/root/etc/context.d" "$_d/root/var/run"
    _t31_m="$_d/root/etc/context.d/golden-image.manifest"
    printf 'version=x\n' > "$_t31_m"
    PKG_ROOTDIR="$_d/root" PKG_UPGRADE="true" sh "$SRC_DIR/pkg/pkg-pre-deinstall" >/dev/null 2>&1 && [ -f "$_t31_m" ] || return 1
    PKG_ROOTDIR="$_d/root" PKG_UPGRADE="" sh "$SRC_DIR/pkg/pkg-pre-deinstall" >/dev/null 2>&1 && [ ! -e "$_t31_m" ]
}




run_case 1  "Контракт сборки: build-package.sh, pkg/*, отсутствие rc.initial, актуальный INSTALL" t01
run_case 2  "Отказ сборки при отсутствии совместимого pkg (без имитации)" t02
run_case 3  "Отказ сборки при невалидной VERSION, наличии etc/rc.initial и инъекции ABI" t03
run_case 4  "Реальная сборка pkg create (--target all и custom --no-repo): ABI, xmlstarlet, 22 файла, SHA256SUMS" t04
run_case 5  "Проверка архива и +MANIFEST: root:wheel, права 0755/0644 на все 22 файла, без захвата системных каталогов" t05
run_case 6  "Создание локальных репозиториев pkg repo для CE 2.8 (FreeBSD 15) и CE 2.9 (FreeBSD 16)" t06
run_case 7  "RED: pkg install без зависимости xmlstarlet в репозитории завершается отказом" t07
run_case 8  "GREEN: установка из локального репозитория (xmlstarlet 1.6.1_1) сохраняет config.xml, SSH и rc.initial" t08
run_case 9  "Миграция старой установки: предупреждение по rc.initial без правки, очистка legacy-маркера" t09
run_case 10 "Повторная установка (pkg install -f) идемпотентна и сохраняет состояние" t10
run_case 11 "Обновление пакета (0.4.15 -> 0.4.16) сохраняет config.xml, firstboot и SSH" t11
run_case 12 "Откат версии (0.4.16 -> 0.4.15 через pkg add -f и репозиторий) сохраняет config.xml и firstboot" t12
run_case 13 "Удаление пакета (pkg delete) удаляет файлы пакета, сохраняя config.xml, firstboot и SSH" t13
run_case 14 "Устойчивость lifecycle-скриптов pkg/* к символическим ссылкам в /var/run" t14
run_case 15 "Мульти-ABI сборка и изоляция: CE 2.8.x (FreeBSD:15:amd64) и CE 2.9.x (FreeBSD:16:amd64)" t15
run_case 16 "Перезапуск и проверка devd/cron в pkg-post-*: отказ от SIGHUP для devd, RED/GREEN верификация" t16
run_case 17 "Защита от гонок: pkg* <-> ContextOnly, ResizeZfs, queue-runner.sh, pfctl_off (и stale busy)" t17
run_case 18 "Сохранность lock-файлов (inode), config.xml, журналов и резервных копий при install/upgrade/delete" t18
run_case 19 "Безопасное обновление и удаление пакета при активном PFCTL=NO (без отключения доступа)" t19
run_case 20 "Контракт AGENTS.md: обязательное использование MCP Context7 и сборка пакетов при повышении версии" t20
run_case 21 "D-20: защита pkg.busy от конкурентных pkg, ожидание boot.lock.worker и сохранность при сбое pre-deinstall" t21
run_case 22 "D-21: защита от PID reuse для devd/cron и reaper-safe перезапуск devd через queue-runner.sh" t22
run_case 23 "Безопасная миграция legacy /etc/cron.d/context.pkgsave (архивация, сохранность user/mixed, отказ symlink)" t23
run_case 24 "D-22: атомарная сборка repo (сохранность рабочего repo при сбое) и CE 2.9 OSVERSION=1600018" t24
run_case 25 "D-20: проверка процесса и времени старта владельца pkg.busy" t25
run_case 26 "ND-03: devd после отложенного перезапуска не наследует идентификатор запуска queue-runner" t26
run_case 27 "1.6: загрузочный хук rc.custom_boot_early устанавливается и удаляется без потери пользовательского содержимого" t27
run_case 28 "Одноразовая очистка DHCP запрашивается только при новой установке" t28
run_case 29 "Новая установка запоминает сертификат веб-интерфейса" t29
run_case 30 "Новая установка запоминает SSH-ключи хоста" t30
run_case 31 "Манифест золотого образа сохраняется при обновлении и удаляется вместе с пакетом" t31

echo "SUMMARY: PASS=$PASS_COUNT FAIL=$FAIL_COUNT SKIP=$SKIP_COUNT"
[ "$FAIL_COUNT" -eq 0 ]
