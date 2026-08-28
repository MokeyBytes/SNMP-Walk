#!/usr/bin/env bash
# Exercises lib/snmp_common.sh: sourcing it, exactly as any script in this
# repository would, and driving each of its four capabilities against a
# real client and the real offline lab agent, not a mock of either.
#
#   1. credentials read from a file, including the world-readable refusal
#      and the promise that a file is hand-parsed rather than sourced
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
LAB_PORT="${LAB_PORT:-11161}"
AGENT="${LAB_HOST}:${LAB_PORT}"

# Numeric OIDs this test walks or probes. Every one is a row already cited
# in reference/oids.csv; this test introduces no OID of its own.
OID_SYS_DESCR="1.3.6.1.2.1.1.1.0"
OID_IF_DESCR="1.3.6.1.2.1.2.2.1.2"
OID_Q_BRIDGE_VLAN_STATIC_NAME="1.3.6.1.2.1.17.7.1.4.3.1.1"
# The same three OIDs tests/test_lib_python.py's SubprocessBackend tests
# use for decisions 59, 64 and 65, reused rather than re-picked: they are
# the specific shapes each fix exists for (a walk past the end of the
# tree, the lexicographically last populated column, a printable string
# that merely looks like a hex dump), already proven to exercise them
# against this exact lab fixture.
OID_ENT_PHYSICAL_HARDWARE_REV="1.3.6.1.2.1.47.1.1.1.1.8"
OID_CSW_SWITCH_MAC_ADDRESS="1.3.6.1.4.1.9.9.500.1.2.1.1.7"
OID_PAST_END_OF_TREE="1.3.6.1.4.1.9.9.500.1.2.1.1.7.9999"
OID_ENT_ALIAS_MAPPING_IDENTIFIER="1.3.6.1.2.1.47.1.3.2.1.2"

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
for fn in snmp_load_credentials snmp_build_args snmp_cleanup_credentials \
    snmp_require_protocol \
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

echo "=== a 600 credentials file loads and builds real snmpget/snmpwalk args, with no secret in SNMP_ARGS ==="
if snmp_load_credentials "$GOOD_V2C_CREDS"; then
    pass "snmp_load_credentials accepted a 600 file"
else
    fail "snmp_load_credentials rejected a properly-permissioned 600 file"
fi
if snmp_build_args && [[ "${SNMP_ARGS[*]}" == "-v2c" ]]; then
    pass "snmp_build_args built '-v2c' from the file, with the community kept out of SNMP_ARGS"
else
    fail "snmp_build_args did not build the expected v2c args (got: ${SNMP_ARGS[*]:-<unset>})"
fi
if [[ "${SNMP_ARGS[*]}" != *"public"* ]]; then
    pass "the community string 'public' does not appear anywhere in SNMP_ARGS"
else
    fail "the community string leaked into SNMP_ARGS: ${SNMP_ARGS[*]}"
fi
if [[ -n "${SNMPCONFPATH:-}" && -d "$SNMPCONFPATH" && -f "$SNMPCONFPATH/snmp.conf" ]]; then
    pass "snmp_build_args wrote a snmp.conf and pointed SNMPCONFPATH at it"
    if grep -q '^defCommunity public$' "$SNMPCONFPATH/snmp.conf"; then
        pass "snmp.conf carries the community via defCommunity, where net-snmp itself reads it"
    else
        fail "snmp.conf did not contain the expected defCommunity line: $(cat "$SNMPCONFPATH/snmp.conf")"
    fi
    dir_mode="$(stat -L -c '%a' -- "$SNMPCONFPATH" 2>/dev/null || stat -L -f '%Lp' -- "$SNMPCONFPATH" 2>/dev/null)"
    file_mode="$(stat -L -c '%a' -- "$SNMPCONFPATH/snmp.conf" 2>/dev/null || stat -L -f '%Lp' -- "$SNMPCONFPATH/snmp.conf" 2>/dev/null)"
    if [[ "$dir_mode" == "700" && "$file_mode" == "600" ]]; then
        pass "the credentials directory is 700 and snmp.conf is 600"
    else
        fail "unexpected permissions: dir=$dir_mode file=$file_mode"
    fi
else
    fail "snmp_build_args did not create a usable SNMPCONFPATH directory"
fi

echo "=== a v2c walk driven entirely by SNMPCONFPATH, with a PATH shim proving no secret reaches argv ==="
SHIM_DIR="$WORK_DIR/shim"
mkdir -p "$SHIM_DIR"
V2C_SHIM_LOG="$WORK_DIR/shim-v2c.log"
: > "$V2C_SHIM_LOG"
{
    echo '#!/usr/bin/env bash'
    echo "echo \"\$*\" >> \"$V2C_SHIM_LOG\""
    echo 'exec /usr/bin/snmpget "$@"'
} > "$SHIM_DIR/snmpget"
chmod +x "$SHIM_DIR/snmpget"
PATH="$SHIM_DIR:$PATH" snmpget "${SNMP_ARGS[@]}" -Oqv -t 1 -r 0 "$AGENT" "$OID_SYS_DESCR" >/dev/null 2>&1 || true
if grep -q "public" "$V2C_SHIM_LOG"; then
    fail "the community string reached argv, per the shim log: $(cat "$V2C_SHIM_LOG")"
else
    pass "the community string never reached argv, per a PATH shim that logged the real exec call: $(cat "$V2C_SHIM_LOG")"
fi

WORLD_READABLE_CREDS="$WORK_DIR/creds/v2c-open.env"
cp "$GOOD_V2C_CREDS" "$WORLD_READABLE_CREDS"
chmod 644 "$WORLD_READABLE_CREDS"

echo "=== a world-readable credentials file is refused, not loaded (fail closed) ==="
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

echo "=== when the file's permission mode cannot be determined at all, the load is refused too, not silently allowed ==="
# Regression test for the fail-open bug: the caller previously wrote
# 'if _snmp_file_is_world_readable "$file"', which treats the helper's own
# documented status 2 (undetermined) the same as bash treats any other
# non-zero status: false, meaning "not world-readable, go ahead." A file
# whose mode this stat-less environment can't read at all must still be
# refused. Overriding 'stat' with a shell function that always fails
# simulates "mode undetermined" deterministically, without relying on any
# particular PATH search order.
(
    # shellcheck disable=SC2329  # invoked indirectly, by the sourced library
    stat() { return 1; }
    # shellcheck source=/dev/null
    source "$LIB_FILE"
    snmp_load_credentials "$GOOD_V2C_CREDS"
) >/dev/null 2>"$WORK_DIR/undetermined_refusal.txt"
undetermined_status=$?
if [[ "$undetermined_status" -ne 0 ]] && grep -q "could not be determined" "$WORK_DIR/undetermined_refusal.txt"; then
    pass "snmp_load_credentials fails closed and explains itself when the mode can't be determined"
else
    fail "an undetermined mode was not refused as expected (status $undetermined_status): $(cat "$WORK_DIR/undetermined_refusal.txt")"
fi

echo "=== the mode reader prefers GNU coreutils' 'stat -c' over BSD's 'stat -f' when both are present ==="
preferred_mode="$(
    # shellcheck disable=SC2329  # invoked indirectly, by the sourced library
    stat() {
        case "$*" in
            "-L -c %a -- "*) printf '640' ;;
            "-L -f %Lp -- "*) printf '600' ;;
            *) return 1 ;;
        esac
    }
    # shellcheck source=/dev/null
    source "$LIB_FILE"
    _snmp_file_mode_octal "$GOOD_V2C_CREDS"
)"
if [[ "$preferred_mode" == "640" ]]; then
    pass "the mode reader tried 'stat -c' (GNU) first and used its answer: $preferred_mode"
else
    fail "the mode reader did not prefer 'stat -c': got '$preferred_mode'"
fi

echo "=== the mode reader rejects a multi-line filesystem-info block that happens to end in a digit ==="
# This is the exact RHEL failure the round-1 review demonstrated: GNU
# 'stat -f' means --file-system, not "the file's mode", and prints a
# multi-line block of filesystem statistics that happens to end in a
# digit. Even if every stat call available returned that block, the
# reader must not mistake it for a mode.
garbage_result="$(
    # shellcheck disable=SC2329  # invoked indirectly, by the sourced library
    stat() { printf 'File: "/some/mount"\nID: deadbeef Namelen: 255 Type: xfs\nBlock size: 4096\n644\n'; }
    # shellcheck source=/dev/null
    source "$LIB_FILE"
    if mode="$(_snmp_file_mode_octal "$GOOD_V2C_CREDS")"; then
        echo "ACCEPTED:$mode"
    else
        echo "REJECTED"
    fi
)"
if [[ "$garbage_result" == "REJECTED" ]]; then
    pass "a multi-line filesystem-info block ending in a digit is rejected, not read as a mode"
else
    fail "the mode reader accepted filesystem-info garbage as a mode: $garbage_result"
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

echo "=== a credentials file cannot execute code: it is hand-parsed, never sourced as shell ==="
# Regression test for the round-1 mutation that survived: replacing the
# hand-parse loop with 'set -a; . "$file"; set +a' left the suite green
# while a value containing '$(...)', a backtick, and ';' created three
# files. A value carrying all three, unquoted here at construction time
# via escaped '$' and backtick so nothing executes while building the
# fixture either, must load as an inert, byte-for-byte string, and none
# of the three side effects may occur.
rm -f "$WORK_DIR/PWNED_DOLLAR" "$WORK_DIR/PWNED_BACKTICK" "$WORK_DIR/PWNED_SEMI"
INJECTION_VALUE="\$(touch ${WORK_DIR}/PWNED_DOLLAR)\`touch ${WORK_DIR}/PWNED_BACKTICK\`;touch ${WORK_DIR}/PWNED_SEMI"
INJECTION_CREDS="$WORK_DIR/creds/injection.env"
{
    printf 'SNMP_VERSION=2c\n'
    printf 'SNMP_COMMUNITY=%s\n' "$INJECTION_VALUE"
} > "$INJECTION_CREDS"
chmod 600 "$INJECTION_CREDS"
if snmp_load_credentials "$INJECTION_CREDS"; then
    if [[ "$SNMP_CRED_COMMUNITY" == "$INJECTION_VALUE" ]]; then
        pass "the injected value round-tripped byte-for-byte, unexecuted"
    else
        fail "the injected value did not round-trip: got '$SNMP_CRED_COMMUNITY'"
    fi
else
    fail "snmp_load_credentials refused a value containing shell metacharacters (it should accept it inertly, not reject it)"
fi
if [[ ! -e "$WORK_DIR/PWNED_DOLLAR" && ! -e "$WORK_DIR/PWNED_BACKTICK" && ! -e "$WORK_DIR/PWNED_SEMI" ]]; then
    pass "none of the three injected commands executed: the file is parsed by hand, not sourced"
else
    fail "an injected command executed: dollar=$([[ -e "$WORK_DIR/PWNED_DOLLAR" ]] && echo yes || echo no) backtick=$([[ -e "$WORK_DIR/PWNED_BACKTICK" ]] && echo yes || echo no) semi=$([[ -e "$WORK_DIR/PWNED_SEMI" ]] && echo yes || echo no)"
fi

echo "=== a symlinked credentials file is judged on its target's permissions, and the suggested fix actually clears it ==="
SYMLINK_TARGET="$WORK_DIR/creds/v2c-target.env"
cp "$GOOD_V2C_CREDS" "$SYMLINK_TARGET"
chmod 644 "$SYMLINK_TARGET"
SYMLINK_CREDS="$WORK_DIR/creds/v2c-symlink.env"
ln -sf "$SYMLINK_TARGET" "$SYMLINK_CREDS"
if snmp_load_credentials "$SYMLINK_CREDS" 2>/dev/null; then
    fail "a symlink to a 644 target was accepted"
else
    pass "a symlink to a 644 target is refused, following the link to the real permissions"
fi
chmod o-r "$SYMLINK_TARGET"
if snmp_load_credentials "$SYMLINK_CREDS" 2>/dev/null; then
    pass "the suggested 'chmod o-r' fix, applied to the symlink, actually clears the refusal"
else
    fail "the refusal did not clear after fixing the target's permissions via the symlink path"
fi

echo "=== SNMPv3 credentials build the expected argv shape, with both passphrases kept out of SNMP_ARGS ==="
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
    expected="-v3 -l authPriv -u auditor -n vlan-100 -a SHA -x AES"
    if [[ "${SNMP_ARGS[*]}" == "$expected" ]]; then
        pass "snmp_build_args built the expected SNMPv3 authPriv argv, no -A/-X"
    else
        fail "snmp_build_args built unexpected v3 argv: ${SNMP_ARGS[*]}"
    fi
    if [[ "${SNMP_ARGS[*]}" != *"correct-horse-battery-staple"* ]]; then
        pass "neither v3 passphrase appears anywhere in SNMP_ARGS"
    else
        fail "a v3 passphrase leaked into SNMP_ARGS: ${SNMP_ARGS[*]}"
    fi
    if grep -q '^defAuthPassphrase correct-horse-battery-staple-auth$' "$SNMPCONFPATH/snmp.conf" \
        && grep -q '^defPrivPassphrase correct-horse-battery-staple-priv$' "$SNMPCONFPATH/snmp.conf"; then
        pass "both v3 passphrases landed in snmp.conf, where net-snmp itself reads them"
    else
        fail "snmp.conf did not contain the expected v3 passphrase directives: $(cat "$SNMPCONFPATH/snmp.conf")"
    fi
else
    fail "loading or building args for a valid v3 credentials file failed"
fi

echo "=== SNMPv3 credentials never reach argv: proven with a PATH shim that logs the real exec call ==="
V3_SHIM_LOG="$WORK_DIR/shim-v3.log"
: > "$V3_SHIM_LOG"
{
    echo '#!/usr/bin/env bash'
    echo "echo \"\$*\" >> \"$V3_SHIM_LOG\""
    echo 'exec /usr/bin/snmpget "$@"'
} > "$SHIM_DIR/snmpget"
chmod +x "$SHIM_DIR/snmpget"
PATH="$SHIM_DIR:$PATH" snmpget "${SNMP_ARGS[@]}" -Oqn -t 1 -r 0 127.0.0.1:19999 "$OID_SYS_DESCR" >/dev/null 2>&1 || true
if grep -q "correct-horse-battery-staple" "$V3_SHIM_LOG"; then
    fail "a v3 passphrase reached argv, per the shim log: $(cat "$V3_SHIM_LOG")"
else
    pass "no v3 passphrase reached argv, per a PATH shim that logged the real exec call: $(cat "$V3_SHIM_LOG")"
fi

echo "=== the shared credentials format accepts both spellings of the version and the v3 algorithm names ==="
ALIAS_V3_CREDS="$WORK_DIR/creds/v3-alias.env"
cat > "$ALIAS_V3_CREDS" <<'EOF'
SNMP_VERSION=v3
SNMP_SECURITY_LEVEL=authPriv
SNMP_USER=auditor
SNMP_AUTH_PROTOCOL=SHA256
SNMP_AUTH_PASSPHRASE=whatever-auth
SNMP_PRIV_PROTOCOL=AES192
SNMP_PRIV_PASSPHRASE=whatever-priv
EOF
chmod 600 "$ALIAS_V3_CREDS"
if snmp_load_credentials "$ALIAS_V3_CREDS"; then
    if [[ "$SNMP_CRED_VERSION" == "3" && "$SNMP_CRED_AUTH_PROTOCOL" == "SHA-256" && "$SNMP_CRED_PRIV_PROTOCOL" == "AES-192" ]]; then
        pass "'v3', 'SHA256' and 'AES192' normalise to net-snmp's own '3', 'SHA-256' and 'AES-192'"
    else
        fail "alias spellings did not normalise as expected: version=$SNMP_CRED_VERSION auth=$SNMP_CRED_AUTH_PROTOCOL priv=$SNMP_CRED_PRIV_PROTOCOL"
    fi
else
    fail "snmp_load_credentials rejected the alias-spelled v3 credentials file"
fi

ALIAS_V2C_CREDS="$WORK_DIR/creds/v2c-alias.env"
cat > "$ALIAS_V2C_CREDS" <<'EOF'
SNMP_VERSION=v2c
SNMP_COMMUNITY=public
EOF
chmod 600 "$ALIAS_V2C_CREDS"
if snmp_load_credentials "$ALIAS_V2C_CREDS" && [[ "$SNMP_CRED_VERSION" == "2c" ]]; then
    pass "'v2c' normalises to net-snmp's own '2c'"
else
    fail "'v2c' did not normalise to '2c'"
fi

echo "=== a '#' inside a value is kept literally, not treated as a truncating inline comment ==="
HASH_VALUE_CREDS="$WORK_DIR/creds/v2c-hash.env"
printf 'SNMP_VERSION=2c\nSNMP_COMMUNITY=p#ssw0rd\n' > "$HASH_VALUE_CREDS"
chmod 600 "$HASH_VALUE_CREDS"
if snmp_load_credentials "$HASH_VALUE_CREDS" && [[ "$SNMP_CRED_COMMUNITY" == "p#ssw0rd" ]]; then
    pass "a '#' inside a value survives intact: 'p#ssw0rd' (a real secret containing '#' is never silently truncated)"
else
    fail "a '#' inside a value was treated as a comment marker: got '$SNMP_CRED_COMMUNITY'"
fi

echo "=== SNMPv1 is refused in code, not only documented as out of scope ==="
V1_CREDS="$WORK_DIR/creds/v1.env"
printf 'SNMP_VERSION=1\nSNMP_COMMUNITY=public\n' > "$V1_CREDS"
chmod 600 "$V1_CREDS"
snmp_load_credentials "$V1_CREDS" >/dev/null
snmp_build_args >/dev/null 2>"$WORK_DIR/v1_refusal.txt"
v1_status=$?
if [[ "$v1_status" -eq 1 ]] && grep -qi "out of scope" "$WORK_DIR/v1_refusal.txt"; then
    pass "SNMP_VERSION=1 is refused by snmp_build_args, naming SNMPv1 as out of scope"
else
    fail "SNMPv1 was not refused as expected (status $v1_status): $(cat "$WORK_DIR/v1_refusal.txt")"
fi

echo "=== the shipped example carries no usable secret, and its active block is the documented v3 default ==="
if [[ ! -f "$EXAMPLE_CREDS" ]]; then
    fail "$EXAMPLE_CREDS does not exist"
else
    if grep -q '^SNMP_VERSION=3$' "$EXAMPLE_CREDS"; then
        pass "the example's active block is SNMPv3, the documented default"
    else
        fail "the example's active (uncommented) block is not SNMPv3"
    fi
    if grep -qE '^#[[:space:]]*SNMP_VERSION=2c$' "$EXAMPLE_CREDS"; then
        pass "the example's v2c block is present but commented out"
    else
        fail "the example's v2c block is not commented out as expected"
    fi
    if grep -q '^SNMP_AUTH_PASSPHRASE=REPLACE-WITH-' "$EXAMPLE_CREDS" && grep -q '^SNMP_PRIV_PASSPHRASE=REPLACE-WITH-' "$EXAMPLE_CREDS"; then
        pass "the example's active v3 passphrases are unusable REPLACE-WITH-... placeholders"
    else
        fail "the example's active v3 passphrase lines are not the expected placeholders"
    fi
    if grep -qE '^#[[:space:]]*SNMP_COMMUNITY=REPLACE-WITH-' "$EXAMPLE_CREDS"; then
        pass "the example's commented-out v2c community is an unusable REPLACE-WITH-... placeholder"
    else
        fail "the example's commented-out SNMP_COMMUNITY line is not the expected placeholder"
    fi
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
auth_list="$(_snmp_client_protocols auth)"
priv_list="$(_snmp_client_protocols priv)"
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

echo "=== the advertised protocol lists are a subset of what 'snmpwalk --help' actually prints (not hard-coded constants) ==="
# Independent oracle: parses the same live --help text with a different
# (but equivalent) extraction, so a mutation that replaces the library's
# own parse with hard-coded constants disagrees with this rather than
# both sides trivially agreeing.
raw_help="$(snmpwalk --help 2>&1)"
oracle_auth="$(printf '%s\n' "$raw_help" | grep -o 'authentication protocol ([^)]*)' | grep -o '(.*)'  | tr -d '()' | tr '|' ' ')"
oracle_priv="$(printf '%s\n' "$raw_help" | grep -o 'privacy protocol ([^)]*)' | grep -o '(.*)' | tr -d '()' | tr '|' ' ')"
auth_subset_ok=1
for proto in $auth_list; do
    [[ " $oracle_auth " == *" $proto "* ]] || auth_subset_ok=0
done
priv_subset_ok=1
for proto in $priv_list; do
    [[ " $oracle_priv " == *" $proto "* ]] || priv_subset_ok=0
done
if [[ "$auth_subset_ok" -eq 1 && -n "$auth_list" ]]; then
    pass "every advertised auth protocol appears in the live --help text: $auth_list"
else
    fail "an advertised auth protocol is not actually in --help's text (auth_list='$auth_list', oracle='$oracle_auth')"
fi
if [[ "$priv_subset_ok" -eq 1 && -n "$priv_list" ]]; then
    pass "every advertised priv protocol appears in the live --help text: $priv_list"
else
    fail "an advertised priv protocol is not actually in --help's text (priv_list='$priv_list', oracle='$oracle_priv')"
fi

echo "=== a supported algorithm is accepted without a refusal ==="
if snmp_require_protocol auth MD5 2>"$WORK_DIR/md5.txt"; then
    if [[ ! -s "$WORK_DIR/md5.txt" ]]; then
        pass "snmp_require_protocol auth MD5 succeeded silently"
    else
        fail "snmp_require_protocol auth MD5 succeeded but printed something: $(cat "$WORK_DIR/md5.txt")"
    fi
else
    fail "snmp_require_protocol auth MD5 was refused on a client that advertises MD5"
fi

echo "=== an algorithm the client does not offer is refused with a plain-English, non-credential message ==="
if snmp_require_protocol auth NOT-A-REAL-ALGORITHM 2>"$WORK_DIR/auth_refusal.txt"; then
    fail "snmp_require_protocol accepted a made-up algorithm name"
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

if snmp_require_protocol priv DES 2>/dev/null; then
    pass "snmp_require_protocol priv DES succeeded on a client that advertises DES"
else
    fail "snmp_require_protocol priv DES was refused on a client that advertises DES"
fi

echo "=== a privacy algorithm the client does not offer is refused the same way ==="
if snmp_require_protocol priv NOT-A-REAL-ALGORITHM 2>"$WORK_DIR/priv_refusal.txt"; then
    fail "snmp_require_protocol accepted a made-up algorithm name"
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

echo "=== the shipped example's placeholder credentials are actually rejected by the live lab, not just named unusable ==="
EXAMPLE_COPY="$WORK_DIR/creds/example-copy.env"
cp "$EXAMPLE_CREDS" "$EXAMPLE_COPY"
chmod 600 "$EXAMPLE_COPY"
if snmp_load_credentials "$EXAMPLE_COPY" >/dev/null && snmp_build_args >/dev/null 2>&1; then
    example_result="$(snmpget "${SNMP_ARGS[@]}" -Oqv -t 1 -r 0 "$AGENT" "$OID_SYS_DESCR" 2>&1)"
    if [[ "$example_result" != *"Catalyst 9300"* ]]; then
        pass "the shipped example's placeholder credentials were rejected by the real lab (got: ${example_result:0:60})"
    else
        fail "the shipped example's placeholder credentials were ACCEPTED by the lab: $example_result"
    fi
else
    pass "the shipped example's placeholder credentials failed to even build valid args, which also proves they're unusable"
fi

snmp_load_credentials "$GOOD_V2C_CREDS" >/dev/null
snmp_build_args >/dev/null

echo "=== a walk built entirely from file-loaded credentials returns the simulated stack ==="
SYSDESCR="$(snmpget "${SNMP_ARGS[@]}" -Oqv -t 2 -r 1 "$AGENT" "$OID_SYS_DESCR" 2>&1)"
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

echo "=== probing that same unpopulated MIB with stderr noise from an unresolvable \$MIBS entry still reports unsupported, not supported ==="
# Regression test for the round-1 mutation that survived: capturing
# stdout and stderr together (2>&1) and judging on 'head -1' means
# whichever stream happens to print first wins. MIBS=+NO-SUCH-MODULE-MIB
# makes net-snmp write "Cannot find module..." to stderr before the real
# answer appears on stdout, which used to make this report 'supported'.
probe_output="$(MIBS='+NO-SUCH-MODULE-MIB' snmp_probe_mib "$AGENT" "$OID_Q_BRIDGE_VLAN_STATIC_NAME")"
probe_status=$?
if [[ "$probe_output" == "unsupported" && "$probe_status" -eq 1 ]]; then
    pass "stderr noise from an unresolvable \$MIBS entry doesn't flip the verdict to 'supported'"
else
    fail "with MIBS noise on stderr, snmp_probe_mib returned '$probe_output' (status $probe_status), expected 'unsupported' (1)"
fi

echo "=== probing an unreachable agent reports unreachable, distinct from unsupported ==="
probe_output="$(snmp_probe_mib "127.0.0.1:19999" "$OID_IF_DESCR")"
probe_status=$?
if [[ "$probe_output" == "unreachable" && "$probe_status" -eq 2 ]]; then
    pass "snmp_probe_mib reports an unreachable agent as 'unreachable' (2), not 'unsupported'"
else
    fail "snmp_probe_mib against an unreachable agent returned '$probe_output' (status $probe_status), expected 'unreachable' (2)"
fi

echo "=== an agent that answers with authorizationError reports 'denied', not 'unreachable' ==="
# This lab's simulator has no VACM/ACL enforcement (docs/05 says so), so
# an authorizationError response can't be produced live against it. A
# PATH-shimmed 'snmpbulkwalk' stands in for the one boundary this repo
# can't otherwise control: net-snmp's exact behaviour on a condition the
# lab cannot reproduce.
AUTHZ_SHIM_DIR="$WORK_DIR/authz-shim"
mkdir -p "$AUTHZ_SHIM_DIR"
cat > "$AUTHZ_SHIM_DIR/snmpbulkwalk" <<'SHIM'
#!/usr/bin/env bash
echo "Error in packet."
echo "Reason: authorizationError (access denied to that object)"
exit 1
SHIM
chmod +x "$AUTHZ_SHIM_DIR/snmpbulkwalk"
probe_output="$(PATH="$AUTHZ_SHIM_DIR:$PATH" snmp_probe_mib "$AGENT" "$OID_IF_DESCR")"
probe_status=$?
if [[ "$probe_output" == "denied" && "$probe_status" -eq 3 ]]; then
    pass "snmp_probe_mib reports an authorizationError response as 'denied' (3), not 'unreachable'"
else
    fail "an authorizationError response returned '$probe_output' (status $probe_status), expected 'denied' (3)"
fi

echo "=== snmp_walk returns every row of an ordinary table, normalised (decision 71) ==="
walk_output="$(snmp_walk "$AGENT" "$OID_IF_DESCR")"
walk_status=$?
walk_rows="$(printf '%s\n' "$walk_output" | grep -c .)"
if [[ "$walk_status" -eq 0 && "$walk_rows" -eq 22 ]]; then
    pass "snmp_walk returned all 22 ifDescr rows with status 0"
else
    fail "snmp_walk on ifDescr returned $walk_rows row(s) (status $walk_status), expected 22 rows (status 0)"
fi
first_row="$(printf '%s\n' "$walk_output" | head -1)"
if [[ "$first_row" == "${OID_IF_DESCR}.1"$'\t'"GigabitEthernet1/0/1" ]]; then
    pass "snmp_walk's first row is the full OID (no leading dot) and the unquoted value, tab-separated"
else
    fail "snmp_walk's first ifDescr row was '$first_row', expected '${OID_IF_DESCR}.1<TAB>GigabitEthernet1/0/1'"
fi

echo "=== snmp_walk rejects a walk past the end of the tree (decision 59) ==="
walk_output="$(snmp_walk "$AGENT" "$OID_PAST_END_OF_TREE")"
walk_status=$?
if [[ "$walk_status" -eq 0 && -z "$walk_output" ]]; then
    pass "snmp_walk past the end of the tree returns zero rows with status 0 (empty is not a failure)"
else
    fail "snmp_walk past the end of the tree returned '$walk_output' (status $walk_status), expected empty output and status 0"
fi

echo "=== snmp_walk filters the fabricated row on the lexicographically last populated column (decision 64) ==="
# Real net-snmp output, ten lines, two real rows (mirrors
# tests/test_lib_python.py's identical assertion against
# SubprocessBackend.walk on the same OID): this is where decision 64's
# defect actually lived, not on an empty subtree, which only exercises
# decision 59's simpler check.
walk_output="$(snmp_walk "$AGENT" "$OID_CSW_SWITCH_MAC_ADDRESS")"
expected_walk_output="$(printf '%s\t%s\n%s\t%s' \
    "${OID_CSW_SWITCH_MAC_ADDRESS}.1000" "00:1a:6d:aa:bb:00" \
    "${OID_CSW_SWITCH_MAC_ADDRESS}.2000" "00:1a:6d:aa:cc:00")"
if [[ "$walk_output" == "$expected_walk_output" ]]; then
    pass "snmp_walk returns exactly the two real rows, the fabricated end-of-view row filtered out"
else
    fail "snmp_walk on the last populated column returned:"$'\n'"$walk_output"$'\n'"expected:"$'\n'"$expected_walk_output"
fi

echo "=== snmp_walk does not lower-case a printable string that merely looks like a hex dump (decision 65) ==="
walk_output="$(snmp_walk "$AGENT" "$OID_ENT_PHYSICAL_HARDWARE_REV")"
rev_1001="$(printf '%s\n' "$walk_output" | awk -F'\t' -v k="${OID_ENT_PHYSICAL_HARDWARE_REV}.1001" '$1==k {print $2}')"
if [[ "$rev_1001" == "A0" ]]; then
    pass "entPhysicalHardwareRev.1001 came back as 'A0', not lower-cased as though it were a genuine hex dump"
else
    fail "entPhysicalHardwareRev.1001 came back as '$rev_1001', expected 'A0'"
fi

echo "=== snmp_walk strips the leading dot from an OID-valued RowPointer ==="
walk_output="$(snmp_walk "$AGENT" "$OID_ENT_ALIAS_MAPPING_IDENTIFIER")"
first_value="$(printf '%s\n' "$walk_output" | head -1 | awk -F'\t' '{print $2}')"
case "$first_value" in
    .*) fail "entAliasMappingIdentifier's first value '$first_value' still carries its leading dot" ;;
    1.3.6.1.2.1.2.2.1.1.*) pass "entAliasMappingIdentifier's RowPointer value '$first_value' has its leading dot stripped" ;;
    *) fail "entAliasMappingIdentifier's first value was '$first_value', not the expected ifIndex RowPointer shape" ;;
esac

echo "=== snmp_walk's rendering matches SubprocessBackend.walk's rendering for the same request (decision 71) ==="
# The claim decision 71 exists to make true by construction rather than
# by inspection, checked directly: the same OID, against the same lab,
# through both languages' walk, must render identically. Covers both the
# hex-decode path (the MAC-address OID above) and the plain quoted-string
# path (ifDescr) in one pass.
BASH_PARITY_OUT="$WORK_DIR/bash_parity.tsv"
{
    snmp_walk "$AGENT" "$OID_CSW_SWITCH_MAC_ADDRESS"
    snmp_walk "$AGENT" "$OID_IF_DESCR"
} > "$BASH_PARITY_OUT"
PY_PARITY_OUT="$WORK_DIR/py_parity.tsv"
if python3 - "$REPO_ROOT" "$LAB_HOST" "$LAB_PORT" "$OID_CSW_SWITCH_MAC_ADDRESS" "$OID_IF_DESCR" > "$PY_PARITY_OUT" <<'PYEOF'
import sys

repo_root, host, port, mac_oid, ifdescr_oid = sys.argv[1:]
sys.path.insert(0, repo_root)

from lib.snmpaudit.backends.subprocess_backend import SubprocessBackend
from lib.snmpaudit.credentials import Credentials

creds = Credentials(version="v2c", community="public")
backend = SubprocessBackend(host, int(port), creds)
for oid in (mac_oid, ifdescr_oid):
    for row in backend.walk(oid):
        print(f"{row.oid}\t{row.value}")
PYEOF
then
    if diff -u "$PY_PARITY_OUT" "$BASH_PARITY_OUT" > "$WORK_DIR/parity_diff.txt"; then
        pass "snmp_walk and SubprocessBackend.walk render the same two requests identically"
    else
        fail "snmp_walk and SubprocessBackend.walk disagree: $(cat "$WORK_DIR/parity_diff.txt")"
    fi
else
    fail "the Python side of the parity check did not run cleanly"
fi

echo "=== snmp_walk against an unreachable agent fails, rather than a header-only false success ==="
# Regression guard for the bug this round's own build found: "if !
# snmp_walk ...; then status=\$?" reads \$0 (negation's own status), not
# snmp_walk's real one, and reported success on every failure.
snmp_walk "127.0.0.1:19999" "$OID_IF_DESCR" > "$WORK_DIR/unreachable_walk.tsv"
walk_status=$?
if [[ "$walk_status" -ne 0 && ! -s "$WORK_DIR/unreachable_walk.tsv" && -n "$SNMP_WALK_LAST_ERROR" ]]; then
    pass "snmp_walk against an unreachable agent returns nonzero, prints nothing, and sets SNMP_WALK_LAST_ERROR"
else
    fail "snmp_walk against an unreachable agent: status=$walk_status, output=$(cat "$WORK_DIR/unreachable_walk.tsv"), SNMP_WALK_LAST_ERROR='$SNMP_WALK_LAST_ERROR'"
fi

echo "=== lab down ==="
if "$LAB_SH" down; then
    lab_is_up=0
else
    fail "lab/lab.sh down did not succeed"
fi
DOWN_PROBE="$(snmpget -v2c -c public -t 1 -r 0 -Oqv "$AGENT" "$OID_SYS_DESCR" 2>&1)"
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
# and a v3 GET with a username the lab has no USM user for). "timeout" and
# "oid_not_increasing"'s exact prefix and relational operator were also
# confirmed directly against this machine's own snmpbulkwalk binary via
# `strings`, rather than trusted from a research pass (decision 42): the
# real text is "Error: OID not increasing: ", not "snmpbulkwalk:", and the
# comparison is against the greater-or-equal end, not "<=". The other
# three (no_such_object, authorization_error, authentication_failure) are
# net-snmp's documented message text: this fixture's simulator has no
# VACM enforcement to produce authorizationError, ships with no SNMPv3 USM
# user configured so a wrong-passphrase (as opposed to unknown-user)
# authentication_failure can't be distinguished from unknown_user_name
# here, and never returns "No Such Object" (only "No Such Instance", on
# every absent OID this test tried). These three are documented, not
# independently re-verified against net-snmp's C source in this round.

declare -A ERROR_CASES=(
    ["Timeout: No Response from 127.0.0.1:19999."]="timeout"
    ["SNMPv2-SMI::mib-2.199 = No Such Instance currently exists at this OID"]="no_such_instance"
    ["SNMPv2-SMI::mib-2.199 = No Such Object available on this agent at this OID"]="no_such_object"
    ["snmpget: Unknown user name"]="unknown_user_name"
    ["Error in packet.
Reason: authorizationError (access denied to that object)"]="authorization_error"
    ["snmpget: Authentication failure (incorrect password, community or key)"]="authentication_failure"
    ["Error: OID not increasing: IF-MIB::ifDescr.3 >= IF-MIB::ifDescr.5"]="oid_not_increasing"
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

echo "=== every explanation contains its own distinguishing fact (guards against swapped bodies) ==="
# Regression test for the round-1 mutation that survived: swapping the
# bodies of authorization_error and unknown_user_name stayed green,
# because the only checks in place were "non-empty" and "distinct from
# every other explanation" -- a swap keeps both texts distinct, just
# attached to the wrong code. Each code's explanation must contain a fact
# that is actually about that code.
declare -A EXPECTED_FACT=(
    [timeout]="No reply arrived"
    [no_such_object]="not a registered object"
    [no_such_instance]="this instance of it isn't"
    [authorization_error]="VACM view or ACL"
    [unknown_user_name]="USM"
    [authentication_failure]="community string is wrong"
    [oid_not_increasing]="lexicographic order"
)
fact_failures=0
for code in "${!EXPECTED_FACT[@]}"; do
    explanation="$(snmp_explain_error "$code")"
    if [[ "$explanation" == *"${EXPECTED_FACT[$code]}"* ]]; then
        pass "snmp_explain_error $code contains its distinguishing fact"
    else
        fail "snmp_explain_error $code is missing its distinguishing fact ('${EXPECTED_FACT[$code]}'): $explanation"
        fact_failures=$((fact_failures + 1))
    fi
done
if [[ "$fact_failures" -eq 0 ]]; then
    pass "no two explanations appear to have had their bodies swapped"
fi

if [[ "$FAILURES" -gt 0 ]]; then
    echo "test_lib_bash.sh: ${FAILURES} check(s) failed" >&2
    exit 1
fi

echo "test_lib_bash.sh: all checks passed"
