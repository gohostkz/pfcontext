# shellcheck shell=sh disable=SC2034,SC2154
# =============================================================================
# Module: addsshkey.sh
# Purpose: Idempotently add every key in SSH_PUBLIC_KEY (one per line) to pfSense admin <authorizedkeys>
#   in config.xml and to AUTHORIZED_KEYS_FILE (/root/.ssh/authorized_keys),
#   preserving existing keys, permissions, and security options.
# Inputs:
#   SSH_PUBLIC_KEY, xml_file, LOG, PASSWORD_SYNC_FAILED, XML_SYNC_FAILED,
#   CONTEXT_ERROR, AUTHORIZED_KEYS_FILE (default /root/.ssh/authorized_keys),
#   PFCTX_FORCE_CHOWN.
# Outputs / Exit codes:
#   Sourced module; sets XML_SYNC_FAILED=YES and CONTEXT_ERROR=YES on failure.
# Dependencies:
#   etc/context.d/modules/lock.sh (pfctx_log, pfctx_file_hash, pfctx_file_ug, pfctx_pid_fingerprint),
#   sync-conf.sh helpers (_cfg_commit_file, _sync_resolve_target),
#   xml (xmlstarlet), php (strict base64 + SSH option parser),
#   base64, mktemp, cp, mv, chmod, chown, tail.
# Modified system files:
#   /cf/conf/config.xml (via _cfg_commit_file under /tmp/config.lock),
#   $AUTHORIZED_KEYS_FILE (via atomic temp-file replacement).
# Side effects:
#   The two stores are NOT updated transactionally; failure on the second step
#   after committing config.xml logs XML_UPDATED_AUTHORIZED_KEYS_FAILED.
#   authorized_keys is replaced only if unchanged since this module read it
#   (compare-and-swap); a concurrent pfSense user save wins (TRANSIENT retry).
# FreeBSD / pfSense specifics:
#   pfSense local_user_set() overwrites /root/.ssh/authorized_keys from
#   <authorizedkeys> in config.xml, so config.xml must never remain empty when
#   authorized_keys already holds the key; refuses duplicate <authorizedkeys>
#   tags or conflicting OpenSSH key security options.
# =============================================================================
if ! command -v pfctx_log >/dev/null 2>&1 || ! command -v pfctx_file_hash >/dev/null 2>&1 || ! command -v pfctx_file_ug >/dev/null 2>&1; then
    for _as_lcand in "${PFCTX_MODULES_DIR:-}/lock.sh" \
        "$(dirname -- "${ADDSSHKEY:-/etc/context.d/modules/addsshkey.sh}")/lock.sh" \
        "/etc/context.d/modules/lock.sh" \
        "./etc/context.d/modules/lock.sh"; do
        if [ -r "$_as_lcand" ]; then
            # shellcheck source=/dev/null
            . "$_as_lcand"
            break
        fi
    done
    if ! command -v pfctx_log >/dev/null 2>&1 || ! command -v pfctx_file_hash >/dev/null 2>&1 || ! command -v pfctx_file_ug >/dev/null 2>&1; then
        printf 'pfcontext: ERROR: unable to load modules/lock.sh for pfctx_log/pfctx_file_hash/pfctx_file_ug\n' >&2
        # shellcheck disable=SC2317 # Return when sourced, otherwise exit on a missing lock helper.
        return 1 2>/dev/null || exit 1
    fi
fi

if [ "${PASSWORD_SYNC_FAILED:-NO}" = "YES" ] || [ "${XML_SYNC_FAILED:-NO}" = "YES" ] || [ "${CONTEXT_ERROR:-NO}" = "YES" ]; then
    pfctx_log "ERROR" "addsshkey.sh" "SKIPPED" 1 "ERROR: skipping SSH key update due to previous errors (PASSWORD_SYNC_FAILED=${PASSWORD_SYNC_FAILED:-NO}, XML_SYNC_FAILED=${XML_SYNC_FAILED:-NO}, CONTEXT_ERROR=${CONTEXT_ERROR:-NO})"
elif [ -n "${SSH_PUBLIC_KEY:-}" ]; then
    AUTHORIZED_KEYS_FILE="${AUTHORIZED_KEYS_FILE:-/root/.ssh/authorized_keys}"
    _ssh_dir=$(dirname -- "$AUTHORIZED_KEYS_FILE")

    # Strictly decode base64 payload (preferring PHP base64_decode(..., true) to reject garbage).
    # Args: $1 - base64 string. Output: decoded text on stdout. Returns: 0 on valid base64, 1 otherwise.
    _ssh_b64_decode() {
        if command -v php >/dev/null 2>&1; then
            # Only the marked payload is data; PHP diagnostics before it are dropped.
            # shellcheck disable=SC2016 # PHP expands its own variables.
            _sbd_out=$(printf '%s' "$1" | php -d display_errors=0 -d display_startup_errors=0 -r '
                $raw = preg_replace("/\s+/", "", stream_get_contents(STDIN));
                if ($raw === "") { exit(0); }
                $dec = base64_decode($raw, true);
                if ($dec === false) { exit(1); }
                echo "PFCTX_B64:", $dec;
            ') || return 1
            case "$_sbd_out" in
                *PFCTX_B64:*) printf '%s' "${_sbd_out#*PFCTX_B64:}" ;;
            esac
        elif printf '%s' "$1" | base64 -d >/dev/null 2>&1; then
            printf '%s' "$1" | base64 -d
        elif printf '%s' "$1" | base64 -D >/dev/null 2>&1; then
            printf '%s' "$1" | base64 -D
        else
            return 1
        fi
    }

    # Inspect every requested SSH key against existing authorized_keys lines, separating options,
    # keytype+blob, and comment (ND-02: SSH_PUBLIC_KEY may hold one key per line).
    # Args: $1 - requested key line(s), LF or CRLF separated; blank and # lines are ignored,
    #       $2 - existing multiline key text.
    # Output: with status 1, the requested lines that are absent from $2, one per line,
    #         each identity (keytype+blob) at most once. No output otherwise.
    # Returns: 0 = ALL PRESENT (same options + same keytype+blob, regardless of comment),
    #          1 = SOME ABSENT (safe to append the printed lines),
    #          2 = CONFLICT (same keytype+blob with different security options, either in $2 or
    #              between requested lines; refuse auto-merge),
    #          3 = INVALID (no key line, or any requested line is not a valid OpenSSH public key).
    #          2 and 3 refuse the whole request: no partial update.
    #          Any other status means the inspection itself failed and must never count as success.
    _ssh_inspect_keys() {
        _sik_target="$1"
        _sik_existing="$2"
        if command -v php >/dev/null 2>&1; then
            # NUL separates the two inputs (a shell variable cannot contain it); only
            # marked output lines are keys, so PHP diagnostics are never appended.
            _sik_rc=0
            # shellcheck disable=SC2016 # PHP expands its own variables.
            _sik_out=$(printf '%s\000%s' "$_sik_target" "$_sik_existing" | php -d display_errors=0 -d display_startup_errors=0 -r '
                $in = stream_get_contents(STDIN);
                $parts = explode("\0", $in, 2);
                $target = $parts[0];
                $existing = isset($parts[1]) ? $parts[1] : "";

                function parse_ssh_line($line) {
                    $line = trim($line);
                    if ($line === "" || $line[0] === "#") { return null; }
                    $tokens = [];
                    $len = strlen($line);
                    $cur = "";
                    $in_q = false;
                    $esc = false;
                    for ($i = 0; $i < $len; $i++) {
                        $ch = $line[$i];
                        if ($esc) { $cur .= $ch; $esc = false; continue; }
                        if ($ch === "\\" && $in_q) { $cur .= $ch; $esc = true; continue; }
                        if ($ch === "\"") { $in_q = !$in_q; $cur .= $ch; continue; }
                        if (!$in_q && ($ch === " " || $ch === "\t")) {
                            if ($cur !== "") { $tokens[] = ["val" => $cur, "quoted" => false]; $cur = ""; }
                            continue;
                        }
                        $cur .= $ch;
                    }
                    if ($in_q) { return false; }
                    if ($cur !== "") { $tokens[] = ["val" => $cur, "quoted" => false]; }
                    $ktypes = [
                        "ssh-rsa", "ssh-dss", "ssh-ed25519",
                        "ecdsa-sha2-nistp256", "ecdsa-sha2-nistp384", "ecdsa-sha2-nistp521",
                        "sk-ssh-ed25519@openssh.com", "sk-ecdsa-sha2-nistp256@openssh.com",
                        "ssh-ed25519-cert-v01@openssh.com", "ssh-rsa-cert-v01@openssh.com",
                        "ecdsa-sha2-nistp256-cert-v01@openssh.com", "ecdsa-sha2-nistp384-cert-v01@openssh.com",
                        "ecdsa-sha2-nistp521-cert-v01@openssh.com", "sk-ssh-ed25519-cert-v01@openssh.com",
                        "sk-ecdsa-sha2-nistp256-cert-v01@openssh.com"
                    ];
                    for ($i = 0; $i + 1 < count($tokens); $i++) {
                        $t = $tokens[$i]["val"];
                        if (in_array($t, $ktypes, true) || preg_match("/^(ssh-|ecdsa-sha2-|sk-)/", $t)) {
                            $blob = $tokens[$i + 1]["val"];
                            if (preg_match("/^[A-Za-z0-9+\/=]+$/", $blob)) {
                                $opts = ($i > 0) ? implode(" ", array_map(function($x){ return $x["val"]; }, array_slice($tokens, 0, $i))) : "";
                                return ["opts" => $opts, "id" => $t . " " . $blob];
                            }
                        }
                    }
                    return false;
                }

                $wanted = [];
                foreach (preg_split("/\r\n|\r|\n/", $target) as $ln) {
                    $ln = trim($ln);
                    if ($ln === "" || $ln[0] === "#") { continue; }
                    $p = parse_ssh_line($ln);
                    if (!is_array($p)) { exit(3); }
                    if (isset($wanted[$p["id"]])) {
                        if ($wanted[$p["id"]]["opts"] !== $p["opts"]) { exit(2); }
                        continue;
                    }
                    $wanted[$p["id"]] = ["opts" => $p["opts"], "line" => $ln];
                }
                if (!$wanted) { exit(3); }
                $present = [];
                foreach (preg_split("/\r\n|\r|\n/", $existing) as $ln) {
                    $p = parse_ssh_line($ln);
                    if (!is_array($p) || !isset($wanted[$p["id"]])) { continue; }
                    if ($p["opts"] !== $wanted[$p["id"]]["opts"]) { exit(2); }
                    $present[$p["id"]] = true;
                }
                $missing = array_diff_key($wanted, $present);
                foreach ($missing as $w) { echo "\nPFCTX_KEY:", $w["line"], "\n"; }
                exit($missing ? 1 : 0);
            ') || _sik_rc=$?
            if [ "$_sik_rc" -eq 1 ]; then
                _sik_missing=$(printf '%s\n' "$_sik_out" | LC_ALL=C sed -n 's/^PFCTX_KEY://p')
                [ -n "$_sik_missing" ] || return 4
                printf '%s\n' "$_sik_missing"
            fi
            return "$_sik_rc"
        fi
        # Without PHP: exact whole-line comparison, still one key per line.
        printf '%s\n' "$_sik_target" | tr -d '\r' | awk 'NF && $1 !~ /^#/ {n=1} END {exit !n}' || return 3
        _sik_missing=$(printf '%s\n' "$_sik_target" | tr -d '\r' | awk 'NF && $1 !~ /^#/ && !seen[$0]++' \
            | while IFS= read -r _sik_line; do
                printf '%s\n' "$_sik_existing" | tr -d '\r' | grep -Fxq -- "$_sik_line" || printf '%s\n' "$_sik_line"
            done)
        [ -n "$_sik_missing" ] || return 0
        printf '%s\n' "$_sik_missing"
        return 1
    }

    # Atomically append SSH_PUBLIC_KEY to AUTHORIZED_KEYS_FILE via a temp file in the same directory.
    # Args: none. Returns: 0 on success, 1 on failure (original file untouched).
    _ssh_append_auth_file_locked() {
        mkdir -p "$_ssh_dir" >/dev/null 2>&1 || return 1
        chmod 700 "$_ssh_dir" >/dev/null 2>&1 || return 1
        _ssh_ak_tmp=""
        _ssh_ak_tmp=$(umask 077 && mktemp "${_ssh_dir}/.authorized_keys.tmp.${$}.XXXXXX" 2>/dev/null) || return 1
        _ssh_ak_ok=1
        if [ -f "$AUTHORIZED_KEYS_FILE" ] && [ -s "$AUTHORIZED_KEYS_FILE" ]; then
            if ! cp "$AUTHORIZED_KEYS_FILE" "$_ssh_ak_tmp" >/dev/null 2>&1; then
                _ssh_ak_ok=0
            elif [ -n "$(tail -c 1 "$AUTHORIZED_KEYS_FILE" 2>/dev/null | tr -d '\n')" ]; then
                printf '\n' >> "$_ssh_ak_tmp" 2>/dev/null || _ssh_ak_ok=0
            fi
        fi
        # Append only the keys this snapshot lacks; existing lines are never rewritten.
        if [ "$_ssh_ak_ok" -eq 1 ]; then
            _ssh_ak_rc=0
            _ssh_ak_add=$(_ssh_inspect_keys "$SSH_PUBLIC_KEY" "$(cat "$_ssh_ak_tmp" 2>/dev/null)") || _ssh_ak_rc=$?
            case "$_ssh_ak_rc" in
                0) ;;
                1) printf '%s\n' "$_ssh_ak_add" >> "$_ssh_ak_tmp" 2>/dev/null || _ssh_ak_ok=0 ;;
                *) _ssh_ak_ok=0 ;;
            esac
        fi
        if [ "$_ssh_ak_ok" -eq 1 ] && [ -f "$AUTHORIZED_KEYS_FILE" ]; then
            _ssh_ug=""
            _ssh_dst_ug=""
            if _ssh_ug=$(pfctx_file_ug "$AUTHORIZED_KEYS_FILE") && _ssh_dst_ug=$(pfctx_file_ug "$_ssh_ak_tmp"); then
                if [ "$_ssh_ug" != "$_ssh_dst_ug" ] || [ "${PFCTX_FORCE_CHOWN:-0}" = "1" ]; then
                    chown "$_ssh_ug" "$_ssh_ak_tmp" >/dev/null 2>&1 || _ssh_ak_ok=0
                fi
            fi
        fi
        # Compare-and-swap: rename only over the exact file state observed at
        # module start (see _ssh_append_auth_file); recheck right before mv.
        if [ "$_ssh_ak_ok" -eq 1 ] \
            && chmod 600 "$_ssh_ak_tmp" >/dev/null 2>&1 \
            && _ssh_auth_file_unchanged \
            && mv -f "$_ssh_ak_tmp" "$AUTHORIZED_KEYS_FILE" >/dev/null 2>&1; then
            return 0
        fi
        rm -f "$_ssh_ak_tmp" 2>/dev/null || true
        return 1
    }

    # Return 0 if AUTHORIZED_KEYS_FILE still has the identity (inode, mtime,
    # size, content via pfctx_pid_fingerprint) observed at module start.
    # pfSense WebGUI local_user_set() rewrites authorized_keys BEFORE
    # write_config() and outside config.lock (system_usermanager.php), so
    # config.lock alone cannot serialize the file; any change since our read
    # means a concurrent save that must win. Sets TRANSIENT on mismatch.
    _ssh_auth_file_unchanged() {
        [ "$(pfctx_pid_fingerprint "$AUTHORIZED_KEYS_FILE")" = "${_ssh_auth_fp:-}" ] && return 0
        command -v pfctx_set_error_class >/dev/null 2>&1 && pfctx_set_error_class "TRANSIENT" "ssh_authorized_keys_changed"
        pfctx_log "WARN" "addsshkey.sh" "SKIPPED" 1 "$AUTHORIZED_KEYS_FILE changed concurrently (pfSense user save); not overwriting it, SSH apply will be retried"
        return 1
    }

    # A WebGUI save can remove the key after the XML commit. Verify it again
    # under config.lock and retain that lock until the file replacement ends.
    _ssh_append_auth_file() {
        _cfl_acquire || return 1
        _ssh_append_rc=1
        if { [ -z "${_ctx_ssh_ready_hash:-}" ] || [ "$(pfctx_file_hash "$xml_file")" = "$_ctx_ssh_ready_hash" ]; } \
            && _ssh_inspect_xml_file "$xml_file" && [ "$_ssh_xml_status" -eq 0 ] \
            && _ssh_auth_file_unchanged; then
            _ssh_append_rc=0
            _ssh_append_auth_file_locked || _ssh_append_rc=$?
        fi
        _cfl_release
        return "$_ssh_append_rc"
    }

    # Record SSH key sync error flags and write error message to $LOG.
    # Args: $1 - error message. Returns: 0.
    _ssh_fail() {
        XML_SYNC_FAILED="YES"
        CONTEXT_ERROR="YES"
        export XML_SYNC_FAILED CONTEXT_ERROR
        pfctx_log "ERROR" "addsshkey.sh" "ERROR" 1 "ERROR: $1"
    }

    # Count XML nodes using shared pfctx_xml_count when available, falling back to xml sel.
    # Args: $1 - XPath expression, $2 - XML file path. Output: node count on stdout. Returns: 0 on success, 1 on error.
    _ssh_xml_count() {
        if command -v pfctx_xml_count >/dev/null 2>&1; then
            pfctx_xml_count "$1" "$2"
            return $?
        fi
        _sxc_cnt=$(xml sel -t -v "count($1)" "$2" 2>/dev/null) || return 1
        case "$_sxc_cnt" in
            ''|*[!0-9]*) return 1 ;;
        esac
        printf '%s' "$_sxc_cnt"
    }

    # Inspect admin <authorizedkeys> in XML file $1 against $SSH_PUBLIC_KEY without modifying disk.
    # Sets _ssh_ak_cnt, _ssh_existing_keys, _ssh_xml_missing (requested keys absent from XML), and
    # _ssh_xml_status (0=all present, 1=some absent, 2=conflict, 3=invalid).
    # Args: $1 - XML file path. Returns: 0 if valid to proceed, 1 on XML/decode/conflict/invalid error.
    _ssh_inspect_xml_file() {
        _six_file="$1"
        _ssh_adm_cnt=$(_ssh_xml_count "//user[name='admin']" "$_six_file" || echo "")
        _ssh_ak_cnt=$(_ssh_xml_count "//user[name='admin']/authorizedkeys" "$_six_file" || echo "")
        case "$_ssh_adm_cnt:$_ssh_ak_cnt" in
            1:0|1:1)
                _ssh_existing_b64=""
                _ssh_existing_keys=""
                if [ "$_ssh_ak_cnt" -eq 1 ]; then
                    if ! _ssh_existing_b64=$(xml sel -t -m "//user[name='admin']" -v "authorizedkeys" "$_six_file" 2>/dev/null); then
                        _ssh_fail "SSH key update refused: existing <authorizedkeys> in $xml_file could not be read safely"
                        return 1
                    elif [ -n "$_ssh_existing_b64" ]; then
                        if ! _ssh_existing_keys=$(_ssh_b64_decode "$_ssh_existing_b64" 2>/dev/null) || [ -z "$_ssh_existing_keys" ]; then
                            _ssh_fail "SSH key update refused: existing <authorizedkeys> in $xml_file could not be decoded safely"
                            return 1
                        fi
                    fi
                fi
                _ssh_xml_status=0
                _ssh_xml_missing=$(_ssh_inspect_keys "$SSH_PUBLIC_KEY" "$_ssh_existing_keys") || _ssh_xml_status=$?
                if [ "$_ssh_xml_status" -eq 2 ]; then
                    command -v pfctx_set_error_class >/dev/null 2>&1 && pfctx_set_error_class "PERMANENT" "ssh_key_conflict"
                    _ssh_fail "SSH key update refused: conflicting security options for the same SSH key (SSH_PUBLIC_KEY or $xml_file <authorizedkeys>)"
                    return 1
                elif [ "$_ssh_xml_status" -eq 3 ]; then
                    command -v pfctx_set_error_class >/dev/null 2>&1 && pfctx_set_error_class "PERMANENT" "ssh_key_invalid"
                    _ssh_fail "SSH key update refused: invalid SSH_PUBLIC_KEY format"
                    return 1
                elif [ "$_ssh_xml_status" -ne 0 ] && [ "$_ssh_xml_status" -ne 1 ]; then
                    command -v pfctx_set_error_class >/dev/null 2>&1 && pfctx_set_error_class "TRANSIENT" "ssh_key_inspect_failed"
                    _ssh_fail "SSH key update refused: key inspection failed (rc=$_ssh_xml_status)"
                    return 1
                fi
                return 0
                ;;
            1:[0-9]*)
                command -v pfctx_set_error_class >/dev/null 2>&1 && pfctx_set_error_class "PERMANENT" "ssh_key_conflict"
                _ssh_fail "SSH key update refused: duplicate <authorizedkeys> elements ($_ssh_ak_cnt) for admin in $xml_file"
                return 1
                ;;
            *)
                command -v pfctx_set_error_class >/dev/null 2>&1 && pfctx_set_error_class "PERMANENT" "ssh_key_conflict"
                _ssh_fail "SSH key update refused: admin user missing or ambiguous in $xml_file (admin_count=${_ssh_adm_cnt:-err})"
                return 1
                ;;
        esac
    }

    _ssh_auth_status=1
    # Identity of the file state the key inspection below is based on; taken
    # before the read so a write in between is detected later as a change.
    _ssh_auth_fp=$(pfctx_pid_fingerprint "$AUTHORIZED_KEYS_FILE")
    if [ -L "$_ssh_dir" ] || [ -L "$AUTHORIZED_KEYS_FILE" ] || [ -d "$AUTHORIZED_KEYS_FILE" ]; then
        command -v pfctx_set_error_class >/dev/null 2>&1 && pfctx_set_error_class "PERMANENT" "ssh_key_unsafe_path"
        _ssh_fail "SSH key update refused: symlink or directory at $AUTHORIZED_KEYS_FILE or $_ssh_dir"
    elif [ -f "$AUTHORIZED_KEYS_FILE" ] && [ -s "$AUTHORIZED_KEYS_FILE" ]; then
        _ssh_auth_content=$(cat "$AUTHORIZED_KEYS_FILE" 2>/dev/null || echo "")
        _ssh_auth_status=0
        _ssh_inspect_keys "$SSH_PUBLIC_KEY" "$_ssh_auth_content" >/dev/null || _ssh_auth_status=$?
    else
        _ssh_auth_status=0
        _ssh_inspect_keys "$SSH_PUBLIC_KEY" "" >/dev/null || _ssh_auth_status=$?
    fi

    if [ "${CONTEXT_ERROR:-NO}" = "YES" ]; then
        :
    elif [ "$_ssh_auth_status" -eq 3 ]; then
        command -v pfctx_set_error_class >/dev/null 2>&1 && pfctx_set_error_class "PERMANENT" "ssh_key_invalid"
        _ssh_fail "SSH key update refused: SSH_PUBLIC_KEY is not a valid OpenSSH public key line"
    elif [ "$_ssh_auth_status" -eq 2 ]; then
        command -v pfctx_set_error_class >/dev/null 2>&1 && pfctx_set_error_class "PERMANENT" "ssh_key_conflict"
        _ssh_fail "SSH key update refused: conflicting security options for the same SSH key (SSH_PUBLIC_KEY or $AUTHORIZED_KEYS_FILE)"
    elif [ "$_ssh_auth_status" -ne 0 ] && [ "$_ssh_auth_status" -ne 1 ]; then
        command -v pfctx_set_error_class >/dev/null 2>&1 && pfctx_set_error_class "TRANSIENT" "ssh_key_inspect_failed"
        _ssh_fail "SSH key update refused: key inspection failed (rc=$_ssh_auth_status)"
    elif ! command -v _cfg_commit_file >/dev/null 2>&1; then
        _ssh_fail "SSH key update refused: shared atomic/locked commit helpers (sync-conf.sh) are not loaded"
    elif ! _ssh_target_xml=$(_sync_resolve_target "$xml_file" 2>/dev/null) || [ -z "$_ssh_target_xml" ]; then
        _ssh_fail "SSH key update refused: failed resolving target path of $xml_file"
    else
        _ssh_need_auth_update=0
        [ "$_ssh_auth_status" -eq 1 ] && _ssh_need_auth_update=1

        # Read-only pre-check on $xml_file so an idempotent run never allocates temp files or copies config.xml.
        if _ssh_inspect_xml_file "$xml_file"; then
            if [ "$_ssh_xml_status" -eq 0 ]; then
                if [ "$_ssh_need_auth_update" -eq 1 ]; then
                    if _ssh_append_auth_file; then
                        pfctx_log "INFO" "addsshkey.sh" "CHANGED" 0 "SSH public key updated"
                    else
                        _ssh_fail "failed updating $AUTHORIZED_KEYS_FILE (config.xml already contains the key, existing keys untouched)"
                    fi
                else
                    pfctx_log "INFO" "addsshkey.sh" "UNCHANGED" 0 "SSH public key already present in config.xml and $AUTHORIZED_KEYS_FILE"
                fi
            else
                _ssh_work=""
                _ssh_work=$(mktemp "$(dirname -- "$_ssh_target_xml")/.config.xml.ssh.XXXXXX" 2>/dev/null) || _ssh_work=""
                if [ -z "$_ssh_work" ] || [ ! -f "$_ssh_work" ]; then
                    _ssh_fail "SSH key update refused: failed to create working XML copy"
                else
                    _sync_extra_tmp="$_ssh_work"
                    _ssh_h0=$(pfctx_file_hash "$xml_file" || echo "")
                    _ssh_h1=""
                    _ssh_h2=""
                    if [ -z "$_ssh_h0" ] || ! cp "$xml_file" "$_ssh_work" >/dev/null 2>&1 \
                        || ! _ssh_h1=$(pfctx_file_hash "$xml_file") \
                        || ! _ssh_h2=$(pfctx_file_hash "$_ssh_work") \
                        || [ "$_ssh_h0" != "$_ssh_h1" ] || [ "$_ssh_h0" != "$_ssh_h2" ]; then
                        _ssh_fail "SSH key update refused: failed to take a consistent snapshot of $xml_file"
                    elif _ssh_inspect_xml_file "$_ssh_work"; then
                        _ssh_need_xml_update=0
                        [ "$_ssh_xml_status" -eq 1 ] && _ssh_need_xml_update=1

                        if [ "$_ssh_need_xml_update" -eq 1 ]; then
                            if [ -n "$_ssh_existing_keys" ]; then
                                _ssh_merged_keys=$(printf '%s\n%s' "$_ssh_existing_keys" "$_ssh_xml_missing" | awk 'NF')
                            else
                                _ssh_merged_keys="$_ssh_xml_missing"
                            fi
                            _ssh_enc_raw=""
                            ENC_KEY=""
                            if ! _ssh_enc_raw=$(printf '%s\n' "$_ssh_merged_keys" | base64 2>/dev/null); then
                                _ssh_fail "failed base64-encoding SSH public keys"
                            else
                                ENC_KEY=$(printf '%s' "$_ssh_enc_raw" | tr -d '\r\n')
                                _ssh_xml_ok=0
                                _ssh_ed_rc=0
                                if [ -n "$ENC_KEY" ]; then
                                    if [ "$_ssh_ak_cnt" -eq 1 ]; then
                                        xml ed -L -u "//user[name='admin']/authorizedkeys" -v "$ENC_KEY" "$_ssh_work" >/dev/null 2>&1 && _ssh_xml_ok=1 || _ssh_ed_rc=$?
                                    else
                                        xml ed -L -s "//user[name='admin']" -t elem -n "authorizedkeys" -v "$ENC_KEY" "$_ssh_work" >/dev/null 2>&1 && _ssh_xml_ok=1 || _ssh_ed_rc=$?
                                    fi
                                fi
                                _ssh_commit_rc=1
                                if [ "$_ssh_xml_ok" -eq 1 ]; then
                                    _ssh_commit_rc=0
                                    _cfg_commit_file "$_ssh_work" "$_ssh_h0" || _ssh_commit_rc=$?
                                fi
                                if [ "$_ssh_commit_rc" -ne 0 ]; then
                                    _ssh_fail "failed updating SSH public key in $xml_file (ed_rc=$_ssh_ed_rc, commit_rc=$_ssh_commit_rc); $AUTHORIZED_KEYS_FILE was not modified"
                                else
                                    pfctx_log "INFO" "addsshkey.sh" "CHANGED" 0 "SSH public key updated in config.xml"
                                    if [ "$_ssh_need_auth_update" -eq 1 ]; then
                                        if _ssh_append_auth_file; then
                                            pfctx_log "INFO" "addsshkey.sh" "CHANGED" 0 "SSH public key updated"
                                        else
                                            _ssh_fail "XML_UPDATED_AUTHORIZED_KEYS_FAILED: key stored in config.xml but failed updating $AUTHORIZED_KEYS_FILE (existing keys untouched)"
                                        fi
                                    fi
                                fi
                            fi
                        elif [ "$_ssh_need_auth_update" -eq 1 ]; then
                            if _ssh_append_auth_file; then
                                pfctx_log "INFO" "addsshkey.sh" "CHANGED" 0 "SSH public key updated"
                            else
                                _ssh_fail "failed updating $AUTHORIZED_KEYS_FILE (config.xml already contains the key, existing keys untouched)"
                            fi
                        fi
                    fi
                    rm -f "$_ssh_work" 2>/dev/null || true
                    _sync_extra_tmp=""
                fi
            fi
        fi
    fi
fi
