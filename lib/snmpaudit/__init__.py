"""snmpaudit: the Python toolkit this repository's scripts import.

Four capabilities, mirroring the bash toolkit in lib/snmp_common.sh
(docs/06-walking-with-python.md):

- Credentials read from a file (credentials.load_credentials), never a
  literal or the command line.
- Capability detection (capabilities.resolve_auth_protocol,
  resolve_priv_protocol): refuse an algorithm this pysnmp cannot provide
  with a clear message.
- MIB support probing (mib_support.probe): report an object the agent does
  not implement as unsupported, never as an empty result.
- Error translation (errors.diagnose): turn a failure from either backend
  into a diagnosis a reader can act on.

Two interchangeable backends walk and get over SNMP:
backends.pysnmp_backend.PysnmpBackend (needs pysnmp, pysmi, pyasn1 — see
requirements.txt) and backends.subprocess_backend.SubprocessBackend (needs
only net-snmp's command-line tools, no Python packages at all). Both
return the same backends.Row structures for the same request.
"""
