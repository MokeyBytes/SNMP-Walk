"""The pysnmp-backed backend, over the current, asyncio-only, snake_case
API at ``pysnmp.hlapi.v3arch.asyncio`` (decision 11). Every pysnmp import
in this module is deferred into the methods that need it, so importing
this whole package never requires pysnmp to be installed; only
instantiating and calling this specific class does.

Three things worth knowing before changing this file, all confirmed
directly against the offline lab rather than assumed:

- ``walk_cmd`` defaults to walking the agent's *entire* remaining MIB, not
  stopping at the requested subtree (its own ``lexicographicMode`` option
  defaults to ``True``, meaning "keep going"). Left at the default, a walk
  of ``ifDescr`` (22 rows) does not stop until it exhausts the whole
  fixture, over a thousand rows later. ``lexicographicMode=False`` is what
  makes it stop at the subtree boundary, matching what ``snmpbulkwalk``
  does by default and what ``SubprocessBackend`` therefore also does. See
  docs/06-walking-with-python.md for the reproduction.
- ``str(varBind[0])`` renders a bare dotted OID with no leading dot, the
  same as ``snmpbulkwalk -Oqn``. ``str(varBind[1])`` is *not* used
  directly for the value: with no MIB compiled in, pysnmp cannot tell a
  binary ``OctetString`` such as a MAC address from a printable one, and
  its raw ``str()`` on binary bytes is unreadable control characters.
  ``_render`` normalises through ``backends.render_octets``, the same
  function ``SubprocessBackend`` uses, so both backends agree on a value
  regardless of which one produced it (decision 58).
- ``UdpTransportTarget.create`` raises ``pysnmp.error.PySnmpError``
  directly, outside this package's own ``WalkError``, for a target it
  cannot even resolve (a typo'd hostname, for instance). ``_target``
  catches it and re-raises as ``WalkError``, so every failure this backend
  can produce comes back through the one interface it declares.
"""

from __future__ import annotations

import asyncio

from ..credentials import Credentials
from ..errors import diagnose
from . import Row, WalkError, is_strict_descendant, render_octets


def _render(value: object) -> str:
    as_octets = getattr(value, "asOctets", None)
    if as_octets is not None:
        return render_octets(bytes(as_octets()))
    return str(value)


def _build_auth_data(credentials: Credentials):
    from pysnmp.hlapi.v3arch.asyncio import CommunityData, UsmUserData

    if credentials.version == "v2c":
        return CommunityData(credentials.community, mpModel=1)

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
        from pysnmp.error import PySnmpError
        from pysnmp.hlapi.v3arch.asyncio import UdpTransportTarget

        try:
            return await UdpTransportTarget.create(
                (self._host, self._port), timeout=self._timeout, retries=self._retries
            )
        except PySnmpError as exc:
            raise WalkError(diagnose(str(exc))) from exc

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
        return Row(str(var_bind[0]), _render(value))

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
                row_oid = str(var_bind[0])
                if not is_strict_descendant(oid_prefix, row_oid):
                    # decision 59: defence in depth alongside
                    # SubprocessBackend's own check, so both backends
                    # apply the same rule rather than relying on
                    # lexicographicMode=False alone.
                    continue
                rows.append(Row(row_oid, _render(var_bind[1])))
        return rows
