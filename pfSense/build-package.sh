#!/bin/sh
# =============================================================================
# Script: build-package.sh
# Purpose: Build genuine FreeBSD/pfSense pkg(8) installation packages, SHA256
#   checksums, and local pkg(8) repositories (`pkg create` + `pkg repo`)
#   separately for pfSense CE 2.8.x (FreeBSD 15 amd64) and pfSense CE 2.9.x
#   (FreeBSD 16 amd64). Refuses to imitate package building if a compatible
#   `pkg` binary is missing.
# Inputs:
#   CLI flags:
#     --src-dir <dir>   Source root containing etc/, usr/, pkg/ (default: script dir)
#     --out-dir <dir>   Output directory (default: <src-dir>/dist)
#     --target <mode>   all (default: ce28+ce29), ce28, ce29, or custom
#     --no-repo         Build .pkg and .sha256 only without running `pkg repo`
#     -h, --help        Print usage and exit 0
#   Env overrides:
#     PFCTX_PKG_BIN             Explicit path/name of FreeBSD pkg / pkg-static
#     PFCTX_SRC_DIR             Source root override
#     PFCTX_OUT_DIR             Output dir override
#     PFCTX_PKG_TARGET          Target selector (all|ce28|ce29|custom)
#     PFCTX_PKG_ABI             Custom ABI (used when --target custom or alone)
#     PFCTX_PKG_OSVERSION       Custom OSVERSION (used with custom ABI)
#     PFCTX_CE28_OSVERSION      CE 2.8 / FreeBSD 15 OSVERSION (default: 1500029)
#     PFCTX_CE29_OSVERSION      CE 2.9 / FreeBSD 16 OSVERSION (default: 1600018)
#     PFCTX_XMLSTARLET_VERSION  Dependency version (default: 1.6.1)
#     PFCTX_BUILD_REPO          1 (default) or 0 (skip pkg repo)
#     PFCTX_REPO_KEEP_OLD       0 (default) or 1 (keep older .pkg files in repo)
# Outputs / Exit codes:
#   0 - target package(s) (and repo(s), unless --no-repo) built and verified
#   1 - missing compatible pkg, invalid VERSION/ABI, legacy rc.initial present,
#       syntax failure, or pkg create/repo/verify error
#   2 - invalid CLI usage
# Dependencies:
#   POSIX /bin/sh, FreeBSD pkg(8) (`pkg create`, `pkg repo`, `pkg info`),
#   mktemp, install, cp, rm, grep, awk, tr, sha256sum or sha256.
# Modified system files:
#   Writes artifacts under $OUT_DIR:
#     pfsense-2.8-freebsd15/pfcontext-<VERSION>.pkg(.sha256) + repo/
#     pfsense-2.9-freebsd16/pfcontext-<VERSION>.pkg(.sha256) + repo/
#     SHA256SUMS (when --target all).
# Side effects:
#   Stages files in a temporary 0700 directory cleaned up on EXIT/INT/TERM.
# FreeBSD / pfSense specifics:
#   Builds separate ABI packages for pfSense CE 2.8.x (FreeBSD:15:amd64,
#   OSVERSION 1500029) and pfSense CE 2.9.x (FreeBSD:16:amd64, OSVERSION
#   1600018); depends on textproc/xmlstarlet; never packages /etc/rc.initial
#   and never owns system directories (/etc, /etc/cron.d, /etc/devd, /usr/local/etc/rc.d, /usr/local/etc/newsyslog.conf.d).
# =============================================================================

set -eu

SCRIPT_DIR=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
SRC_DIR="${PFCTX_SRC_DIR:-$SCRIPT_DIR}"
OUT_DIR="${PFCTX_OUT_DIR:-}"
BUILD_REPO="${PFCTX_BUILD_REPO:-1}"
TARGET="${PFCTX_PKG_TARGET:-}"
CUSTOM_ABI_SET=0
if [ -n "${PFCTX_PKG_ABI:-}" ]; then
    CUSTOM_ABI_SET=1
fi
PKG_ABI="${PFCTX_PKG_ABI:-FreeBSD:15:amd64}"
PKG_OSVERSION="${PFCTX_PKG_OSVERSION:-1500029}"
XMLSTARLET_VERSION="${PFCTX_XMLSTARLET_VERSION:-1.6.1}"
REPO_KEEP_OLD="${PFCTX_REPO_KEEP_OLD:-0}"
STAGE_WORK=""

# Print CLI usage instructions to stdout.
# Args: none. Returns: 0.
_bp_usage() {
    cat <<'EOF'
Usage: build-package.sh [--src-dir DIR] [--out-dir DIR] [--target all|ce28|ce29|custom] [--no-repo] [-h|--help]

Builds separate FreeBSD pkg(8) packages and local repos for pfSense CE 2.8.x (FreeBSD:15:amd64)
and pfSense CE 2.9.x (FreeBSD:16:amd64) under dist/.
EOF
}

# Print an error message to stderr and terminate with exit code 1.
# Args: $1 - error message. Returns: does not return (exit 1).
_bp_die() {
    printf 'build-package.sh: ERROR: %s\n' "$1" >&2
    exit 1
}

# Clean up temporary 0700 staging directory on exit or signal.
# Args: none. Returns: 0.
_bp_cleanup() {
    if [ -n "${STAGE_WORK:-}" ] && [ -d "$STAGE_WORK" ]; then
        rm -rf "$STAGE_WORK" 2>/dev/null || true
    fi
}

# Parse CLI flags and resolve source/output directories and build target.
while [ "$#" -gt 0 ]; do
    case "$1" in
        --src-dir)
            [ "$#" -ge 2 ] || { _bp_usage >&2; exit 2; }
            SRC_DIR="$2"
            shift 2
            ;;
        --out-dir)
            [ "$#" -ge 2 ] || { _bp_usage >&2; exit 2; }
            OUT_DIR="$2"
            shift 2
            ;;
        --target)
            [ "$#" -ge 2 ] || { _bp_usage >&2; exit 2; }
            TARGET="$2"
            shift 2
            ;;
        --no-repo)
            BUILD_REPO="0"
            shift
            ;;
        -h|--help)
            _bp_usage
            exit 0
            ;;
        *)
            printf 'build-package.sh: unknown option: %s\n' "$1" >&2
            _bp_usage >&2
            exit 2
            ;;
    esac
done

if [ -z "$TARGET" ]; then
    if [ "$CUSTOM_ABI_SET" -eq 1 ]; then
        TARGET="custom"
    else
        TARGET="all"
    fi
fi

case "$TARGET" in
    all|ce28|ce29|custom) ;;
    *)
        printf 'build-package.sh: invalid target: %s\n' "$TARGET" >&2
        _bp_usage >&2
        exit 2
        ;;
esac

SRC_DIR=$(CDPATH='' cd -- "$SRC_DIR" && pwd)
[ -n "$OUT_DIR" ] || OUT_DIR="$SRC_DIR/dist"

# Locate a real FreeBSD pkg binary supporting `create` and `repo`. Never imitates pkg.
# Args: none. Output: executable path on stdout. Returns: 0 if valid pkg found, 1 otherwise.
_bp_find_pkg() {
    if [ -n "${PFCTX_PKG_BIN:-}" ]; then
        _bf_bin=""
        case "$PFCTX_PKG_BIN" in
            */*) [ -x "$PFCTX_PKG_BIN" ] && _bf_bin="$PFCTX_PKG_BIN" ;;
            *)   _bf_bin=$(command -v "$PFCTX_PKG_BIN" 2>/dev/null || true) ;;
        esac
        if [ -n "$_bf_bin" ] && [ -x "$_bf_bin" ] \
            && "$_bf_bin" --version >/dev/null 2>&1 \
            && "$_bf_bin" help create >/dev/null 2>&1 \
            && "$_bf_bin" help repo >/dev/null 2>&1; then
            printf '%s' "$_bf_bin"
            return 0
        fi
        return 1
    fi
    for _bf_cand in pkg-static pkg /usr/local/sbin/pkg-static /usr/local/sbin/pkg /opt/pf/pkg-tools/sbin/pkg /opt/pf/pkg-tools/bin/pkg; do
        _bf_bin=""
        case "$_bf_cand" in
            /*) [ -x "$_bf_cand" ] && _bf_bin="$_bf_cand" ;;
            *)  _bf_bin=$(command -v "$_bf_cand" 2>/dev/null || true) ;;
        esac
        [ -n "$_bf_bin" ] && [ -x "$_bf_bin" ] || continue
        if "$_bf_bin" --version >/dev/null 2>&1 \
            && "$_bf_bin" help create >/dev/null 2>&1 \
            && "$_bf_bin" help repo >/dev/null 2>&1; then
            printf '%s' "$_bf_bin"
            return 0
        fi
    done
    return 1
}

# Read and strictly validate semantic package version from etc/context.d/VERSION.
# Args: $1 - VERSION file path. Output: validated X.Y.Z string on stdout. Returns: 0/1.
_bp_read_version() {
    _brv_file="$1"
    [ -r "$_brv_file" ] && [ ! -L "$_brv_file" ] || return 1
    _brv_val=$(tr -d '\r\n' < "$_brv_file" 2>/dev/null | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//' || true)
    case "$_brv_val" in
        ''|*[!0-9.]*) return 1 ;;
    esac
    if printf '%s\n' "$_brv_val" | grep -Eq '^[0-9]+\.[0-9]+\.[0-9]+$'; then
        printf '%s' "$_brv_val"
        return 0
    fi
    return 1
}

# Compute lowercase 64-hex SHA256 digest of a file using sha256sum or FreeBSD sha256.
# Args: $1 - file path. Output: 64-char hex digest on stdout. Returns: 0 on success, 1 on failure.
_bp_sha256_file() {
    _bsf_path="$1"
    _bsf_hex=""
    if command -v sha256sum >/dev/null 2>&1; then
        _bsf_hex=$(sha256sum "$_bsf_path" 2>/dev/null | awk '{print $1}')
    elif command -v sha256 >/dev/null 2>&1; then
        _bsf_hex=$(sha256 -q "$_bsf_path" 2>/dev/null)
    else
        return 1
    fi
    printf '%s\n' "$_bsf_hex" | grep -Eq '^[0-9a-fA-F]{64}$' || return 1
    printf '%s' "$_bsf_hex"
}

# Validate source tree invariants and stage exact runtime files with explicit permissions.
# Args: $1 - source root, $2 - staging root, $3 - plist output path. Returns: 0 or exits 1.
_bp_stage_tree() {
    _bst_src="$1"
    _bst_stage="$2"
    _bst_plist="$3"

    [ ! -e "$_bst_src/etc/rc.initial" ] || _bp_die "Refusing to package deprecated etc/rc.initial"

    : > "$_bst_plist"
    printf '@owner root\n@group wheel\n' >> "$_bst_plist"
    printf '@dir(root,wheel,0755) /etc/context.d\n' >> "$_bst_plist"
    printf '@dir(root,wheel,0755) /etc/context.d/modules\n' >> "$_bst_plist"

    # Mode 0755 executables
    for _bst_rel in \
        usr/local/etc/rc.d/pfcontext.sh \
        etc/context.d/ContextOnly \
        etc/context.d/modules/ResizeZfs \
        etc/context.d/modules/iface-remap.sh \
        etc/context.d/modules/pfctl_off \
        etc/context.d/modules/queue-runner.sh \
        etc/phpshellsessions/ChangePassTool \
        etc/phpshellsessions/pfctxDhcpCleanup \
        etc/phpshellsessions/pfctxGuiCert \
        etc/phpshellsessions/pfctxSshd \
        usr/local/sbin/pfcontext-golden-image; do
        _bst_s="${_bst_src}/${_bst_rel}"
        _bst_d="${_bst_stage}/${_bst_rel}"
        [ -f "$_bst_s" ] && [ ! -L "$_bst_s" ] || _bp_die "Missing required executable file: $_bst_s"
        mkdir -p "$(dirname -- "$_bst_d")"
        install -m 0755 "$_bst_s" "$_bst_d"
        case "$_bst_rel" in
            etc/phpshellsessions/*) ;;
            *) sh -n "$_bst_d" || _bp_die "Syntax check failed (sh -n): $_bst_rel" ;;
        esac
        printf '@(root,wheel,0755) /%s\n' "$_bst_rel" >> "$_bst_plist"
    done

    # Mode 0644 data, libraries, cron and devd configs
    for _bst_rel in \
        etc/context.d/VERSION \
        etc/context.d/modules/addsshkey.sh \
        etc/context.d/modules/lock.sh \
        etc/context.d/modules/net-state.sh \
        etc/context.d/modules/pfctl.sh \
        etc/context.d/modules/reload-iface.sh \
        etc/context.d/modules/sshd.sh \
        etc/context.d/modules/sync-conf.sh \
        etc/cron.d/context \
        etc/devd/context.conf \
        usr/local/etc/newsyslog.conf.d/pfcontext.conf; do
        _bst_s="${_bst_src}/${_bst_rel}"
        _bst_d="${_bst_stage}/${_bst_rel}"
        [ -f "$_bst_s" ] && [ ! -L "$_bst_s" ] || _bp_die "Missing required file: $_bst_s"
        mkdir -p "$(dirname -- "$_bst_d")"
        install -m 0644 "$_bst_s" "$_bst_d"
        case "$_bst_rel" in
            *.sh) sh -n "$_bst_d" || _bp_die "Syntax check failed (sh -n): $_bst_rel" ;;
        esac
        printf '@(root,wheel,0644) /%s\n' "$_bst_rel" >> "$_bst_plist"
    done
}

# Write FreeBSD pkg(8) +MANIFEST for a specific target ABI and copy lifecycle hook scripts.
# Args: $1 - source root, $2 - metadata dir, $3 - version, $4 - ABI, $5 - xmlstarlet version, $6 - target label.
# Returns: 0 or exits 1.
_bp_prepare_metadata() {
    _bpm_src="$1"
    _bpm_meta="$2"
    _bpm_ver="$3"
    _bpm_abi="$4"
    _bpm_xver="$5"
    _bpm_label="$6"

    cat > "${_bpm_meta}/+MANIFEST" <<EOF
{
  "name": "pfcontext",
  "version": "${_bpm_ver}",
  "origin": "sysutils/pfcontext",
  "comment": "OpenNebula VM contextualization scripts for pfSense (${_bpm_label})",
  "desc": "Automates initial and runtime OpenNebula contextualization for ${_bpm_label} (interfaces, gateways, DNS, hostname, admin password, SSH keys, PF, ZFS/UFS disk resize) via native /usr/local/etc/rc.d/pfcontext.sh, devd, and cron without modifying /etc/rc.initial.",
  "maintainer": "pfcontext@local",
  "www": "https://github.com/OpenNebula/addon-context-pfsense",
  "prefix": "/usr/local",
  "abi": "${_bpm_abi}",
  "licenselogic": "single",
  "licenses": ["APACHE20"],
  "categories": ["sysutils"],
  "deps": {
    "xmlstarlet": {
      "origin": "textproc/xmlstarlet",
      "version": "${_bpm_xver}"
    }
  }
}
EOF

    for _bpm_hook in pkg-pre-install pkg-post-install pkg-pre-deinstall pkg-post-deinstall; do
        _bpm_hs="${_bpm_src}/pkg/${_bpm_hook}"
        _bpm_hd="${_bpm_meta}/${_bpm_hook}"
        [ -f "$_bpm_hs" ] && [ ! -L "$_bpm_hs" ] || _bp_die "Missing lifecycle script: $_bpm_hs"
        sh -n "$_bpm_hs" || _bp_die "Syntax check failed (sh -n): pkg/${_bpm_hook}"
        install -m 0755 "$_bpm_hs" "$_bpm_hd"
    done
}

# Verify built .pkg archive metadata, dependencies, and exact 22 packaged files via pkg info -F.
# Args: $1 - pkg binary, $2 - .pkg path, $3 - expected version, $4 - expected ABI.
# Returns: 0 or exits 1.
_bp_verify_pkg() {
    _bvp_bin="$1"
    _bvp_pkg="$2"
    _bvp_ver="$3"
    _bvp_abi="$4"

    [ -s "$_bvp_pkg" ] || _bp_die "Built package missing or empty: $_bvp_pkg"

    _bvp_ver_re=$(printf '%s' "$_bvp_ver" | sed 's/\./\\./g')
    _bvp_abi_re=$(printf '%s' "$_bvp_abi" | sed 's/\./\\./g')
    _bvp_info=$("$_bvp_bin" info -F "$_bvp_pkg" 2>/dev/null) || _bp_die "pkg info -F failed on $_bvp_pkg"
    printf '%s\n' "$_bvp_info" | grep -qE "^Name[[:space:]]*:[[:space:]]*pfcontext$" || _bp_die "Manifest Name mismatch"
    printf '%s\n' "$_bvp_info" | grep -qE "^Version[[:space:]]*:[[:space:]]*${_bvp_ver_re}$" || _bp_die "Manifest Version mismatch"
    printf '%s\n' "$_bvp_info" | grep -qE "^Architecture[[:space:]]*:[[:space:]]*${_bvp_abi_re}$" || _bp_die "Manifest ABI mismatch"

    _bvp_deps=$("$_bvp_bin" info -d -F "$_bvp_pkg" 2>/dev/null) || _bp_die "pkg info -d -F failed on $_bvp_pkg"
    printf '%s\n' "$_bvp_deps" | grep -q 'xmlstarlet' || _bp_die "Missing required dependency xmlstarlet in package"

    _bvp_files=$("$_bvp_bin" info -l -F "$_bvp_pkg" 2>/dev/null | sed -n 's/^[[:space:]]*\(\/.*\)$/\1/p')
    _bvp_cnt=$(printf '%s\n' "$_bvp_files" | grep -c '^/' || true)
    [ "$_bvp_cnt" -eq 22 ] || _bp_die "Expected 22 packaged files, got $_bvp_cnt"
    if printf '%s\n' "$_bvp_files" | grep -qE '^/etc/rc\.initial$'; then
        _bp_die "Forbidden /etc/rc.initial found inside package"
    fi
    printf '%s\n' "$_bvp_files" | grep -qx '/usr/local/etc/rc.d/pfcontext.sh' || _bp_die "Missing /usr/local/etc/rc.d/pfcontext.sh in package"
    printf '%s\n' "$_bvp_files" | grep -qx '/usr/local/etc/newsyslog.conf.d/pfcontext.conf' || _bp_die "Missing /usr/local/etc/newsyslog.conf.d/pfcontext.conf in package"
    printf '%s\n' "$_bvp_files" | grep -qx '/usr/local/sbin/pfcontext-golden-image' || _bp_die "Missing /usr/local/sbin/pfcontext-golden-image in package"
}

# Build, verify, checksum, and optionally index one target ABI package into $1.
# Stages .pkg and repo/ inside $STAGE_WORK and publishes into $1 only after full verification
# (including packagesite.yaml name/version/abi/pkgsize check) so a failed build never wipes an existing repo (D-22).
# Args: $1 - target outdir, $2 - ABI, $3 - OSVERSION, $4 - target label, $5 - relative path prefix for SHA256SUMS.
# Side effects: sets _bp_last_sha256 and _bp_last_pkg_rel. Returns: 0 or exits 1.
_bp_build_target() {
    _bbt_out="$1"
    _bbt_abi="$2"
    _bbt_osv="$3"
    _bbt_label="$4"
    _bbt_relpfx="$5"

    printf '%s\n' "$_bbt_abi" | grep -Eq '^[A-Za-z0-9._:*-]+$' || _bp_die "Invalid ABI: $_bbt_abi"
    printf '%s\n' "$_bbt_osv" | grep -Eq '^[0-9]+$' || _bp_die "Invalid OSVERSION: $_bbt_osv"

    _bbt_meta="$STAGE_WORK/meta_${_bbt_osv}"
    _bbt_stage_out="$STAGE_WORK/out_${_bbt_osv}"
    mkdir -p "$_bbt_meta" "$_bbt_stage_out" "$_bbt_out"
    _bbt_out=$(CDPATH='' cd -- "$_bbt_out" && pwd)

    _bp_prepare_metadata "$SRC_DIR" "$_bbt_meta" "$VERSION" "$_bbt_abi" "$XMLSTARLET_VERSION" "$_bbt_label"

    _bbt_stage_pkg="${_bbt_stage_out}/pfcontext-${VERSION}.pkg"
    "$PKG_BIN" -o "ABI=${_bbt_abi}" -o "OSVERSION=${_bbt_osv}" \
        create -m "$_bbt_meta" -p "$PLIST_FILE" -r "$STAGE_ROOT" -o "$_bbt_stage_out" >/dev/null

    _bp_verify_pkg "$PKG_BIN" "$_bbt_stage_pkg" "$VERSION" "$_bbt_abi"

    _bbt_sha=$(_bp_sha256_file "$_bbt_stage_pkg") || _bp_die "Unable to compute SHA256 checksum for $_bbt_stage_pkg"
    printf '%s  %s\n' "$_bbt_sha" "pfcontext-${VERSION}.pkg" > "${_bbt_stage_pkg}.sha256"

    _bbt_stage_repo=""
    if [ "$BUILD_REPO" = "1" ]; then
        _bbt_stage_repo="$STAGE_WORK/repo_${_bbt_osv}"
        mkdir -p "$_bbt_stage_repo"
        if [ "$REPO_KEEP_OLD" = "1" ] && [ -d "${_bbt_out}/repo" ]; then
            for _old_p in "${_bbt_out}/repo"/pfcontext-*.pkg; do
                [ -f "$_old_p" ] || continue
                cp "$_old_p" "$_bbt_stage_repo/"
            done
        fi
        cp "$_bbt_stage_pkg" "$_bbt_stage_repo/"
        "$PKG_BIN" -o "ABI=${_bbt_abi}" -o "OSVERSION=${_bbt_osv}" repo "$_bbt_stage_repo" >/dev/null
        for _req_cat in meta.conf data.pkg packagesite.pkg; do
            [ -s "${_bbt_stage_repo}/${_req_cat}" ] || _bp_die "pkg repo failed to produce ${_bbt_stage_repo}/${_req_cat}"
        done
        if command -v bsdtar >/dev/null 2>&1; then
            _bbt_ps_yaml=$(bsdtar -xOf "${_bbt_stage_repo}/packagesite.pkg" packagesite.yaml 2>/dev/null || true)
            _bbt_ps_sz=$(wc -c < "$_bbt_stage_pkg" | tr -d '[:space:]')
            printf '%s\n' "$_bbt_ps_yaml" | grep -q "\"name\":\"pfcontext\"" \
                && printf '%s\n' "$_bbt_ps_yaml" | grep -q "\"version\":\"${VERSION}\"" \
                && printf '%s\n' "$_bbt_ps_yaml" | grep -q "\"abi\":\"${_bbt_abi}\"" \
                && printf '%s\n' "$_bbt_ps_yaml" | grep -q "\"pkgsize\":${_bbt_ps_sz}" \
                || _bp_die "packagesite.yaml metadata verification failed for pfcontext-${VERSION}.pkg (${_bbt_abi})"
        fi
        cat > "${_bbt_stage_repo}/pfcontext-local.conf" <<'EOF'
pfcontext-local: {
  url: "file:///root/pfcontext-repo",
  enabled: yes,
  mirror_type: "none"
}
EOF
    fi

    # Atomic publish into target output directory only after all verifications succeed.
    _bbt_pkg="${_bbt_out}/pfcontext-${VERSION}.pkg"
    cp "$_bbt_stage_pkg" "${_bbt_pkg}.tmp.$$" && mv -f "${_bbt_pkg}.tmp.$$" "$_bbt_pkg"
    cp "${_bbt_stage_pkg}.sha256" "${_bbt_pkg}.sha256.tmp.$$" && mv -f "${_bbt_pkg}.sha256.tmp.$$" "${_bbt_pkg}.sha256"

    if [ "$BUILD_REPO" = "1" ]; then
        _bbt_repo="${_bbt_out}/repo"
        _bbt_repo_new="${_bbt_out}/.repo.new.$$"
        _bbt_repo_old="${_bbt_out}/.repo.old.$$"
        rm -rf "$_bbt_repo_new" "$_bbt_repo_old" 2>/dev/null || true
        cp -R "$_bbt_stage_repo" "$_bbt_repo_new"
        if [ -d "$_bbt_repo" ]; then
            mv "$_bbt_repo" "$_bbt_repo_old"
        fi
        if mv "$_bbt_repo_new" "$_bbt_repo"; then
            rm -rf "$_bbt_repo_old" 2>/dev/null || true
        else
            [ -d "$_bbt_repo_old" ] && mv "$_bbt_repo_old" "$_bbt_repo" 2>/dev/null || true
            rm -rf "$_bbt_repo_new" 2>/dev/null || true
            _bp_die "Failed publishing verified repo to ${_bbt_repo}"
        fi
    fi

    _bp_last_sha256="$_bbt_sha"
    _bp_last_pkg_rel="${_bbt_relpfx}pfcontext-${VERSION}.pkg"
    echo "Built package (${_bbt_label}, ${_bbt_abi}): $_bbt_pkg"
    echo "SHA256: $_bbt_sha"
    if [ "$BUILD_REPO" = "1" ]; then
        echo "Built pkg repo: ${_bbt_out}/repo"
    fi
}

PKG_BIN=$(_bp_find_pkg) || _bp_die "Compatible FreeBSD pkg binary (supporting create and repo) not found. Set PFCTX_PKG_BIN or install FreeBSD pkg; refusing to imitate package build."
VERSION=$(_bp_read_version "$SRC_DIR/etc/context.d/VERSION") || _bp_die "Invalid or unreadable VERSION in $SRC_DIR/etc/context.d/VERSION"
printf '%s\n' "$XMLSTARLET_VERSION" | grep -Eq '^[A-Za-z0-9._,+:-]+$' || _bp_die "Invalid PFCTX_XMLSTARLET_VERSION: $XMLSTARLET_VERSION"

trap '_bp_cleanup' EXIT INT TERM
STAGE_WORK=$(umask 077 && mktemp -d "${TMPDIR:-/tmp}/pfctx_pkgbuild.XXXXXX")
STAGE_ROOT="$STAGE_WORK/root"
PLIST_FILE="$STAGE_WORK/plist"
mkdir -p "$STAGE_ROOT"

_bp_stage_tree "$SRC_DIR" "$STAGE_ROOT" "$PLIST_FILE"

mkdir -p "$OUT_DIR"
OUT_DIR=$(CDPATH='' cd -- "$OUT_DIR" && pwd)

CE28_OSVERSION="${PFCTX_CE28_OSVERSION:-1500029}"
CE29_OSVERSION="${PFCTX_CE29_OSVERSION:-1600018}"

case "$TARGET" in
    all)
        _sums_stage="${STAGE_WORK}/SHA256SUMS"
        : > "$_sums_stage"
        _bp_build_target "${OUT_DIR}/pfsense-2.8-freebsd15" "FreeBSD:15:amd64" "$CE28_OSVERSION" "pfSense CE 2.8.x / FreeBSD 15" "pfsense-2.8-freebsd15/"
        printf '%s  %s\n' "$_bp_last_sha256" "$_bp_last_pkg_rel" >> "$_sums_stage"

        _bp_build_target "${OUT_DIR}/pfsense-2.9-freebsd16" "FreeBSD:16:amd64" "$CE29_OSVERSION" "pfSense CE 2.9.x / FreeBSD 16" "pfsense-2.9-freebsd16/"
        printf '%s  %s\n' "$_bp_last_sha256" "$_bp_last_pkg_rel" >> "$_sums_stage"

        cp "$_sums_stage" "${OUT_DIR}/.SHA256SUMS.tmp.$$" && mv -f "${OUT_DIR}/.SHA256SUMS.tmp.$$" "${OUT_DIR}/SHA256SUMS"
        # Clean any stale flat root artifacts only after both target builds succeed.
        rm -f "$OUT_DIR"/pfcontext-*.pkg "$OUT_DIR"/pfcontext-*.pkg.sha256 2>/dev/null || true
        rm -rf "$OUT_DIR/repo" 2>/dev/null || true
        ;;
    ce28)
        _bp_build_target "${OUT_DIR}/pfsense-2.8-freebsd15" "FreeBSD:15:amd64" "$CE28_OSVERSION" "pfSense CE 2.8.x / FreeBSD 15" "pfsense-2.8-freebsd15/"
        ;;
    ce29)
        _bp_build_target "${OUT_DIR}/pfsense-2.9-freebsd16" "FreeBSD:16:amd64" "$CE29_OSVERSION" "pfSense CE 2.9.x / FreeBSD 16" "pfsense-2.9-freebsd16/"
        ;;
    custom)
        _bp_build_target "${OUT_DIR}" "$PKG_ABI" "$PKG_OSVERSION" "pfSense (${PKG_ABI})" ""
        ;;
esac

exit 0
