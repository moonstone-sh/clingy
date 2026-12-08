"""Typed client for Clingy's clingy.events.v1 and clingy.session.v1.

* `messages`: a dataclass per message, generated from the Valua declarations
  in src/clingy/protocol.lua (the source of schemas/ too).
* `decode(line_or_dict)`: one output line as a typed message.
* `validate(dict)`: problems against the JSON Schema (empty when valid).
* `Session`: drive a session over a child's pipes or a Unix socket.
* `run_json(argv)`: a one-shot `--json` run, collected like a session request.
"""
from __future__ import annotations

import json
from dataclasses import fields as _fields
from typing import Any, Dict, Union

from . import messages
from .messages import *  # noqa: F401,F403  (the message types)
from .messages import EVENT_TYPES, EVENTS_PROTOCOL, REQUEST_TYPES, SESSION_MESSAGE_TYPES, SESSION_PROTOCOL, STRUCTS
from .schema import validate

__all__ = [
    "decode",
    "validate",
    "UnknownMessage",
    "ProtocolError",
    "Session",
    "Outcome",
    "run_json",
    "messages",
]


class ProtocolError(Exception):
    """A line broke the protocol (not JSON, or invalid against the schema)."""


class UnknownMessage:
    """A message of a protocol or type this version does not know: skip it."""

    PROTOCOL = None
    TYPE = None

    def __init__(self, raw: Dict[str, Any]):
        self.raw = raw
        self.protocol = raw.get("protocol")
        self.type = raw.get("type")
        self.request_id = raw.get("request_id")

    def __repr__(self) -> str:
        return f"UnknownMessage({self.raw!r})"


def _build(cls, value: Dict[str, Any]):
    names = {f.name for f in _fields(cls)} - {"raw"}
    kwargs = {}
    for name in names:
        if name not in value:
            continue
        item = value[name]
        nested = cls._NESTED.get(name)
        if nested and item is not None:
            if nested.startswith("["):
                inner = STRUCTS[nested[1:-1]]
                item = [_build(inner, x) for x in item]
            else:
                item = _build(STRUCTS[nested], item)
        kwargs[name] = item
    return cls(raw=value, **kwargs)


def decode(line: Union[str, bytes, Dict[str, Any]]):
    """One line (or its decoded dict) as a typed message: an events.v1 event,
    a session message, a request, or UnknownMessage. Raises ProtocolError on
    a line that is not a JSON object or misses required fields."""
    if isinstance(line, (str, bytes)):
        try:
            value = json.loads(line)
        except ValueError as e:
            raise ProtocolError(f"not JSON: {line!r}") from e
    else:
        value = line
    if not isinstance(value, dict):
        raise ProtocolError(f"not a JSON object: {line!r}")
    protocol = value.get("protocol")
    table = {EVENTS_PROTOCOL: EVENT_TYPES, SESSION_PROTOCOL: SESSION_MESSAGE_TYPES, None: REQUEST_TYPES}.get(protocol)
    cls = table.get(value.get("type")) if table is not None else None
    if cls is None:
        return UnknownMessage(value)
    try:
        return _build(cls, value)
    except TypeError as e:
        raise ProtocolError(f"{value.get('type')}: {e}") from e


from .session import Outcome, Session, run_json  # noqa: E402
