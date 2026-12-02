"""The ``@tool`` decorator and its metadata."""

from __future__ import annotations

import dataclasses
import re
from collections.abc import Callable, Sequence
from typing import Any

ATTRIBUTE = "__fleet_tool__"
_DURATION = re.compile(r"^(\d+)(ms|s|m|h)$")
_UNITS = {"ms": 0.001, "s": 1, "m": 60, "h": 3600}


def parse_duration(value: str) -> float:
    """Return ``value`` ("30s", "2m", "500ms", "1h") as seconds; raise on anything else."""
    match = _DURATION.match(value.strip())
    if not match:
        raise ValueError(f"invalid duration {value!r}; expected e.g. '30s', '2m', '500ms'")
    return int(match.group(1)) * _UNITS[match.group(2)]


@dataclasses.dataclass(frozen=True)
class ToolSpec:
    """Metadata attached to a decorated function."""

    timeout: str | None = None
    credentials: tuple[str, ...] = ()
    name: str | None = None


def tool(
    func: Callable[..., Any] | None = None,
    *,
    timeout: str | None = None,
    credentials: Sequence[str] = (),
    name: str | None = None,
) -> Any:
    """Mark ``func`` as a Fleet tool. Usable bare (``@tool``) or with options (``@tool(...)``)."""
    if timeout is not None:
        parse_duration(timeout)
    spec = ToolSpec(timeout=timeout, credentials=tuple(credentials), name=name)

    def decorate(target: Callable[..., Any]) -> Callable[..., Any]:
        if not callable(target):
            raise TypeError("@tool must decorate a function")
        setattr(target, ATTRIBUTE, spec)
        return target

    if func is not None:
        return decorate(func)
    return decorate
