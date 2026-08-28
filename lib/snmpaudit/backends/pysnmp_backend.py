"""The pysnmp-backed backend, over the current, asyncio-only, snake_case
API at ``pysnmp.hlapi.v3arch.asyncio`` (decision 11). Every pysnmp import
in this module is deferred into the methods that need it, so importing
this whole package never requires pysnmp to be installed; only
instantiating and calling this specific class does.

Two things worth knowing before changing this file, both confirmed
directly against the offline lab rather than assumed:

- ``walk_cmd`` defaults to walking the agent's *entire* remaining MIB, not
  stopping at the requested subtree (its own ``lexicographicMode`` option
  defaults to ``True``, meaning "keep going"). Left at the default, a walk
  of ``ifDescr`` (22 rows) does not stop until it exhausts the whole
  fixture, over a thousand rows later. ``lexicographicMode=False`` is what
  makes it stop at the subtree boundary, matching what ``snmpbulkwalk``
  does by default and what ``SubprocessBackend`` therefore also does. See
  docs/06-walking-with-python.md for the reproduction.
- ``str(varBind[0])`` and ``str(varBind[1])`` render the same way
  ``snmpbulkwalk -Oqn`` does for the object types this repository walks:
  a bare dotted OID with no leading dot, and an unquoted string. That
  equivalence is what lets ``PysnmpBackend`` and ``SubprocessBackend``
  return identical ``Row`` lists for the same walk.
"""

from __future__ import annotations

import asyncio

from ..credentials import Credentials
from ..errors import diagnose
from . import Row, WalkError


def _build_auth_data(credentials: Credentials):
    from pysnmp.hlapi.v3arch.asyncio import CommunityData, UsmUserData

    if credentials.version in ("v1", "v2c"):
        mp_model = 0 if credentials.version == "v1" else 1
        return CommunityData(credentials.community, mpModel=mp_model)

    from ..capabilities import resolve_auth_protocol, resolve_priv_protocol

    kwargs = {}
    if credentials.auth_protocol:
        kwargs["authProtocol"] = resolve_auth_protocol(credentials.auth_protocol)
    if credentials.priv_protocol:
        kwargs["privProtocol"] = resolve_priv_protocol(credentials.priv_protocol)
    return UsmUserData(
        credentials.username,
        credentials.auth_password,
        credentials.priv_password,
        **kwargs,
    )


class PysnmpBackend:
    """Walks and gets over pysnmp's asyncio v3arch API.

    Needs ``pysnmp``, ``pysmi`` and ``pyasn1`` installed (see
    ``requirements.txt``, and decision 31 on why ``pysmi`` must be pinned
    explicitly). Use ``SubprocessBackend`` instead on a host where
    installing packages is not an option.
    """

    def __init__(
        self,
        host: str,
        port: int,
        credentials: Credentials,
        timeout: int = 2,
        retries: int = 1,
    ) -> None:
        self._host = host
        self._port = port
        self._credentials = credentials
        self._timeout = timeout
        self._retries = retries

    def get(self, oid: str) -> Row | None:
        return asyncio.run(self._aget(oid))

    def walk(self, oid_prefix: str) -> list[Row]:
        return asyncio.run(self._awalk(oid_prefix))

    async def _target(self):
        from pysnmp.hlapi.v3arch.asyncio import UdpTransportTarget

        return await UdpTransportTarget.create(
            (self._host, self._port), timeout=self._timeout, retries=self._retries
        )

    async def _aget(self, oid: str) -> Row | None:
        from pysnmp.hlapi.v3arch.asyncio import ContextData, SnmpEngine, get_cmd
        from pysnmp.proto.rfc1905 import EndOfMibView, NoSuchInstance, NoSuchObject
        from pysnmp.smi.rfc1902 import ObjectIdentity, ObjectType

        engine = SnmpEngine()
        target = await self._target()
        error_indication, error_status, error_index, var_binds = await get_cmd(
            engine,
            _build_auth_data(self._credentials),
            target,
            ContextData(contextName=self._credentials.context or ""),
            ObjectType(ObjectIdentity(oid)),
        )
        if error_indication:
            raise WalkError(diagnose(error_indication))
        if error_status:
            raise WalkError(
                f"agent returned PDU error status {error_status.prettyPrint()!r} "
                f"at index {error_index}"
            )
        var_bind = var_binds[0]
        value = var_bind[1]
        if isinstance(value, (NoSuchObject, NoSuchInstance, EndOfMibView)):
            return None
        return Row(str(var_bind[0]), str(value))

    async def _awalk(self, oid_prefix: str) -> list[Row]:
        from pysnmp.hlapi.v3arch.asyncio import ContextData, SnmpEngine, walk_cmd
        from pysnmp.smi.rfc1902 import ObjectIdentity, ObjectType

        engine = SnmpEngine()
        target = await self._target()
        rows: list[Row] = []
        async for error_indication, error_status, error_index, var_binds in walk_cmd(
            engine,
            _build_auth_data(self._credentials),
            target,
            ContextData(contextName=self._credentials.context or ""),
            ObjectType(ObjectIdentity(oid_prefix)),
            lexicographicMode=False,
        ):
            if error_indication:
                raise WalkError(diagnose(error_indication))
            if error_status:
                raise WalkError(
                    f"agent returned PDU error status {error_status.prettyPrint()!r} "
                    f"at index {error_index}"
                )
            for var_bind in var_binds:
                rows.append(Row(str(var_bind[0]), str(var_bind[1])))
        return rows
