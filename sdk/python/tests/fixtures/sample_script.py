"""Example script used by the SDK tests."""

from typing import Literal, Optional

from fleet import tool


@tool(timeout="30s", credentials=["loki"])
def crash_signature(logs: str, max_frames: int = 20) -> dict:
    """Classify a container crash from its last log lines.

    Second paragraph is not part of the tool description.
    """
    return {"kind": "oom" if "OOM" in logs else "unknown", "frames": max_frames}


@tool
def tags(names: list[str], weights: dict[str, float], mode: Literal["a", "b"] = "a") -> list:
    """Return weighted tags."""
    return [f"{n}:{weights.get(n, 0.0)}:{mode}" for n in names]


@tool(name="maybe")
def optional_arg(x: Optional[int], y: str | None = None, z: int | str = 1, flag: bool = False) -> str:
    """Optional handling."""
    return f"{x}-{y}-{z}-{flag}"


@tool
def boom(message: str) -> str:
    """Always raises."""
    raise RuntimeError(message)


def not_a_tool(x: int) -> int:
    return x
