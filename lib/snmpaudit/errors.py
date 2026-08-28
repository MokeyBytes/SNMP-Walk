"""Translate an SNMP failure into a diagnosis a reader can act on
(spec: "Deliver a port audit" / "Deliver an inventory audit" both depend on
scripts that fail usefully; mirrors lib/snmp_common.sh's error translation
for the bash toolkit).

``diagnose`` accepts either shape a backend can hand it:

- A ``pysnmp.proto.errind.ErrorIndication`` instance, matched by class
  name so pysnmp's own message text can change without breaking the match.
- A plain string, the stderr net-snmp's command-line tools print, matched
  by the substring net-snmp actually emits.
- ``None``, meaning there was no error.

Anything not recognised keeps its own message rather than being swallowed:
an unmapped failure that still tells the reader what happened is better
than a generic one that hides it.
"""

from __future__ import annotations

_CREDENTIALS_HINT = (
    "check that the agent is reachable, that the community string or "
    "SNMPv3 credentials in the credentials file are correct, and that no "
    "ACL or firewall between here and the agent is blocking the request"
)

# Keyed by pysnmp.proto.errind class name, not by its default message text,
# so a pysnmp release that reworded a message does not silently break the
# match (pysnmp/proto/errind.py sets the text as a constructor default that
# individual raises can and do override).
_PYSNMP_INDICATION_MESSAGES: dict[str, str] = {
    "RequestTimedOut": f"No response before the timeout. This usually means the agent never saw a request it accepted: {_CREDENTIALS_HINT}.",
    "UnknownCommunityName": "The agent rejected this community string. Check the credentials file.",
    "UnknownUserName": "The agent has no SNMPv3 user by this name. Check the credentials file and the switch's `snmp-server user` configuration.",
    "WrongDigest": "SNMPv3 authentication failed: the digest did not match. Check the auth passphrase and auth protocol in the credentials file.",
    "AuthenticationFailure": "SNMPv3 authentication failed: the digest did not match. Check the auth passphrase and auth protocol in the credentials file.",
    "DecryptionError": "SNMPv3 privacy (decryption) failed. Check the privacy passphrase and privacy protocol in the credentials file.",
    "EncryptionError": "SNMPv3 privacy (encryption) failed on this end. Check the privacy protocol and that this client's crypto backend supports it.",
    "UnsupportedAuthProtocol": "The requested SNMPv3 authentication protocol is not supported by this client's pysnmp. Choose a supported one; see capabilities.supported_auth_protocols().",
    "UnsupportedPrivProtocol": "The requested SNMPv3 privacy protocol is not supported by this client's pysnmp. Choose a supported one; see capabilities.supported_priv_protocols().",
    "UnsupportedSecurityLevel": "The requested SNMPv3 security level is not supported by the agent for this user.",
    "NotInTimeWindow": "The SNMPv3 request fell outside the agent's time window. The cached engine boot/time counters are stale; retry, which resynchronises them.",
    "UnknownEngineID": "This client has not yet discovered the agent's SNMPv3 engine ID. Retry; discovery happens on the first request to a new agent.",
    "EngineIDMismatch": "This client's cached SNMPv3 engine ID for the agent is stale. Retry to rediscover it.",
    "NoSuchView": "The credentials authenticated, but the switch's SNMPv3 view configuration excludes this object.",
    "NotInView": "The credentials authenticated, but the switch's SNMPv3 view configuration excludes this object.",
    "NoAccessEntry": "The credentials authenticated, but are not authorised for this object. Check the switch's VACM access configuration.",
    "NoGroupName": "The credentials authenticated, but the switch has no VACM group for this user.",
}

# Substrings net-snmp's command-line tools actually print to stderr, mapped
# in the order given: the first match wins, so a more specific pattern must
# precede a more general one that would also match it.
_CLI_TEXT_PATTERNS: tuple[tuple[str, str], ...] = (
    ("Timeout: No Response", _PYSNMP_INDICATION_MESSAGES["RequestTimedOut"]),
    ("Unknown user name", _PYSNMP_INDICATION_MESSAGES["UnknownUserName"]),
    ("Unknown Community", _PYSNMP_INDICATION_MESSAGES["UnknownCommunityName"]),
    ("Authentication failure", _PYSNMP_INDICATION_MESSAGES["AuthenticationFailure"]),
    ("Decryption error", _PYSNMP_INDICATION_MESSAGES["DecryptionError"]),
    ("No response from", _PYSNMP_INDICATION_MESSAGES["RequestTimedOut"]),
)


def diagnose(indication: object) -> str:
    """Turn an error indication from either backend into a diagnosis.

    ``indication`` is ``None`` (no error), a string (net-snmp's stderr), or
    a pysnmp ``errind.ErrorIndication`` instance.
    """
    if indication is None:
        return "No error."

    if isinstance(indication, str):
        for pattern, message in _CLI_TEXT_PATTERNS:
            if pattern in indication:
                return message
        return f"Unclassified SNMP client error: {indication.strip()}"

    class_name = type(indication).__name__
    message = _PYSNMP_INDICATION_MESSAGES.get(class_name)
    if message is not None:
        return message
    return f"Unclassified SNMP error indication ({class_name}): {indication}"
