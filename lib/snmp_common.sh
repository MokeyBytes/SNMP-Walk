#!/usr/bin/env bash
# snmp_common.sh: shared shell library for every script in this repository.
#
# Source it, don't execute it:
#   . lib/snmp_common.sh
#
# It gives a script four things, all of them demonstrated against the
# offline lab in tests/test_lib_bash.sh, and taught in
# docs/05-walking-with-net-snmp.md:
#
#   1. Credentials read from a file, never the command line
#        snmp_load_credentials FILE   then   snmp_build_args
#   2. Local client capability detection
#        snmp_client_auth_protocols / snmp_client_priv_protocols
#        snmp_require_auth_protocol PROTO / snmp_require_priv_protocol PROTO
#   3. MIB support probing
#        snmp_probe_mib AGENT BASE_OID
#   4. Error translation
#        snmp_translate_error TEXT   then   snmp_explain_error CODE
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
    # The file's permission bits as a 3+ digit octal string, e.g. "600" or
    # "0644". Tries BSD stat's -f first (macOS), falls back to GNU
    # coreutils' -c (Linux). Prints nothing, and returns non-zero, if
    # neither form works.
    local file="$1"
    stat -f '%Lp' "$file" 2>/dev/null || stat -c '%a' "$file" 2>/dev/null
}

_snmp_file_is_world_readable() {
    # Status 0: the file's "other" permission bits grant read. Status 1:
    # they don't. Status 2: the file's mode could not be determined at
    # all, which the caller treats the same as world-readable, since
    # refusing to load a credentials file we can't check the permissions
    # of is the safe failure direction, not the convenient one.
    local file="$1" mode last other_bit
    mode="$(_snmp_file_mode_octal "$file")"
    if [[ -z "$mode" ]]; then
        return 2
    fi
    last="$(_snmp_last_char "$mode")"
    case "$last" in
        [0-7]) ;;
        *) return 2 ;;
    esac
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

# ---------------------------------------------------------------------------
# 1. Credentials, read from a file, never the command line
# ---------------------------------------------------------------------------
#
# File format: one KEY=VALUE per line. '#' starts a comment, to end of
# line; blank lines are ignored. Parsed by hand, one line at a time,
# rather than sourced as shell, so a credentials file can never execute
# code, only set values.
#
# SNMP_VERSION is required and must be "2c" or "3" (this repository never
# speaks v1; see the README for why).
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

    if _snmp_file_is_world_readable "$file"; then
        local mode
        mode="$(_snmp_file_mode_octal "$file")"
        echo "snmp_load_credentials: refusing to read $file: it is world-readable (mode ${mode:-unknown})." >&2
        echo "  A community string or passphrase in this file is a secret; anyone else on" >&2
        echo "  this machine can read it. Fix it with: chmod o-r $file" >&2
        return 1
    fi

    local line key value
    while IFS= read -r line || [[ -n "$line" ]]; do
        line="${line%%#*}"
        line="$(_snmp_trim "$line")"
        [[ -z "$line" ]] && continue
        case "$line" in
            *=*) ;;
            *) continue ;;
        esac
        key="$(_snmp_trim "${line%%=*}")"
        value="$(_snmp_trim "${line#*=}")"
        case "$key" in
            SNMP_VERSION) SNMP_CRED_VERSION="$value" ;;
            SNMP_COMMUNITY) SNMP_CRED_COMMUNITY="$value" ;;
            SNMP_SECURITY_LEVEL) SNMP_CRED_SECURITY_LEVEL="$value" ;;
            SNMP_USER) SNMP_CRED_USER="$value" ;;
            SNMP_AUTH_PROTOCOL) SNMP_CRED_AUTH_PROTOCOL="$value" ;;
            SNMP_AUTH_PASSPHRASE) SNMP_CRED_AUTH_PASSPHRASE="$value" ;;
            SNMP_PRIV_PROTOCOL) SNMP_CRED_PRIV_PROTOCOL="$value" ;;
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
    # snmpbulkwalk: snmpbulkwalk "${SNMP_ARGS[@]}" "$AGENT" "$OID".
    #
    # Return status distinguishes two different failure shapes:
    #   0  built successfully
    #   1  a credentials/configuration problem (nothing was loaded, a
    #      required field is missing, or SNMP_VERSION is not 2c or 3)
    #   2  the local client cannot do what the credentials ask (an
    #      unsupported v3 auth/priv algorithm; see part 2 below). The
    #      refusal message was already printed by snmp_require_*.
    SNMP_ARGS=()

    case "$SNMP_CRED_VERSION" in
        2c)
            if [[ -z "$SNMP_CRED_COMMUNITY" ]]; then
                echo "snmp_build_args: SNMP_VERSION=2c but SNMP_COMMUNITY is not set" >&2
                return 1
            fi
            SNMP_ARGS=(-v2c -c "$SNMP_CRED_COMMUNITY")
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
            if [[ "$level" == "authNoPriv" || "$level" == "authPriv" ]]; then
                if [[ -z "$SNMP_CRED_AUTH_PROTOCOL" || -z "$SNMP_CRED_AUTH_PASSPHRASE" ]]; then
                    echo "snmp_build_args: security level $level needs SNMP_AUTH_PROTOCOL and SNMP_AUTH_PASSPHRASE" >&2
                    return 1
                fi
                snmp_require_auth_protocol "$SNMP_CRED_AUTH_PROTOCOL" || return 2
                SNMP_ARGS+=(-a "$SNMP_CRED_AUTH_PROTOCOL" -A "$SNMP_CRED_AUTH_PASSPHRASE")
            fi
            if [[ "$level" == "authPriv" ]]; then
                if [[ -z "$SNMP_CRED_PRIV_PROTOCOL" || -z "$SNMP_CRED_PRIV_PASSPHRASE" ]]; then
                    echo "snmp_build_args: security level authPriv needs SNMP_PRIV_PROTOCOL and SNMP_PRIV_PASSPHRASE" >&2
                    return 1
                fi
                snmp_require_priv_protocol "$SNMP_CRED_PRIV_PROTOCOL" || return 2
                SNMP_ARGS+=(-x "$SNMP_CRED_PRIV_PROTOCOL" -X "$SNMP_CRED_PRIV_PASSPHRASE")
            fi
            return 0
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

snmp_client_auth_protocols() {
    # Space-separated list of authentication protocol names this client's
    # -a flag accepts, parsed from "-a PROTOCOL ... (MD5|SHA|...)" in
    # snmpwalk --help.
    _snmp_help_text | sed -n 's/.*authentication protocol (\([^)]*\)).*/\1/p' | tr '|' ' '
}

snmp_client_priv_protocols() {
    # Same, for -x / privacy.
    _snmp_help_text | sed -n 's/.*privacy protocol (\([^)]*\)).*/\1/p' | tr '|' ' '
}

snmp_client_supports_auth_protocol() {
    local want="$1" proto
    for proto in $(snmp_client_auth_protocols); do
        [[ "$proto" == "$want" ]] && return 0
    done
    return 1
}

snmp_client_supports_priv_protocol() {
    local want="$1" proto
    for proto in $(snmp_client_priv_protocols); do
        [[ "$proto" == "$want" ]] && return 0
    done
    return 1
}

snmp_require_auth_protocol() {
    # Status 0 if the local client's -a flag accepts $1. Otherwise prints
    # a plain-English refusal to stderr, naming this as a client
    # limitation rather than a rejected credential, and returns 1. No
    # request is ever sent by this check; it reads only local --help text.
    local want="$1" available version
    if snmp_client_supports_auth_protocol "$want"; then
        return 0
    fi
    available="$(snmp_client_auth_protocols)"
    version="$(_snmp_client_version)"
    {
        echo "snmp_require_auth_protocol: this machine's SNMP client ($version) does not support authentication protocol '$want'."
        echo "  It offers: ${available:-(none detected)}."
        echo "  This is a limitation of the client on THIS machine, not a rejected credential:"
        echo "  no request was sent. Pick one of the algorithms above, or run this against a"
        echo "  newer net-snmp build."
    } >&2
    return 1
}

snmp_require_priv_protocol() {
    local want="$1" available version
    if snmp_client_supports_priv_protocol "$want"; then
        return 0
    fi
    available="$(snmp_client_priv_protocols)"
    version="$(_snmp_client_version)"
    {
        echo "snmp_require_priv_protocol: this machine's SNMP client ($version) does not support privacy protocol '$want'."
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
# GETBULK walk of a MIB's base OID and reports one of three outcomes,
# rather than ever printing a silently empty table:
#
#   supported    (exit 0)  the agent returned real data under this subtree
#   unsupported  (exit 1)  the agent answered, but nothing exists here
#   unreachable  (exit 2)  no answer came back at all; this says nothing
#                          about whether the MIB is supported
#
# Uses SNMP_ARGS (built by snmp_build_args) for credentials, so call that
# first.

snmp_probe_mib() {
    local agent="$1" base_oid="$2" output status first_line first_oid
    shift 2
    output="$(snmpbulkwalk "${SNMP_ARGS[@]}" \
        -t "${SNMP_PROBE_TIMEOUT:-2}" -r "${SNMP_PROBE_RETRIES:-1}" \
        -Onq "$@" "$agent" "$base_oid" 2>&1)"
    status=$?

    if [[ "$status" -ne 0 ]] || [[ "$output" == *"Timeout: No Response"* ]]; then
        echo "unreachable"
        return 2
    fi

    if [[ -z "$output" ]]; then
        echo "unsupported"
        return 1
    fi

    first_line="$(printf '%s\n' "$output" | head -1)"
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
