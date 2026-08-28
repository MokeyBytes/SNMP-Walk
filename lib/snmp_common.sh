#!/usr/bin/env bash
# snmp_common.sh: shared shell library for every script in this repository.
#
# Source it, don't execute it:
#   . lib/snmp_common.sh
#
# It gives a script six things, all of them demonstrated against the
# offline lab in tests/test_lib_bash.sh, and taught in
# docs/05-walking-with-net-snmp.md:
#
#   1. Credentials read from a file, never the command line
#        snmp_load_credentials FILE   then   snmp_build_args
#   2. Local client capability detection
#        _snmp_client_protocols KIND   (KIND is "auth" or "priv")
#        snmp_require_protocol KIND WANT
#   3. MIB support probing
#        snmp_probe_mib AGENT BASE_OID
#   4. Error translation
#        snmp_translate_error TEXT   then   snmp_explain_error CODE
#   5. A bulk walk, normalised the same way lib/snmpaudit/backends/
#      subprocess_backend.py's SubprocessBackend normalises the same
#      request (decision 71), so a script written once against this rule
#      and a script written once against that one produce identical
#      values from the same agent
#        snmp_walk AGENT BASE_OID
#   6. The repository's one calling-convention check (decision 80, 91)
#        snmp_check_arg_order CREDENTIALS_FILE AGENT PROG
#
# Deliberately does not set shell options (set -e, set -u, ...): a sourced
# library changing its caller's shell options out from under it is a worse
# surprise than a caller having to check a return code. Every function
# below returns a status explicitly instead.
#
# Targets bash 3.2 as well as bash 4+ (indexed arrays only, no
# associative arrays, no ${var,,} case-folding, no negative substring
# offsets), because the macOS system /bin/bash this repository is
# routinely built and read on is 3.2, and a library every script sources
# should not be the reason a reader needs a newer shell.

# ---------------------------------------------------------------------------
# Internal helpers
# ---------------------------------------------------------------------------

_snmp_trim() {
    # Strip leading and trailing whitespace. Portable pattern-matching
    # trim, not bash 4's extended substring operators.
    local s="$1"
    s="${s#"${s%%[![:space:]]*}"}"
    s="${s%"${s##*[![:space:]]}"}"
    printf '%s' "$s"
}

_snmp_last_char() {
    # The final character of a string, without bash 4's negative
    # substring offsets (${s: -1} needs bash 4.2+).
    local s="$1"
    printf '%s' "${s#"${s%?}"}"
}

_snmp_file_mode_octal() {
    # The file's permission bits as a validated 3-4 digit octal string,
    # e.g. "600" or "0644", following a symlink to the file it points at
    # (a credentials file is often handed around as a symlink, and it's
    # the target's protection that actually matters). Prints nothing and
    # returns non-zero if the mode can't be determined AND validated.
    #
    # GNU coreutils' `-c` is tried first, BSD/macOS's `-f` second. Order
    # matters on Linux: GNU `stat -f` does not mean "the file's mode" the
    # way BSD's does, it means `--file-system`, and prints a block of
    # filesystem statistics instead, on stdout, with exit status 0. Trying
    # `-c` first means that block is never reached on a GNU system, and
    # whatever either form prints is validated against a strict N-digit
    # octal pattern before being trusted, so a stray multi-line block that
    # happens to end in a digit is rejected rather than misread as a mode.
    local file="$1" mode
    mode="$(stat -L -c '%a' -- "$file" 2>/dev/null)"
    if [[ -z "$mode" ]]; then
        mode="$(stat -L -f '%Lp' -- "$file" 2>/dev/null)"
    fi
    case "$mode" in
        [0-7][0-7][0-7] | [0-7][0-7][0-7][0-7])
            printf '%s' "$mode"
            return 0
            ;;
        *)
            return 1
            ;;
    esac
}

_snmp_file_is_world_readable() {
    # Status 0: the file's "other" permission bits grant read. Status 1:
    # they don't, confirmed. Status 2: the file's mode could not be
    # determined and validated at all. The caller must treat status 2 the
    # same as status 0 (refuse): only status 1 is a confirmed-safe
    # permission read, and "we couldn't check" is not a reason to load a
    # secret, it's the reason not to.
    local file="$1" mode last other_bit
    mode="$(_snmp_file_mode_octal "$file")" || return 2
    last="$(_snmp_last_char "$mode")"
    other_bit=$(( last & 4 ))
    if [[ "$other_bit" -ne 0 ]]; then
        return 0
    fi
    return 1
}

_snmp_help_text() {
    # snmpwalk --help is queried, not any of the other net-snmp tools:
    # they all report the same v3 auth/priv option set, and --help needs
    # no network access, so this never blocks on an unreachable agent.
    # Cached in a variable for the life of the shell so repeated capability
    # checks in one script don't re-exec the client every time.
    if [[ -z "${_SNMP_HELP_TEXT:-}" ]]; then
        _SNMP_HELP_TEXT="$(snmpwalk --help 2>&1)"
    fi
    printf '%s\n' "$_SNMP_HELP_TEXT"
}

_snmp_client_version() {
    snmpwalk --version 2>&1 | head -1
}

_snmp_normalize_version() {
    # Accepts either spelling this repository's shared credentials format
    # allows (decision 51): net-snmp's own "-v" vocabulary (2c, 3, 1) and
    # the "v"-prefixed spelling the Python toolkit uses (v2c, v3, v1).
    # Canonical, and what every downstream check compares against, is
    # net-snmp's own: no "v" prefix.
    local v="$1"
    case "$v" in
        v2c) printf '%s' "2c" ;;
        v3) printf '%s' "3" ;;
        v1) printf '%s' "1" ;;
        *) printf '%s' "$v" ;;
    esac
}

_snmp_normalize_algo() {
    # Accepts either spelling of the RFC 7860 SHA-2 / AES-192/256 names:
    # net-snmp's own hyphenated vocabulary (SHA-256, AES-192, as printed
    # by snmpwalk --help and taken by -a/-x) and the unhyphenated spelling
    # the Python toolkit uses (SHA256, AES192). Canonical, and what's
    # actually handed to net-snmp, is the hyphenated form. MD5, SHA, DES
    # and AES are already the same in both spellings and pass through
    # unchanged.
    local v="$1"
    case "$v" in
        SHA224) printf '%s' "SHA-224" ;;
        SHA256) printf '%s' "SHA-256" ;;
        SHA384) printf '%s' "SHA-384" ;;
        SHA512) printf '%s' "SHA-512" ;;
        AES192) printf '%s' "AES-192" ;;
        AES256) printf '%s' "AES-256" ;;
        *) printf '%s' "$v" ;;
    esac
}

# ---------------------------------------------------------------------------
# The credentials directory: where the secrets actually go (decision 57)
# ---------------------------------------------------------------------------
#
# net-snmp's own client tools read defVersion/defCommunity/defSecurityName/
# defSecurityLevel/defAuthPassphrase/defPrivPassphrase out of a snmp.conf
# on SNMPCONFPATH before parsing the command line. `snmp_build_args`, below,
# writes the community string and the two v3 passphrases there instead of
# building a -c/-A/-X flag, so no secret is ever placed in SNMP_ARGS or on
# any command line. Everything non-secret (-v, -l, -u, -n, -a, -x) still
# goes on SNMP_ARGS as before; splitting it this way means only three
# directives ever go in the file, and a caller inspecting SNMP_ARGS still
# sees which version, user and algorithms a call is using.
#
# The directory is created fresh by each snmp_build_args call (mode 700,
# containing one snmp.conf at mode 600), and removed on exit, including on
# interrupt, by a trap this file installs the first time it's needed. That
# trap is composed with whatever EXIT/INT/TERM trap the caller already had,
# rather than replacing it, since a caller script is free to have its own.

_SNMP_CONF_DIR=""
_SNMP_CONF_TRAP_SET=0

_snmp_conf_dir_cleanup() {
    if [[ -n "$_SNMP_CONF_DIR" && -d "$_SNMP_CONF_DIR" ]]; then
        rm -rf -- "$_SNMP_CONF_DIR"
    fi
    _SNMP_CONF_DIR=""
}

_snmp_conf_dir_ensure_trap() {
    if [[ "$_SNMP_CONF_TRAP_SET" -eq 1 ]]; then
        return 0
    fi
    _SNMP_CONF_TRAP_SET=1
    local existing_exit existing_int existing_term
    existing_exit="$(trap -p EXIT 2>/dev/null | sed -e "s/^trap -- '//" -e "s/' EXIT\$//")"
    existing_int="$(trap -p INT 2>/dev/null | sed -e "s/^trap -- '//" -e "s/' INT\$//")"
    existing_term="$(trap -p TERM 2>/dev/null | sed -e "s/^trap -- '//" -e "s/' TERM\$//")"
    # SC2064 (expands now, not when signalled) is exactly what's wanted
    # here: $existing_* is already-captured literal trap text, composed
    # once at registration time into the new trap string.
    if [[ -n "$existing_exit" ]]; then
        # shellcheck disable=SC2064
        trap "$existing_exit; _snmp_conf_dir_cleanup" EXIT
    else
        trap "_snmp_conf_dir_cleanup" EXIT
    fi
    if [[ -n "$existing_int" ]]; then
        # shellcheck disable=SC2064
        trap "$existing_int; _snmp_conf_dir_cleanup" INT
    else
        trap "_snmp_conf_dir_cleanup; trap - INT; kill -INT \$\$" INT
    fi
    if [[ -n "$existing_term" ]]; then
        # shellcheck disable=SC2064
        trap "$existing_term; _snmp_conf_dir_cleanup" TERM
    else
        trap "_snmp_conf_dir_cleanup; trap - TERM; kill -TERM \$\$" TERM
    fi
}

_snmp_conf_write() {
    # Replaces any credentials directory this shell already had (so a
    # second snmp_build_args call in the same script never leaves a stale
    # secret behind), writes each "$@" argument as one line of a fresh
    # snmp.conf, and points SNMPCONFPATH at it.
    _snmp_conf_dir_cleanup
    _SNMP_CONF_DIR="$(mktemp -d "${TMPDIR:-/tmp}/snmp_common.XXXXXX" 2>/dev/null)"
    if [[ -z "$_SNMP_CONF_DIR" || ! -d "$_SNMP_CONF_DIR" ]]; then
        echo "snmp_build_args: could not create a temporary directory for snmp.conf" >&2
        return 1
    fi
    chmod 700 "$_SNMP_CONF_DIR"
    if ! install -m 600 /dev/null "$_SNMP_CONF_DIR/snmp.conf" 2>/dev/null; then
        : > "$_SNMP_CONF_DIR/snmp.conf"
        chmod 600 "$_SNMP_CONF_DIR/snmp.conf"
    fi
    local line
    for line in "$@"; do
        printf '%s\n' "$line" >> "$_SNMP_CONF_DIR/snmp.conf"
    done
    chmod 600 "$_SNMP_CONF_DIR/snmp.conf"
    SNMPCONFPATH="$_SNMP_CONF_DIR"
    export SNMPCONFPATH
    _snmp_conf_dir_ensure_trap
}

snmp_cleanup_credentials() {
    # Callable directly by a script that wants the credentials directory
    # gone before its own exit trap runs (e.g. between two different
    # credential files in the same process). Also runs automatically on
    # exit/interrupt; see above.
    _snmp_conf_dir_cleanup
    unset SNMPCONFPATH
}

# ---------------------------------------------------------------------------
# 1. Credentials, read from a file, never the command line
# ---------------------------------------------------------------------------
#
# File format: one KEY=VALUE per line, shared with the Python toolkit
# (decision 51). A line is a comment only when '#' is its first
# non-whitespace character; '#' appearing inside a value is taken
# literally and is NOT truncated, because silently cutting a secret short
# at its first '#' is a worse failure than a value that includes a
# character a reader didn't expect. Put comments on their own line. Blank
# lines are ignored. Parsed by hand, one line at a time, rather than
# sourced as shell, so a credentials file can never execute code, only set
# values.
#
# SNMP_VERSION is required and must be "2c" or "3" (v1/"v1" is refused
# outright; see the README for why). "v2c"/"v3" are also accepted, as is
# net-snmp's own "2c"/"3"; net-snmp's own spelling is canonical.
#
#   SNMP_VERSION=2c
#   SNMP_COMMUNITY=...
#
#   SNMP_VERSION=3
#   SNMP_SECURITY_LEVEL=authPriv        # noAuthNoPriv | authNoPriv | authPriv
#   SNMP_USER=...
#   SNMP_AUTH_PROTOCOL=SHA              # MD5 | SHA | SHA-224 | SHA-256 | SHA-384 | SHA-512
#   SNMP_AUTH_PASSPHRASE=...
#   SNMP_PRIV_PROTOCOL=AES              # DES | AES | AES-192 | AES-256
#   SNMP_PRIV_PASSPHRASE=...
#   SNMP_CONTEXT=...                    # optional
#
# The SHA-2/AES-192/256 names also accept the unhyphenated spelling
# (SHA256, AES192, ...) the Python toolkit uses; net-snmp's own hyphenated
# form is canonical and is what's actually passed to the client.
#
# A key set twice in the same file is not an error: the second occurrence
# silently wins, exactly like a shell variable assigned twice. Keep
# exactly one version block active in a file to avoid relying on that.
#
# lib/snmp_credentials.example ships as the copy-and-fill template; it
# carries no usable value, only REPLACE-WITH-... placeholders.

snmp_load_credentials() {
    local file="$1"
    SNMP_CRED_VERSION=""
    SNMP_CRED_COMMUNITY=""
    SNMP_CRED_SECURITY_LEVEL=""
    SNMP_CRED_USER=""
    SNMP_CRED_AUTH_PROTOCOL=""
    SNMP_CRED_AUTH_PASSPHRASE=""
    SNMP_CRED_PRIV_PROTOCOL=""
    SNMP_CRED_PRIV_PASSPHRASE=""
    SNMP_CRED_CONTEXT=""

    if [[ -z "$file" ]]; then
        echo "snmp_load_credentials: no credentials file given" >&2
        return 1
    fi
    if [[ ! -f "$file" ]]; then
        echo "snmp_load_credentials: credentials file not found: $file" >&2
        return 1
    fi

    _snmp_file_is_world_readable "$file"
    local readable_status=$?
    if [[ "$readable_status" -ne 1 ]]; then
        local mode
        mode="$(_snmp_file_mode_octal "$file")"
        if [[ "$readable_status" -eq 0 ]]; then
            echo "snmp_load_credentials: refusing to read $file: it is world-readable (mode ${mode:-unknown})." >&2
        else
            echo "snmp_load_credentials: refusing to read $file: its permission mode could not be determined, so it cannot be proven safe." >&2
        fi
        echo "  A community string or passphrase in this file is a secret; anyone else on" >&2
        echo "  this machine can read it. Fix it with: chmod o-r $file" >&2
        return 1
    fi

    local line trimmed key value
    while IFS= read -r line || [[ -n "$line" ]]; do
        trimmed="$(_snmp_trim "$line")"
        [[ -z "$trimmed" ]] && continue
        case "$trimmed" in
            '#'*) continue ;;
        esac
        case "$trimmed" in
            *=*) ;;
            *) continue ;;
        esac
        key="$(_snmp_trim "${trimmed%%=*}")"
        value="$(_snmp_trim "${trimmed#*=}")"
        case "$key" in
            SNMP_VERSION) SNMP_CRED_VERSION="$(_snmp_normalize_version "$value")" ;;
            SNMP_COMMUNITY) SNMP_CRED_COMMUNITY="$value" ;;
            SNMP_SECURITY_LEVEL) SNMP_CRED_SECURITY_LEVEL="$value" ;;
            SNMP_USER) SNMP_CRED_USER="$value" ;;
            SNMP_AUTH_PROTOCOL) SNMP_CRED_AUTH_PROTOCOL="$(_snmp_normalize_algo "$value")" ;;
            SNMP_AUTH_PASSPHRASE) SNMP_CRED_AUTH_PASSPHRASE="$value" ;;
            SNMP_PRIV_PROTOCOL) SNMP_CRED_PRIV_PROTOCOL="$(_snmp_normalize_algo "$value")" ;;
            SNMP_PRIV_PASSPHRASE) SNMP_CRED_PRIV_PASSPHRASE="$value" ;;
            SNMP_CONTEXT) SNMP_CRED_CONTEXT="$value" ;;
            *) ;; # unknown keys are ignored, forward compatible
        esac
    done < "$file"

    if [[ -z "$SNMP_CRED_VERSION" ]]; then
        echo "snmp_load_credentials: $file has no SNMP_VERSION" >&2
        return 1
    fi

    return 0
}

snmp_build_args() {
    # Turns the SNMP_CRED_* values snmp_load_credentials populated into
    # SNMP_ARGS, an array ready to splice into snmpget/snmpwalk/
    # snmpbulkwalk: snmpbulkwalk "${SNMP_ARGS[@]}" "$AGENT" "$OID". The
    # community string and both v3 passphrases are never placed in
    # SNMP_ARGS: they're written to a freshly created, permission-locked
    # snmp.conf and reached via SNMPCONFPATH instead (decision 57; see the
    # block above). Non-secret values (-v, -l, -u, -n, -a, -x) stay on
    # SNMP_ARGS as before.
    #
    # Return status distinguishes two different failure shapes:
    #   0  built successfully
    #   1  a credentials/configuration problem (nothing was loaded, a
    #      required field is missing, SNMP_VERSION is not 2c or 3, or the
    #      credentials directory could not be created)
    #   2  the local client cannot do what the credentials ask (an
    #      unsupported v3 auth/priv algorithm; see part 2 below). The
    #      refusal message was already printed by snmp_require_protocol.
    SNMP_ARGS=()

    case "$SNMP_CRED_VERSION" in
        2c)
            if [[ -z "$SNMP_CRED_COMMUNITY" ]]; then
                echo "snmp_build_args: SNMP_VERSION=2c but SNMP_COMMUNITY is not set" >&2
                return 1
            fi
            _snmp_conf_write "defCommunity $SNMP_CRED_COMMUNITY" || return 1
            SNMP_ARGS=(-v2c)
            return 0
            ;;
        3)
            if [[ -z "$SNMP_CRED_USER" ]]; then
                echo "snmp_build_args: SNMP_VERSION=3 but SNMP_USER is not set" >&2
                return 1
            fi
            local level="${SNMP_CRED_SECURITY_LEVEL:-authPriv}"
            case "$level" in
                noAuthNoPriv | authNoPriv | authPriv) ;;
                *)
                    echo "snmp_build_args: SNMP_SECURITY_LEVEL '$level' is not noAuthNoPriv, authNoPriv, or authPriv" >&2
                    return 1
                    ;;
            esac
            SNMP_ARGS=(-v3 -l "$level" -u "$SNMP_CRED_USER")
            if [[ -n "$SNMP_CRED_CONTEXT" ]]; then
                SNMP_ARGS+=(-n "$SNMP_CRED_CONTEXT")
            fi
            local conf_lines=()
            if [[ "$level" == "authNoPriv" || "$level" == "authPriv" ]]; then
                if [[ -z "$SNMP_CRED_AUTH_PROTOCOL" || -z "$SNMP_CRED_AUTH_PASSPHRASE" ]]; then
                    echo "snmp_build_args: security level $level needs SNMP_AUTH_PROTOCOL and SNMP_AUTH_PASSPHRASE" >&2
                    return 1
                fi
                snmp_require_protocol auth "$SNMP_CRED_AUTH_PROTOCOL" || return 2
                SNMP_ARGS+=(-a "$SNMP_CRED_AUTH_PROTOCOL")
                conf_lines+=("defAuthPassphrase $SNMP_CRED_AUTH_PASSPHRASE")
            fi
            if [[ "$level" == "authPriv" ]]; then
                if [[ -z "$SNMP_CRED_PRIV_PROTOCOL" || -z "$SNMP_CRED_PRIV_PASSPHRASE" ]]; then
                    echo "snmp_build_args: security level authPriv needs SNMP_PRIV_PROTOCOL and SNMP_PRIV_PASSPHRASE" >&2
                    return 1
                fi
                snmp_require_protocol priv "$SNMP_CRED_PRIV_PROTOCOL" || return 2
                SNMP_ARGS+=(-x "$SNMP_CRED_PRIV_PROTOCOL")
                conf_lines+=("defPrivPassphrase $SNMP_CRED_PRIV_PASSPHRASE")
            fi
            if [[ "${#conf_lines[@]}" -gt 0 ]]; then
                _snmp_conf_write "${conf_lines[@]}" || return 1
            else
                snmp_cleanup_credentials
            fi
            return 0
            ;;
        1)
            echo "snmp_build_args: SNMP_VERSION=1 (SNMPv1) is out of scope for this repository: GetBulkRequest doesn't exist in RFC 1157, and every script here targets v2c or v3." >&2
            return 1
            ;;
        "")
            echo "snmp_build_args: no credentials loaded; call snmp_load_credentials first" >&2
            return 1
            ;;
        *)
            echo "snmp_build_args: SNMP_VERSION '$SNMP_CRED_VERSION' is not 2c or 3 (v1 is out of scope for this repository)" >&2
            return 1
            ;;
    esac
}

# ---------------------------------------------------------------------------
# 2. Local client capability detection (decision 20)
# ---------------------------------------------------------------------------
#
# The command-line SNMP client on the machine running a script may be far
# older than the machine it's auditing. macOS's own bundled net-snmp,
# 5.6.2.1, offers only MD5/SHA for authentication and DES/AES for privacy;
# RHEL 8's 5.8 and newer offer the full RFC 7860 SHA-2 family and
# AES-192/256. A script asking for an algorithm the local client doesn't
# have gets a flag error from net-snmp itself, which reads exactly like a
# rejected credential if nothing catches it first. These functions parse
# what the client actually claims to support, from its own --help text,
# and let a caller refuse before ever sending a request.

_snmp_client_protocols() {
    # $1: "auth" or "priv". Space-separated list of protocol names this
    # client's corresponding flag (-a or -x) accepts, parsed from
    # "-a PROTOCOL ... (MD5|SHA|...)" / "-x PROTOCOL ... (DES|AES|...)" in
    # snmpwalk --help.
    local kind="$1" pattern
    case "$kind" in
        auth) pattern="authentication protocol" ;;
        priv) pattern="privacy protocol" ;;
        *)
            echo "_snmp_client_protocols: kind must be 'auth' or 'priv', got '$kind'" >&2
            return 1
            ;;
    esac
    _snmp_help_text | sed -n "s/.*${pattern} (\\([^)]*\\)).*/\\1/p" | tr '|' ' '
}

snmp_require_protocol() {
    # $1: "auth" or "priv". $2: the protocol name wanted. Status 0 if the
    # local client's corresponding flag accepts it. Otherwise prints a
    # plain-English refusal to stderr, naming this as a client limitation
    # rather than a rejected credential, and returns 1. No request is
    # ever sent by this check; it reads only local --help text.
    local kind="$1" want="$2" proto found=1 available version label
    for proto in $(_snmp_client_protocols "$kind"); do
        if [[ "$proto" == "$want" ]]; then
            found=0
            break
        fi
    done
    if [[ "$found" -eq 0 ]]; then
        return 0
    fi
    available="$(_snmp_client_protocols "$kind")"
    version="$(_snmp_client_version)"
    case "$kind" in
        auth) label="authentication" ;;
        priv) label="privacy" ;;
        *) label="$kind" ;;
    esac
    {
        echo "snmp_require_protocol: this machine's SNMP client ($version) does not support $label protocol '$want'."
        echo "  It offers: ${available:-(none detected)}."
        echo "  This is a limitation of the client on THIS machine, not a rejected credential:"
        echo "  no request was sent. Pick one of the algorithms above, or run this against a"
        echo "  newer net-snmp build."
    } >&2
    return 1
}

# ---------------------------------------------------------------------------
# 3. MIB support probing (decision 16)
# ---------------------------------------------------------------------------
#
# No published support list is authoritative for what a given agent
# actually answers (reference/mib-support-notes.md is the evidence for
# that, and it is evidence about this exact platform). The only honest
# answer comes from asking the agent. snmp_probe_mib does a small, bounded
# GETBULK walk of a MIB's base OID and reports one of four outcomes,
# rather than ever printing a silently empty table:
#
#   supported    (exit 0)  the agent returned real data under this subtree
#   unsupported  (exit 1)  the agent answered, but nothing exists here
#   unreachable  (exit 2)  no answer came back at all; this says nothing
#                          about whether the MIB is supported
#   denied       (exit 3)  the agent answered, but declined to authorize
#                          this request (a VACM view or ACL rejection);
#                          this says nothing about whether the MIB is
#                          supported either, and is distinct from
#                          "unreachable" because the agent did respond
#
# Uses SNMP_ARGS (built by snmp_build_args) for credentials, so call that
# first. stdout and stderr from the underlying snmpbulkwalk are captured
# separately, and the supported/unsupported judgment is made on stdout
# alone: net-snmp writes MIB-loading complaints (an unresolvable module
# named in $MIBS, for instance) to stderr, and folding stderr into that
# judgment reports "supported" for those complaints rather than for
# anything the agent actually returned.

snmp_probe_mib() {
    local agent="$1" base_oid="$2" status first_line first_oid
    local stdout_out stderr_out tmp_err
    shift 2

    tmp_err="$(mktemp "${TMPDIR:-/tmp}/snmp_probe_mib.XXXXXX" 2>/dev/null)"
    if [[ -z "$tmp_err" ]]; then
        echo "snmp_probe_mib: could not create a temporary file for stderr capture" >&2
        echo "unreachable"
        return 2
    fi
    stdout_out="$(snmpbulkwalk "${SNMP_ARGS[@]}" \
        -t "${SNMP_PROBE_TIMEOUT:-2}" -r "${SNMP_PROBE_RETRIES:-1}" \
        -Onq "$@" "$agent" "$base_oid" 2>"$tmp_err")"
    status=$?
    stderr_out="$(cat "$tmp_err" 2>/dev/null)"
    rm -f "$tmp_err"

    if [[ "$stdout_out" == *"authorizationError"* ]] || [[ "$stderr_out" == *"authorizationError"* ]]; then
        echo "denied"
        return 3
    fi

    if [[ "$stderr_out" == *"Timeout: No Response"* ]]; then
        echo "unreachable"
        return 2
    fi

    if [[ "$status" -ne 0 ]] && [[ -z "$stdout_out" ]]; then
        echo "unreachable"
        return 2
    fi

    if [[ -z "$stdout_out" ]]; then
        echo "unsupported"
        return 1
    fi

    first_line="$(printf '%s\n' "$stdout_out" | head -1)"
    first_oid="${first_line%% *}"
    first_oid="${first_oid#.}"
    if [[ "$first_oid" == "$base_oid" ]] \
        && { [[ "$first_line" == *"No Such Object"* ]] || [[ "$first_line" == *"No Such Instance"* ]]; }; then
        echo "unsupported"
        return 1
    fi

    echo "supported"
    return 0
}

# ---------------------------------------------------------------------------
# 4. Error translation
# ---------------------------------------------------------------------------
#
# Turns net-snmp's own output text into one of a fixed set of diagnosis
# codes, and a plain-English explanation of each. "No Such Object" and "No
# Such Instance" are handled as two distinct, commonly confused codes on
# purpose: the first means the OID itself is not a registered object on
# this agent at all (wrong branch, typo); the second means the object is
# real but this particular instance of it is not (most often a scalar
# missing its trailing .0, or a table index that doesn't exist).

snmp_translate_error() {
    local text="$1"
    case "$text" in
        *"Timeout: No Response"*) echo "timeout" ;;
        *"No Such Object"*) echo "no_such_object" ;;
        *"No Such Instance"*) echo "no_such_instance" ;;
        *"authorizationError"*) echo "authorization_error" ;;
        *"Unknown user name"*) echo "unknown_user_name" ;;
        *"OID not increasing"*) echo "oid_not_increasing" ;;
        *"Authentication failure"*) echo "authentication_failure" ;;
        *) echo "unknown" ;;
    esac
}

snmp_explain_error() {
    local code="$1"
    case "$code" in
        timeout)
            echo "No reply arrived within the timeout/retry window. Check the address and" \
                 "port, whether an ACL is dropping the request, and whether the agent is" \
                 "actually listening. A wrong v2c community or v3 credential often looks" \
                 "exactly like this too: several agents, including this repository's own" \
                 "offline lab, drop the packet silently on a rejected credential instead of" \
                 "answering with an error."
            ;;
        no_such_object)
            echo "This OID is not a registered object on this agent at all: wrong MIB, wrong" \
                 "branch, or a typo in the OID. Different from no_such_instance, below: the" \
                 "object doesn't exist here, not just this particular instance of it."
            ;;
        no_such_instance)
            echo "The object itself is real, but this instance of it isn't: most often a GET" \
                 "on a scalar missing its trailing .0, or a table column queried with an" \
                 "index that was never assigned or no longer exists. Different from" \
                 "no_such_object, above: the object is registered, just not this row."
            ;;
        authorization_error)
            echo "Authentication succeeded, but the VACM view or ACL for this user or" \
                 "community does not grant read access to this object. Fix this on the" \
                 "agent side; the client did nothing wrong."
            ;;
        unknown_user_name)
            echo "The SNMPv3 username passed to -u is not configured in this agent's USM" \
                 "table. Check for a typo, or confirm the user actually exists there."
            ;;
        authentication_failure)
            echo "SNMPv2c: the community string is wrong. SNMPv3: the auth passphrase is" \
                 "wrong, the -a algorithm doesn't match what the user was created with, or" \
                 "(notably against a Cisco device using AES-192/256) a key-localisation" \
                 "mismatch that presents as a wrong passphrase even when it is correct; see" \
                 "docs/04-configuring-the-switch.md."
            ;;
        oid_not_increasing)
            echo "The agent returned OIDs out of lexicographic order. snmpbulkwalk refuses" \
                 "to keep walking rather than risk looping forever. This is a misbehaving" \
                 "agent, not a client mistake; -Cc bypasses the check, but only once you've" \
                 "confirmed the non-monotonicity is benign."
            ;;
        *)
            echo "Not a diagnosis this library recognises; the raw net-snmp output is the" \
                 "best source of truth here."
            ;;
    esac
}

# ---------------------------------------------------------------------------
# 5. A bulk walk, normalised (decision 71)
# ---------------------------------------------------------------------------
#
# Before this, the rule for turning snmpbulkwalk's own -Oqnet rendering
# into a plain value existed as three separate hand-written copies: this
# library had none at all, and two scripts each carried their own,
# scripts/port-audit.sh's the newer of the two but still missing two
# fixes lib/snmpaudit/backends/subprocess_backend.py's SubprocessBackend
# had already picked up (decision 64's end-of-view/repeated-OID
# fabrication, decision 65's hex-octet decoding). snmp_walk is that rule's
# one home for every bash script in this repository, built to normalise
# exactly the way SubprocessBackend.walk does for the same request, so
# the claim that the two languages agree is true by construction.

_snmp_looks_like_hex_octets() {
    # $1: the text between snmpbulkwalk's own quotes, unstripped. True
    # only for a genuine hex dump, mirroring
    # subprocess_backend.py's _looks_like_hex_octets (decision 65): net-snmp
    # prints a trailing space after every octet of a real hex dump,
    # including the last, which a printable string that merely looks like
    # hex (the two-character hardware revision "A0", for instance) does
    # not, so token shape alone can't tell the two apart.
    local text="$1" token
    case "$text" in
        *" ") ;;
        *) return 1 ;;
    esac
    for token in $text; do
        case "$token" in
            [0-9A-Fa-f][0-9A-Fa-f]) ;;
            *) return 1 ;;
        esac
    done
    return 0
}

_snmp_render_hex_octets() {
    # $1: hex-octet text already confirmed by _snmp_looks_like_hex_octets
    # above. Mirrors backends/__init__.py's render_octets (decision 58),
    # the one rendering both Python backends use for an OctetString:
    # decoded ASCII when every byte is printable (0x20-0x7e), colon-
    # separated lowercase hex otherwise. Called with the same bytes, this
    # and render_octets now produce the same string.
    # Two passes rather than one: byte 0x00 is a legitimate hex-dump
    # octet (a MAC address never contains one, but this function is
    # general), and building an ASCII accumulator through a command
    # substitution that a NUL byte ever touches makes bash warn on
    # stderr, even on a byte that all_printable will discard unused.
    # Deciding printability first means the ASCII pass, when it runs at
    # all, only ever sees bytes already confirmed printable.
    local text="$1" token dec all_printable=1 ascii_out="" hex_out=""
    for token in $text; do
        dec=$((16#$token))
        if [[ "$dec" -lt 32 || "$dec" -gt 126 ]]; then
            all_printable=0
        fi
        hex_out="${hex_out:+$hex_out:}$(printf '%02x' "$dec")"
    done
    if [[ "$all_printable" -eq 1 ]]; then
        for token in $text; do
            ascii_out="${ascii_out}$(printf '%b' "\\x$token")"
        done
        printf '%s' "$ascii_out"
    else
        printf '%s' "$hex_out"
    fi
}

# A caller-facing output, read by the script that calls snmp_walk after a
# failure, never read inside this file itself, which is what the disable
# below is for (an unused-variable false positive).
# shellcheck disable=SC2034
SNMP_WALK_LAST_ERROR=""

snmp_walk() {
    # $1: AGENT (host:port). $2: the OID prefix to walk. Uses SNMP_ARGS
    # (built by snmp_build_args) for credentials, so call that first.
    # Prints "<oid>\t<value>" to stdout, one line per strict descendant of
    # $2 the agent returns, in walk order: <oid> is the full dotted-decimal
    # identifier with no leading dot (a caller wanting only the instance
    # suffix strips "$2." itself, the same way
    # lib/snmpaudit's callers strip it from a returned Row.oid), <value>
    # is normalised the same way SubprocessBackend.walk normalises the
    # same -Oqnet rendering: the surrounding quotes stripped from a quoted
    # OctetString, its hex-octet fallback decoded through
    # _snmp_render_hex_octets above when it's a genuine hex dump rather
    # than a printable string that merely looks like one (decision 65),
    # and the leading dot stripped from an OID-valued RowPointer.
    #
    # Rejects a walk-past-the-end fabrication two ways (decision 59,
    # decision 64): an identifier that is not a strict descendant of $2 at
    # all, and, for the one shape that check alone misses (the walk
    # running off the end of the whole tree partway through a column that
    # does have data, where snmpbulkwalk repeats the last real row's OID
    # alongside its end-of-view message), that end-of-view message text or
    # a row repeating the immediately preceding OID.
    #
    # Status 0 on success (including a genuinely empty result: zero rows
    # is not a failure). Status 1 if snmpbulkwalk itself failed to run at
    # all (unreachable agent, rejected credential, ...); nothing is
    # printed to stdout, and SNMP_WALK_LAST_ERROR carries the raw text a
    # caller can hand to snmp_translate_error.
    #
    # SNMP_WALK_TIMEOUT/SNMP_WALK_RETRIES (default 2/1, matching
    # lib/snmpaudit's SubprocessBackend) bound how long an unreachable
    # agent takes to fail: net-snmp's own per-call defaults compound
    # across retries into a wait long enough that a caller checking for
    # this failure would still be waiting for it.
    local agent="$1" base="$2"
    local output status err_file err_text
    local line oid_with_dot oid_token value inner last_oid=""

    err_file="$(mktemp "${TMPDIR:-/tmp}/snmp_walk.XXXXXX" 2>/dev/null)"
    if [[ -z "$err_file" ]]; then
        SNMP_WALK_LAST_ERROR="snmp_walk: could not create a temporary file for stderr capture"
        return 1
    fi
    output="$(snmpbulkwalk "${SNMP_ARGS[@]}" \
        -t "${SNMP_WALK_TIMEOUT:-2}" -r "${SNMP_WALK_RETRIES:-1}" \
        -Oqnet "$agent" "$base" 2>"$err_file")"
    status=$?
    err_text="$(cat "$err_file" 2>/dev/null)"
    rm -f "$err_file"

    if [[ "$status" -ne 0 ]]; then
        SNMP_WALK_LAST_ERROR="${err_text:-$output}"
        return 1
    fi
    # shellcheck disable=SC2034  # caller-facing; see the declaration above
    SNMP_WALK_LAST_ERROR=""
    [[ -z "$output" ]] && return 0

    printf '%s\n' "$output" | while IFS= read -r line; do
        [[ -z "$line" ]] && continue
        case "$line" in
            *"No Such Instance"* | *"No Such Object"*) continue ;;
        esac
        oid_with_dot="${line%% *}"
        oid_token="${oid_with_dot#.}"
        case "$oid_token" in
            "$base".*) ;;
            *) continue ;;
        esac
        value="${line#"$oid_with_dot" }"
        case "$value" in
            *"No more variables left in this MIB View"*) continue ;;
        esac
        if [[ "$oid_token" == "$last_oid" ]]; then
            continue
        fi
        case "$value" in
            \"*\")
                inner="${value#\"}"
                inner="${inner%\"}"
                if _snmp_looks_like_hex_octets "$inner"; then
                    value="$(_snmp_render_hex_octets "$inner")"
                else
                    value="$inner"
                fi
                ;;
            .[0-9]*)
                value="${value#.}"
                ;;
        esac
        printf '%s\t%s\n' "$oid_token" "$value"
        last_oid="$oid_token"
    done
    return 0
}

# ---------------------------------------------------------------------------
# Calling-convention argument checking
# ---------------------------------------------------------------------------

# snmp_check_arg_order CREDENTIALS_FILE AGENT PROG: this repository's one
# calling convention (decision 80) is CREDENTIALS_FILE AGENT, AGENT fused as
# host:port. Prints nothing and returns 0 when the two arguments are shaped
# that way. Otherwise prints one message on stderr naming what was actually
# wrong and returns 1: CREDENTIALS_FILE shaped like AGENT (host:port, no
# path separator) is the classic transposition, the two arguments passed in
# the old, now-dead order.
#
# One home for this rule (decision 91). It used to be three near-identical
# shell copies -- scripts/_arg_check.sh, use-cases/interfaces/_lib.sh,
# use-cases/system/_recipe_lib.sh -- and they had already drifted by the
# commit that created them: the same transposed input returned exit 1 from
# one caller and exit 2 from the other two. Every caller below now treats
# this function's failure the same way, `exit 2`, the conventional value
# for a usage error and what most callers already used;
# lib/snmpaudit/argcheck.py carries the Python half of the identical rule,
# and tests/test_port_audit.sh drives every entry point in the repository
# with the same transposed vector to prove the two languages agree.
#
# This is a shape check, not a guarantee: it does not open CREDENTIALS_FILE
# or resolve AGENT's host. It also does not flag an AGENT that merely
# shares a name with a file in the working directory. An earlier version of
# this rule did, on the theory that an AGENT which is not host:port-shaped
# and names an existing file must be a transposed CREDENTIALS_FILE; that
# produced false positives with no true positive the rule above does not
# already catch on its own, because a bare hostname is a legal AGENT
# (net-snmp defaults to port 161), and every other transposition already
# looks like AGENT in the CREDENTIALS_FILE slot, which the check above
# catches directly.
_SNMP_AGENT_RE='^[^[:space:]/]+:[0-9]+$'

snmp_check_arg_order() {
    # $2 (AGENT) is part of this function's signature for symmetry with
    # its Python counterpart and its own doc comment above, but is not
    # itself inspected: see that comment for why a second rule that did
    # inspect it was removed.
    local creds="$1" prog="$3"
    if [[ "$creds" =~ $_SNMP_AGENT_RE ]]; then
        echo "$prog: CREDENTIALS_FILE argument '$creds' looks like AGENT (host:port)." >&2
        echo "$prog: arguments are transposed. Usage: $prog CREDENTIALS_FILE AGENT" >&2
        return 1
    fi
    return 0
}
