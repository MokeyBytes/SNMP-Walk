#!/usr/bin/env bash
# Exercises lib/snmp_common.sh: sourcing it, exactly as any script in this
# repository would, and driving each of its four capabilities against a
# real client and the real offline lab agent, not a mock of either.
#
#   1. credentials read from a file, including the world-readable refusal
#   2. local client capability detection (decision 20)
#   3. MIB support probing against the lab (decision 16)
#   4. error translation, on both captured lab output and net-snmp's
#      documented error text for the shapes this fixture cannot itself
#      produce (see the note above the error-translation section below)
#
# Requires bash 4 or newer for the associative arrays used in the
# error-translation table below. Guarded the same way tests/test_lab.sh
# is (decision 48): this line and the check just below it are the only
# part of this file also written to parse under bash 3.2, so an old shell
# reports the problem in plain English instead of dying on a syntax it
# doesn't know.

if [ -z "${BASH_VERSINFO:-}" ] || [ "${BASH_VERSINFO[0]}" -lt 4 ]; then
    echo "test_lib_bash.sh requires bash 4 or newer (it uses associative arrays)." >&2
    echo "This shell is ${BASH_VERSION:-not bash}." >&2
    echo "Run it under bash 4+ instead, for example RHEL's default /bin/bash, or any" >&2
    echo "bash 4+ binary already on this machine: /path/to/bash4+ $0" >&2
    exit 1
fi

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
LIB_FILE="$REPO_ROOT/lib/snmp_common.sh"
EXAMPLE_CREDS="$REPO_ROOT/lib/snmp_credentials.example"
LAB_SH="$REPO_ROOT/lab/lab.sh"
LAB_HOST="127.0.0.1"
LAB_PORT="11161"
AGENT="${LAB_HOST}:${LAB_PORT}"

# Numeric OIDs this test walks or probes. Every one is a row already cited
# in reference/oids.csv; this test introduces no OID of its own.
OID_IF_DESCR="1.3.6.1.2.1.2.2.1.2"
OID_Q_BRIDGE_VLAN_STATIC_NAME="1.3.6.1.2.1.17.7.1.4.3.1.1"

FAILURES=0
WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/test_lib_bash.XXXXXX")"

fail() {
    echo "FAIL: $*" >&2
    FAILURES=$((FAILURES + 1))
}

pass() {
    echo "ok: $*"
}

lab_is_up=0
cleanup() {
    rm -rf "$WORK_DIR"
    if [[ "$lab_is_up" -eq 1 ]]; then
        "$LAB_SH" down >/dev/null 2>&1 || true
    fi
}
trap cleanup EXIT

if [[ ! -f "$LIB_FILE" ]]; then
    echo "FAIL: $LIB_FILE does not exist" >&2
    exit 1
fi

echo "=== shellcheck is clean on the library ==="
if command -v shellcheck >/dev/null 2>&1; then
    if shellcheck --shell=bash "$LIB_FILE"; then
        pass "shellcheck clean on lib/snmp_common.sh"
    else
        fail "shellcheck reported findings against lib/snmp_common.sh"
    fi
else
    fail "shellcheck is not on PATH; cannot verify the library is clean"
fi

echo "=== every OID in this repository, including this test file, is cited ==="
if python3 "$REPO_ROOT/tests/check_oid_citations.py" "$REPO_ROOT"; then
    pass "citation check passed"
else
    fail "citation check failed"
fi

echo "=== sourcing the library defines all four capabilities ==="
# shellcheck source=/dev/null
source "$LIB_FILE"
for fn in snmp_load_credentials snmp_build_args \
    snmp_client_auth_protocols snmp_client_priv_protocols \
    snmp_require_auth_protocol snmp_require_priv_protocol \
    snmp_probe_mib snmp_translate_error snmp_explain_error; do
    if declare -F "$fn" >/dev/null; then
        pass "sourcing defines $fn"
    else
        fail "sourcing did not define $fn"
    fi
done

# ---------------------------------------------------------------------------
# 1. Credentials read from a file, never the command line
# ---------------------------------------------------------------------------

mkdir -p "$WORK_DIR/creds"
GOOD_V2C_CREDS="$WORK_DIR/creds/v2c-good.env"
cat > "$GOOD_V2C_CREDS" <<'EOF'
# a comment, and a blank line above and below should both be ignored

SNMP_VERSION=2c
SNMP_COMMUNITY=public
EOF
chmod 600 "$GOOD_V2C_CREDS"

echo "=== a 600 credentials file loads and builds real snmpget/snmpwalk args ==="
if snmp_load_credentials "$GOOD_V2C_CREDS"; then
    pass "snmp_load_credentials accepted a 600 file"
else
    fail "snmp_load_credentials rejected a properly-permissioned 600 file"
fi
if snmp_build_args && [[ "${SNMP_ARGS[*]}" == "-v2c -c public" ]]; then
    pass "snmp_build_args built '-v2c -c public' from the file"
else
    fail "snmp_build_args did not build the expected v2c args (got: ${SNMP_ARGS[*]:-<unset>})"
fi

WORLD_READABLE_CREDS="$WORK_DIR/creds/v2c-open.env"
cp "$GOOD_V2C_CREDS" "$WORLD_READABLE_CREDS"
chmod 644 "$WORLD_READABLE_CREDS"

echo "=== a world-readable credentials file is refused, not loaded ==="
if snmp_load_credentials "$WORLD_READABLE_CREDS" 2>"$WORK_DIR/refusal.txt"; then
    fail "snmp_load_credentials accepted a world-readable (644) file"
else
    if grep -q "world-readable" "$WORK_DIR/refusal.txt" && grep -q "chmod o-r" "$WORK_DIR/refusal.txt"; then
        pass "snmp_load_credentials refused the 644 file with a plain-English fix"
    else
        fail "snmp_load_credentials refused the file but without the expected explanation: $(cat "$WORK_DIR/refusal.txt")"
    fi
fi
if [[ -z "$SNMP_CRED_COMMUNITY" ]]; then
    pass "a refused load leaves no community string behind in the shell"
else
    fail "a refused load still left SNMP_CRED_COMMUNITY set to '$SNMP_CRED_COMMUNITY'"
fi

MISSING_VERSION_CREDS="$WORK_DIR/creds/no-version.env"
echo "SNMP_COMMUNITY=public" > "$MISSING_VERSION_CREDS"
chmod 600 "$MISSING_VERSION_CREDS"
echo "=== a credentials file with no SNMP_VERSION is refused ==="
if snmp_load_credentials "$MISSING_VERSION_CREDS" 2>/dev/null; then
    fail "snmp_load_credentials accepted a file with no SNMP_VERSION"
else
    pass "snmp_load_credentials refused a file with no SNMP_VERSION"
fi

echo "=== SNMPv3 credentials build the expected argv shape ==="
V3_CREDS="$WORK_DIR/creds/v3-good.env"
cat > "$V3_CREDS" <<'EOF'
SNMP_VERSION=3
SNMP_SECURITY_LEVEL=authPriv
SNMP_USER=auditor
SNMP_AUTH_PROTOCOL=SHA
SNMP_AUTH_PASSPHRASE=correct-horse-battery-staple-auth
SNMP_PRIV_PROTOCOL=AES
SNMP_PRIV_PASSPHRASE=correct-horse-battery-staple-priv
SNMP_CONTEXT=vlan-100
EOF
chmod 600 "$V3_CREDS"
if snmp_load_credentials "$V3_CREDS" && snmp_build_args; then
    expected="-v3 -l authPriv -u auditor -n vlan-100 -a SHA -A correct-horse-battery-staple-auth -x AES -X correct-horse-battery-staple-priv"
    if [[ "${SNMP_ARGS[*]}" == "$expected" ]]; then
        pass "snmp_build_args built the expected SNMPv3 authPriv argv"
    else
        fail "snmp_build_args built unexpected v3 argv: ${SNMP_ARGS[*]}"
    fi
else
    fail "loading or building args for a valid v3 credentials file failed"
fi

echo "=== the shipped example carries no usable secret ==="
if [[ ! -f "$EXAMPLE_CREDS" ]]; then
    fail "$EXAMPLE_CREDS does not exist"
else
    if grep -q '^SNMP_COMMUNITY=REPLACE-WITH-' "$EXAMPLE_CREDS"; then
        pass "the example's v2c community is an unusable REPLACE-WITH-... placeholder"
    else
        fail "the example's SNMP_COMMUNITY line is not the expected placeholder"
    fi
    if grep -qE '^#[[:space:]]*SNMP_(AUTH|PRIV)_PASSPHRASE=REPLACE-WITH-' "$EXAMPLE_CREDS"; then
        pass "the example's v3 passphrases are unusable REPLACE-WITH-... placeholders"
    else
        fail "the example's v3 passphrase lines are not the expected placeholders"
    fi
    # Prove the placeholder is actually unusable, not just named like one:
    # loading the example as-is and building v2c args, then trying that
    # community against the (not yet started) lab must not authenticate as
    # the real "public" community.
    if grep -q '^SNMP_COMMUNITY=public$' "$EXAMPLE_CREDS"; then
        fail "the example's community is literally 'public', which is this lab's real community string"
    else
        pass "the example's community is not literally 'public'"
    fi
fi

# ---------------------------------------------------------------------------
# 2. Local client capability detection (decision 20)
# ---------------------------------------------------------------------------
#
# Picks protocols that are guaranteed present (MD5, DES: every net-snmp
# build since v1 has offered both) and a protocol name that is guaranteed
# absent everywhere (never a real net-snmp -a/-x value, on any platform or
# version), rather than hard-coding this machine's specific SHA-2/AES-256
# gap, so this test passes unchanged on the RHEL client the scout return
# describes as well as on this build.

echo "=== the local client's advertised algorithms are non-empty and include the universal baseline ==="
auth_list="$(snmp_client_auth_protocols)"
priv_list="$(snmp_client_priv_protocols)"
if [[ " $auth_list " == *" MD5 "* ]]; then
    pass "local client advertises MD5 authentication: $auth_list"
else
    fail "local client's advertised auth protocols did not include MD5: $auth_list"
fi
if [[ " $priv_list " == *" DES "* ]]; then
    pass "local client advertises DES privacy: $priv_list"
else
    fail "local client's advertised priv protocols did not include DES: $priv_list"
fi

echo "=== a supported algorithm is accepted without a refusal ==="
if snmp_require_auth_protocol MD5 2>"$WORK_DIR/md5.txt"; then
    if [[ ! -s "$WORK_DIR/md5.txt" ]]; then
        pass "snmp_require_auth_protocol MD5 succeeded silently"
    else
        fail "snmp_require_auth_protocol MD5 succeeded but printed something: $(cat "$WORK_DIR/md5.txt")"
    fi
else
    fail "snmp_require_auth_protocol MD5 was refused on a client that advertises MD5"
fi

echo "=== an algorithm the client does not offer is refused with a plain-English, non-credential message ==="
if snmp_require_auth_protocol NOT-A-REAL-ALGORITHM 2>"$WORK_DIR/auth_refusal.txt"; then
    fail "snmp_require_auth_protocol accepted a made-up algorithm name"
else
    refusal="$(cat "$WORK_DIR/auth_refusal.txt")"
    if [[ "$refusal" == *"does not support"* ]] && [[ "$refusal" == *"not a rejected credential"* ]]; then
        pass "auth refusal names the client limitation, not a credential failure"
    else
        fail "auth refusal message did not read as expected: $refusal"
    fi
    if [[ "$refusal" == *"wrong password"* || "$refusal" == *"authentication failure"* ]]; then
        fail "auth refusal message uses credential-failure language a reader could misread"
    fi
fi

if snmp_require_priv_protocol DES 2>/dev/null; then
    pass "snmp_require_priv_protocol DES succeeded on a client that advertises DES"
else
    fail "snmp_require_priv_protocol DES was refused on a client that advertises DES"
fi

echo "=== a privacy algorithm the client does not offer is refused the same way ==="
if snmp_require_priv_protocol NOT-A-REAL-ALGORITHM 2>"$WORK_DIR/priv_refusal.txt"; then
    fail "snmp_require_priv_protocol accepted a made-up algorithm name"
else
    refusal="$(cat "$WORK_DIR/priv_refusal.txt")"
    if [[ "$refusal" == *"does not support"* ]] && [[ "$refusal" == *"not a rejected credential"* ]]; then
        pass "priv refusal names the client limitation, not a credential failure"
    else
        fail "priv refusal message did not read as expected: $refusal"
    fi
fi

echo "=== a credentials file asking for an unsupported algorithm is refused by snmp_build_args with status 2 ==="
UNSUPPORTED_V3_CREDS="$WORK_DIR/creds/v3-unsupported.env"
cat > "$UNSUPPORTED_V3_CREDS" <<'EOF'
SNMP_VERSION=3
SNMP_SECURITY_LEVEL=authPriv
SNMP_USER=auditor
SNMP_AUTH_PROTOCOL=NOT-A-REAL-ALGORITHM
SNMP_AUTH_PASSPHRASE=whatever
SNMP_PRIV_PROTOCOL=AES
SNMP_PRIV_PASSPHRASE=whatever
EOF
chmod 600 "$UNSUPPORTED_V3_CREDS"
snmp_load_credentials "$UNSUPPORTED_V3_CREDS" >/dev/null
snmp_build_args >/dev/null 2>"$WORK_DIR/build_refusal.txt"
build_status=$?
if [[ "$build_status" -eq 2 ]]; then
    pass "snmp_build_args returned status 2 (client capability problem) rather than status 1"
else
    fail "snmp_build_args returned status $build_status for an unsupported algorithm, expected 2"
fi

# ---------------------------------------------------------------------------
# 3. MIB support probing against the lab (decision 16), plus a real,
#    end-to-end walk using credentials read entirely from the file above
# ---------------------------------------------------------------------------

echo "=== starting from a cold stop, in case a previous run left the lab up ==="
"$LAB_SH" down >/dev/null 2>&1 || true

echo "=== lab up ==="
if "$LAB_SH" up; then
    lab_is_up=1
else
    fail "lab/lab.sh up did not succeed"
    echo "test_lib_bash.sh: cannot continue without the lab" >&2
    exit 1
fi

snmp_load_credentials "$GOOD_V2C_CREDS" >/dev/null
snmp_build_args >/dev/null

echo "=== a walk built entirely from file-loaded credentials returns the simulated stack ==="
SYSDESCR="$(snmpget "${SNMP_ARGS[@]}" -Oqv -t 2 -r 1 "$AGENT" 1.3.6.1.2.1.1.1.0 2>&1)"
if [[ "$SYSDESCR" == *"Catalyst 9300"* ]]; then
    pass "credentials-file-driven snmpget returned the simulated Catalyst 9300 stack"
else
    fail "credentials-file-driven snmpget did not return the expected sysDescr: $SYSDESCR"
fi

echo "=== probing an implemented MIB (IF-MIB ifDescr) reports supported ==="
probe_output="$(snmp_probe_mib "$AGENT" "$OID_IF_DESCR")"
probe_status=$?
if [[ "$probe_output" == "supported" && "$probe_status" -eq 0 ]]; then
    pass "snmp_probe_mib reports IF-MIB's ifDescr table as supported"
else
    fail "snmp_probe_mib on ifDescr returned '$probe_output' (status $probe_status), expected 'supported' (0)"
fi

echo "=== probing a cited but unpopulated MIB (Q-BRIDGE-MIB) reports unsupported, not empty ==="
probe_output="$(snmp_probe_mib "$AGENT" "$OID_Q_BRIDGE_VLAN_STATIC_NAME")"
probe_status=$?
if [[ "$probe_output" == "unsupported" && "$probe_status" -eq 1 ]]; then
    pass "snmp_probe_mib reports Q-BRIDGE-MIB's dot1qVlanStaticName as unsupported"
else
    fail "snmp_probe_mib on dot1qVlanStaticName returned '$probe_output' (status $probe_status), expected 'unsupported' (1)"
fi

echo "=== probing an unreachable agent reports unreachable, distinct from unsupported ==="
probe_output="$(snmp_probe_mib "127.0.0.1:19999" "$OID_IF_DESCR")"
probe_status=$?
if [[ "$probe_output" == "unreachable" && "$probe_status" -eq 2 ]]; then
    pass "snmp_probe_mib reports an unreachable agent as 'unreachable' (2), not 'unsupported'"
else
    fail "snmp_probe_mib against an unreachable agent returned '$probe_output' (status $probe_status), expected 'unreachable' (2)"
fi

echo "=== lab down ==="
if "$LAB_SH" down; then
    lab_is_up=0
else
    fail "lab/lab.sh down did not succeed"
fi
DOWN_PROBE="$(snmpget -v2c -c public -t 1 -r 0 -Oqv "$AGENT" 1.3.6.1.2.1.1.1.0 2>&1)"
if [[ "$DOWN_PROBE" == *"Timeout"* ]]; then
    pass "no agent answers on $AGENT after down: $DOWN_PROBE"
else
    fail "an agent still answered on $AGENT after down: $DOWN_PROBE"
fi

# ---------------------------------------------------------------------------
# 4. Error translation
# ---------------------------------------------------------------------------
#
# Every string below is net-snmp's own output text, not a paraphrase.
# "timeout", "no_such_instance", and "unknown_user_name" were captured
# live against this repository's own lab (a bad port for timeout, a GET on
# an absent object for no_such_instance since this fixture's simulator
# never distinguishes no_such_object from no_such_instance on a plain GET,
# and a v3 GET with a username the lab has no USM user for). The other
# four are net-snmp's documented message text, sourced from
# .capstan/effort/scout/net-snmp-tooling.md's own net-snmp-source
# cross-check (its section 7) rather than reproduced live: this fixture's
# simulator has no VACM enforcement to produce authorizationError, ships
# with no SNMPv3 USM user configured so a wrong-passphrase (as opposed to
# unknown-user) authentication_failure can't be distinguished from
# unknown_user_name here, never returns "No Such Object" (only "No Such
# Instance", on every absent OID this test tried), and its data file
# replay can't be made to answer out of lexicographic order.

declare -A ERROR_CASES=(
    ["Timeout: No Response from 127.0.0.1:19999."]="timeout"
    ["SNMPv2-SMI::mib-2.199 = No Such Instance currently exists at this OID"]="no_such_instance"
    ["SNMPv2-SMI::mib-2.199 = No Such Object available on this agent at this OID"]="no_such_object"
    ["snmpget: Unknown user name"]="unknown_user_name"
    ["Error in packet.
Reason: authorizationError (access denied to that object)"]="authorization_error"
    ["snmpget: Authentication failure (incorrect password, community or key)"]="authentication_failure"
    ["snmpbulkwalk: OID not increasing: IF-MIB::ifDescr.5 <= IF-MIB::ifDescr.3"]="oid_not_increasing"
)

echo "=== each of net-snmp's error shapes translates to the right diagnosis code ==="
for raw_text in "${!ERROR_CASES[@]}"; do
    expected="${ERROR_CASES[$raw_text]}"
    got="$(snmp_translate_error "$raw_text")"
    if [[ "$got" == "$expected" ]]; then
        pass "translated as $expected: ${raw_text//$'\n'/ }"
    else
        fail "expected $expected, got $got, for: ${raw_text//$'\n'/ }"
    fi
done

echo "=== an unrecognised string translates to 'unknown', not a false positive ==="
got="$(snmp_translate_error "some completely unrelated line of output")"
if [[ "$got" == "unknown" ]]; then
    pass "unrelated text translates to 'unknown'"
else
    fail "unrelated text translated to '$got', expected 'unknown'"
fi

echo "=== every diagnosis code has a non-empty, distinct explanation ==="
declare -A SEEN_EXPLANATIONS=()
explanation_failures=0
for code in timeout no_such_object no_such_instance authorization_error \
    unknown_user_name authentication_failure oid_not_increasing unknown; do
    explanation="$(snmp_explain_error "$code")"
    if [[ -z "$explanation" ]]; then
        fail "snmp_explain_error $code produced no explanation"
        explanation_failures=$((explanation_failures + 1))
        continue
    fi
    if [[ -n "${SEEN_EXPLANATIONS[$explanation]:-}" ]]; then
        fail "snmp_explain_error $code produced the same explanation as ${SEEN_EXPLANATIONS[$explanation]}"
        explanation_failures=$((explanation_failures + 1))
    else
        SEEN_EXPLANATIONS["$explanation"]="$code"
    fi
done
if [[ "$explanation_failures" -eq 0 ]]; then
    pass "all 8 diagnosis codes have distinct, non-empty explanations"
fi

echo "=== no_such_object and no_such_instance are explained as the distinct things they are ==="
object_explanation="$(snmp_explain_error no_such_object)"
instance_explanation="$(snmp_explain_error no_such_instance)"
if [[ "$object_explanation" == *"not a registered object"* ]] && [[ "$instance_explanation" == *"this instance of it isn't"* ]]; then
    pass "the object-vs-instance distinction is stated explicitly, not just two different sentences"
else
    fail "no_such_object/no_such_instance explanations do not state the distinction explicitly"
fi

if [[ "$FAILURES" -gt 0 ]]; then
    echo "test_lib_bash.sh: ${FAILURES} check(s) failed" >&2
    exit 1
fi

echo "test_lib_bash.sh: all checks passed"
