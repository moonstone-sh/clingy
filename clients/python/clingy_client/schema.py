"""A JSON Schema validator for the subset the generated schemas use
(const, enum, type, properties, required, additionalProperties, items,
oneOf, anyOf, $ref, minimum, minLength). No dependency on `jsonschema`."""
from __future__ import annotations

from typing import Any, Dict, List

from .messages import EVENTS_PROTOCOL, SCHEMAS, SESSION_PROTOCOL

_TYPES = {
    "string": lambda v: isinstance(v, str),
    "integer": lambda v: isinstance(v, int) and not isinstance(v, bool),
    "number": lambda v: isinstance(v, (int, float)) and not isinstance(v, bool),
    "boolean": lambda v: isinstance(v, bool),
    "array": lambda v: isinstance(v, list),
    "object": lambda v: isinstance(v, dict),
    "null": lambda v: v is None,
}


def check(doc: Dict[str, Any], schema: Dict[str, Any], value: Any, path: str = "$") -> List[str]:
    """Problems with `value` against `schema` (rooted at `doc`); empty if valid."""
    errors: List[str] = []
    ref = schema.get("$ref")
    if ref:
        target: Any = doc
        for key in ref.lstrip("#/").split("/"):
            target = target[key]
        return check(doc, target, value, path)
    if "const" in schema and schema["const"] != value:
        errors.append(f"{path}: expected {schema['const']!r}, got {value!r}")
    if "enum" in schema and value not in schema["enum"]:
        errors.append(f"{path}: {value!r} is not one of {schema['enum']}")
    kind = schema.get("type")
    if kind and not _TYPES[kind](value):
        return errors + [f"{path}: expected {kind}, got {value!r}"]
    if "minimum" in schema and isinstance(value, (int, float)) and value < schema["minimum"]:
        errors.append(f"{path}: {value} < {schema['minimum']}")
    if "minLength" in schema and isinstance(value, str) and len(value) < schema["minLength"]:
        errors.append(f"{path}: shorter than {schema['minLength']}")
    if isinstance(value, dict):
        props = schema.get("properties", {})
        for key, sub in props.items():
            if key in value:
                errors += check(doc, sub, value[key], f"{path}.{key}")
        for key in schema.get("required", []):
            if key not in value:
                errors.append(f"{path}: missing {key}")
        if schema.get("additionalProperties") is False:
            errors += [f"{path}: unexpected field {k}" for k in value if k not in props]
    if isinstance(value, list) and isinstance(schema.get("items"), dict):
        for i, item in enumerate(value):
            errors += check(doc, schema["items"], item, f"{path}[{i}]")
    for key in ("oneOf", "anyOf"):
        if key in schema:
            matching = sum(1 for alt in schema[key] if not check(doc, alt, value, path))
            if (matching != 1) if key == "oneOf" else (matching == 0):
                errors.append(f"{path}: {matching} alternatives of {key} match")
    return errors


def validate(message: Dict[str, Any]) -> List[str]:
    """Problems with one decoded line: an event, a session message, or a request."""
    protocol = message.get("protocol") if isinstance(message, dict) else None
    if protocol == EVENTS_PROTOCOL:
        doc = SCHEMAS[EVENTS_PROTOCOL]
    elif protocol == SESSION_PROTOCOL:
        doc = SCHEMAS[SESSION_PROTOCOL]
    elif protocol is None:
        doc = SCHEMAS[SESSION_PROTOCOL + ".requests"]
    else:
        return [f"unknown protocol {protocol!r}"]
    return check(doc, doc, message)
