#!/bin/sh
# Helper for xml mocks that replace one xml sel call with a fixed (truncated) output.
# net-state.sh draws the xml sel delimiters "@PFCTXF<nonce>"/"@PFCTXR<nonce>" on every load, so a
# fixture cannot spell them: it writes {FS} and {RS}, and the mock takes the nonce from the
# delimiters passed with -o in the intercepted call.

# Print MOCK_XML_SEL_TRUNC_OUT with {FS}/{RS} replaced by the delimiters of this call.
# Args: the arguments of the xml call. Output: the fixture on stdout. Returns: 0.
xmlmock_trunc_out() {
    _xm_n=""
    for _xm_a in "$@"; do
        case "$_xm_a" in
            @PFCTXF*|@PFCTXR*) _xm_n="${_xm_a#@PFCTX?}"; _xm_n="${_xm_n%END}"; break ;;
        esac
    done
    _xm_in="${MOCK_XML_SEL_TRUNC_OUT:-}"
    _xm_out=""
    while :; do
        case "$_xm_in" in
            *"{FS}"*|*"{RS}"*) ;;
            *) break ;;
        esac
        _xm_pre="${_xm_in%%\{[FR]S\}*}"
        _xm_tok="${_xm_in#"$_xm_pre"}"
        case "$_xm_tok" in
            "{FS}"*) _xm_out="${_xm_out}${_xm_pre}@PFCTXF${_xm_n}" ;;
            *) _xm_out="${_xm_out}${_xm_pre}@PFCTXR${_xm_n}" ;;
        esac
        _xm_in="${_xm_tok#????}"
    done
    printf '%s' "${_xm_out}${_xm_in}"
}
