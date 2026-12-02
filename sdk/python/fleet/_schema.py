"""JSON Schema derivation from a function signature's type hints."""

from __future__ import annotations

import inspect
import types
import typing
from collections.abc import Callable
from typing import Any

_SCALARS: dict[Any, str] = {str: "string", int: "integer", float: "number", bool: "boolean"}


class SchemaError(TypeError):
    """A parameter cannot be converted to JSON Schema (untyped, Any, unsupported type)."""


def type_to_schema(hint: Any, where: str) -> dict[str, Any]:
    """Convert one type hint to a JSON Schema fragment."""
    if hint is inspect.Parameter.empty or hint is Any:
        raise SchemaError(f"{where}: parameter must have a concrete type hint (not Any)")
    if hint in _SCALARS:
        return {"type": _SCALARS[hint]}
    if hint is type(None):
        return {"type": "null"}
    origin = typing.get_origin(hint)
    args = typing.get_args(hint)
    if origin in (typing.Union, types.UnionType):
        return _union_schema(args, where)
    if origin is list or hint is list:
        return _array_schema(args, where)
    if origin is dict or hint is dict:
        return _object_schema(args, where)
    if origin is typing.Literal:
        return {"enum": list(args)}
    raise SchemaError(f"{where}: unsupported type {hint!r}")


def _union_schema(args: tuple[Any, ...], where: str) -> dict[str, Any]:
    members = [a for a in args if a is not type(None)]
    nullable = len(members) != len(args)
    if len(members) == 1:
        schema = type_to_schema(members[0], where)
    else:
        schema = {"anyOf": [type_to_schema(m, where) for m in members]}
    if nullable:
        if isinstance(schema.get("type"), str):
            schema["type"] = [schema["type"], "null"]
        elif "anyOf" in schema:
            schema["anyOf"].append({"type": "null"})
        else:
            schema = {"anyOf": [schema, {"type": "null"}]}
    return schema


def _array_schema(args: tuple[Any, ...], where: str) -> dict[str, Any]:
    schema: dict[str, Any] = {"type": "array"}
    if args:
        schema["items"] = type_to_schema(args[0], where)
    return schema


def _object_schema(args: tuple[Any, ...], where: str) -> dict[str, Any]:
    schema: dict[str, Any] = {"type": "object"}
    if len(args) == 2:
        if args[0] is not str:
            raise SchemaError(f"{where}: dict keys must be str")
        schema["additionalProperties"] = type_to_schema(args[1], where)
    return schema


def input_schema(func: Callable[..., Any]) -> dict[str, Any]:
    """Build the MCP ``inputSchema`` for ``func``: every parameter is a property, those
    without a default are required."""
    hints = typing.get_type_hints(func)
    properties: dict[str, Any] = {}
    required: list[str] = []
    for name, param in inspect.signature(func).parameters.items():
        where = f"{func.__name__}({name})"
        if param.kind in (param.VAR_POSITIONAL, param.VAR_KEYWORD):
            raise SchemaError(f"{where}: *args / **kwargs are not supported")
        properties[name] = type_to_schema(hints.get(name, inspect.Parameter.empty), where)
        if param.default is inspect.Parameter.empty:
            required.append(name)
        else:
            properties[name]["default"] = param.default
    schema: dict[str, Any] = {"type": "object", "properties": properties}
    if required:
        schema["required"] = required
    return schema


def description_of(func: Callable[..., Any]) -> str:
    """First paragraph of the docstring, whitespace-normalised."""
    doc = inspect.getdoc(func) or ""
    first = doc.split("\n\n", 1)[0]
    return " ".join(first.split())
